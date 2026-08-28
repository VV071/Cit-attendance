import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../config/app_theme.dart';
import '../models/attendance_record.dart';
import '../models/attendance_session.dart';
import '../providers/providers.dart';
import '../services/staff_service.dart';
import '../services/timetable_service.dart';
import '../widgets/glassmorphic_card.dart';
import '../widgets/particle_background.dart';
import '../widgets/staff_setup_checklist.dart';

/// Advisor/admin home (spec §7). Open an attendance window for a section, watch
/// the live marked list as students submit, close early, and manually mark
/// students who fail or don't attempt. Admins also get the classroom Wi-Fi
/// fingerprint tool.
class AdvisorHomeScreen extends ConsumerStatefulWidget {
  const AdvisorHomeScreen({super.key});

  @override
  ConsumerState<AdvisorHomeScreen> createState() => _AdvisorHomeScreenState();
}

class _AdvisorHomeScreenState extends ConsumerState<AdvisorHomeScreen> {
  StaffProfile? _staff;
  AttendanceSession? _openSession;
  bool _loading = true;
  bool _busy = false;

  /// Today's resolved plan for this advisor's section — what [_nowCard] reads
  /// to work out which class is happening. Null for a section that has no day
  /// plan (anything but year 3), which simply hides that card.
  DayPlan? _plan;

  /// Period numbers that already had a window today, so the card can say
  /// "already taken" instead of offering an open the server would refuse with
  /// `period_already_completed`.
  Set<int> _usedPeriodsToday = const {};

  /// Re-evaluates which period is current as the clock crosses a boundary.
  ///
  /// 30 seconds. Nothing here is second-accurate — the card names a period and
  /// counts minutes — and this screen is often left open on a desk, so a 1 Hz
  /// rebuild of a live Firestore list would be pure waste.
  Timer? _clockTick;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
    _clockTick = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _clockTick?.cancel();
    super.dispose();
  }

  static String? _primarySection(StaffProfile s) =>
      s.section ?? (s.sections.isNotEmpty ? s.sections.first : null);

  /// Today's day plan and which of its periods are already spent — the two
  /// inputs [_nowCard] needs to say what is happening right now.
  ///
  /// Deliberately NON-FATAL. Only year-3 sections have a day plan, and a
  /// section without one is not an error state — it just has no "now" card.
  /// Anything that goes wrong here clears the plan rather than propagating,
  /// because the session controls below this card must keep working whether or
  /// not the timetable resolved.
  Future<void> _loadTodayPlan(StaffProfile staff) async {
    final section = _primarySection(staff);
    if (section == null) {
      _plan = null;
      _usedPeriodsToday = const {};
      return;
    }
    try {
      final plan = await ref.read(timetableServiceProvider).dayPlan(section);
      // Which periods have already had a window today, whoever opened them.
      // Read against the PLAN's own date where there is one: the plan is what
      // the server resolved, and taking the date from it rather than from this
      // phone's clock keeps the two from disagreeing near midnight.
      final sessions = await ref
          .read(sessionServiceProvider)
          .sessionsOn(section, plan?.date ?? CampusClock.today());
      if (!mounted) return;
      _plan = plan;
      _usedPeriodsToday =
          sessions.map((s) => s.periodNo).whereType<int>().toSet();
    } catch (e) {
      debugPrint('[AdvisorHomeScreen] day plan unavailable: $e');
      _plan = null;
      _usedPeriodsToday = const {};
    }
  }

  /// Push a route and re-read this screen's state when it returns.
  ///
  /// Everything reachable from here can change what this screen shows: opening
  /// a period creates a session, fingerprinting a venue and setting a timetable
  /// both complete checklist items. Without the reload the screen keeps
  /// rendering its initState snapshot and appears frozen.
  Future<void> _pushThenReload(String route, {Object? arguments}) async {
    await Navigator.of(context).pushNamed(route, arguments: arguments);
    if (!mounted) return;
    await _load();
  }

  /// One Firestore listener per session id, cached. Recreating the stream on
  /// each rebuild would re-subscribe constantly.
  String? _liveStreamKey;
  Stream<List<AttendanceRecord>>? _liveStreamCache;

  Stream<List<AttendanceRecord>> _liveStream(String sessionId) {
    if (_liveStreamKey != sessionId || _liveStreamCache == null) {
      _liveStreamKey = sessionId;
      _liveStreamCache =
          ref.read(sessionServiceProvider).liveRecords(sessionId).asBroadcastStream();
    }
    return _liveStreamCache!;
  }

  /// Re-entrancy guard. `_load` is reachable from initState, every
  /// _pushThenReload, the RefreshIndicator and the checklist's onRefresh — and
  /// they overlap in practice. Without this they stack and fight.
  bool _loadInFlight = false;

  Future<void> _load() async {
    if (_loadInFlight) return;
    _loadInFlight = true;
    // NOTE: deliberately does NOT set `_loading = true` here.
    //
    // `_loading` swaps the whole body for a spinner. Doing that on a REFRESH
    // tore down the RefreshIndicator that was driving the refresh, so it never
    // settled and immediately re-fired — the "continuous refresh" spinner.
    // The full-screen spinner is only correct for the very first load, when
    // there is genuinely nothing to show yet; a refresh keeps the current
    // content on screen and just swaps it when the new data lands.
    // staffProfileProvider is a FutureProvider — `ref.read(...future)` alone
    // returns whatever it fetched once and cached. If an admin edits this
    // staff doc (e.g. assigns a section/classroom via the seed script) while
    // the app is already running, a cached read would keep showing the stale
    // pre-edit profile (e.g. classroom_id still null) and silently block
    // "Open attendance" via the guard below. Invalidate first so this screen
    // always sees the current staff doc.
    ref.invalidate(staffProfileProvider);
    try {
      final staff = await ref.read(staffProfileProvider.future);
      if (!mounted) {
        _loadInFlight = false;
        return;
      }
      _staff = staff;
      if (staff != null) {
        _openSession = await ref.read(sessionServiceProvider).myOpenSession(staff.uid);
        await _loadTodayPlan(staff);
      }
    } catch (e) {
      // A failed reload must not leave the screen stuck on its spinner
      // forever — fall through to clearing _loading below and show whatever
      // state we already had.
      debugPrint('[AdvisorHomeScreen] load failed: $e');
    }
    _loadInFlight = false;
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _openSessionAction() async {
    final staff = _staff!;
    if (staff.section == null || staff.classroomId == null) {
      debugPrint('[AdvisorHomeScreen] cannot open session: uid=${staff.uid} '
          'section=${staff.section} classroomId=${staff.classroomId}');
      _snack('Your staff profile is missing a section or classroom. Contact an admin.');
      return;
    }
    setState(() => _busy = true);
    try {
      final session = await ref.read(sessionServiceProvider).openSession(
            classroomId: staff.classroomId!,
            section: staff.section!,
            advisorId: staff.uid,
          );
      if (!mounted) return;
      setState(() => _openSession = session);
      // Re-read rather than trusting the local object alone: opening consumes
      // this period for the day, and `_usedPeriodsToday` is what stops the
      // "now" card offering to open it a second time straight into a
      // `period_already_completed` refusal.
      await _load();
    } catch (e) {
      if (!mounted) return;
      debugPrint('[AdvisorHomeScreen] openSession failed: $e');
      _snack('Could not open session: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _closeSessionAction() async {
    final s = _openSession;
    if (s == null) return;
    setState(() => _busy = true);
    try {
      await ref.read(sessionServiceProvider).closeSession(s.sessionId);
      if (!mounted) return;
      setState(() => _openSession = null);
      // Same reason as opening: the period is now spent, and the card must
      // say so rather than inviting a re-open the server will refuse.
      await _load();
    } catch (e) {
      // THIS BLOCK WAS MISSING — there was a `finally` with no `catch`.
      //
      // A failed close (permission-denied on a session opened by someone else,
      // or simply no connection) threw straight out of the button callback as
      // an unhandled async error. The advisor saw no message at all, and
      // because the `setState` above never ran, the screen went on showing the
      // session as open — so the one visible signal said the close had
      // worked. Students could still mark attendance against it.
      if (!mounted) return;
      debugPrint('[AdvisorHomeScreen] closeSession failed: $e');
      _snack('Could not close the session. Check your connection and try again.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _manualMark(AttendanceRecord r, String status) async {
    final reason = await _askReason(status);
    if (reason == null) return;
    await ref.read(sessionServiceProvider).manualMark(
          attendanceId: r.attendanceId,
          status: status,
          reason: reason,
          advisorId: _staff!.uid,
        );
  }

  void _snack(String m) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: ParticleBackground(
        particleCount: 25,
        child: SafeArea(
          child: _loading
              ? const Center(child: CircularProgressIndicator(color: AppTheme.accentCyan))
              : _content(),
        ),
      ),
    );
  }

  Widget _content() {
    final staff = _staff;
    if (staff == null) {
      return const Center(child: Text('Not authorized as staff.'));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.all(AppTheme.spacingMd),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(staff.isAdmin ? 'Admin' : 'Advisor', style: AppTheme.bodyMedium),
                    Text(staff.name ?? staff.section ?? 'Staff', style: AppTheme.displayMedium),
                  ],
                ),
              ),
              // YEAR 3 ONLY. Opens the resolved day plan so the staff member
              // can palm-verify and start a period's 5-minute student window
              // (build brief §5). A section that is not year 3 gets a plain
              // refusal from the server rather than a different screen.
              // EVERY push here awaits and then re-loads. This screen's whole
              // state (open session, setup checklist) is a snapshot taken in
              // initState, so without re-reading on return, opening a period —
              // or fingerprinting a venue, or setting a timetable — left the
              // screen showing exactly what it showed before, which reads as
              // "nothing happened".
              IconButton(
                tooltip: 'Open a period (Year 3)',
                icon: const Icon(Icons.schedule, color: AppTheme.accentCyan),
                onPressed: () => _pushThenReload(
                  '/open-period',
                  arguments: {'sectionId': _primarySection(staff)},
                ),
              ),
              IconButton(
                tooltip: 'Section roster',
                icon: const Icon(Icons.group_add_outlined, color: AppTheme.accentCyan),
                onPressed: () => _pushThenReload('/assign-students'),
              ),
              IconButton(
                tooltip: 'Timetable',
                icon: const Icon(Icons.calendar_month_outlined, color: AppTheme.accentCyan),
                onPressed: () => _pushThenReload(
                  '/timetable-edit',
                  arguments: {'sectionId': _primarySection(staff)},
                ),
              ),
              // Any staff member can register and fingerprint a venue — see
              // StaffProfile.canManageVenues. This used to be admin-only, which
              // after the role migration meant NOBODY, because no account holds
              // the legacy 'admin' role any more.
              if (staff.canManageVenues)
                IconButton(
                  tooltip: 'Add / fingerprint a venue',
                  icon: const Icon(Icons.wifi_find_outlined, color: AppTheme.accentCyan),
                  onPressed: () => _pushThenReload('/wifi-fingerprint'),
                ),
              IconButton(
                tooltip: 'Sign out',
                icon: const Icon(Icons.logout, color: AppTheme.textSecondary),
                onPressed: () async {
                  await ref.read(authServiceProvider).signOut();
                  if (mounted) Navigator.of(context).pushReplacementNamed('/signin');
                },
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppTheme.spacingMd),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // The setup checklist always renders (and collapses to nothing
              // once everything is done) — see StaffSetupChecklist. It is what
              // replaces a bare "missing a section or classroom" snack bar with
              // concrete, actionable steps.
              StaffSetupChecklist(staff: staff, onRefresh: _load),
              const SizedBox(height: AppTheme.spacingMd),
              // WHICH CLASS IS AVAILABLE NOW. First thing under the checklist
              // because, with opening gated to a period's own hours, it is the
              // question this screen exists to answer.
              _nowCard(staff),
              const SizedBox(height: AppTheme.spacingMd),
              // The LEGACY single-classroom session flow only makes sense for
              // an account that still has classroom_id set (pre-dates the
              // year-3 venue-resolution build). New/migrated advisors never
              // have one — for them this button always failed with "missing a
              // section or classroom", because that field is deliberately no
              // longer populated: the venue now comes from the timetable. Hide
              // it entirely rather than offer an action that cannot succeed.
              if (staff.classroomId != null) _sessionCard(staff),
            ],
          ),
        ),
        const SizedBox(height: AppTheme.spacingMd),
        // Pull-to-refresh: the last resort when anything on this screen looks
        // stale. Everything here is a point-in-time snapshot, so give the user
        // a way to force a re-read rather than making them navigate away and
        // back.
        Expanded(
          child: RefreshIndicator(
            onRefresh: _load,
            child: _liveList(),
          ),
        ),
      ],
    );
  }

  /// The class that is HAPPENING NOW, and the one action available for it.
  ///
  /// The advisor home screen used to say nothing at all about the clock: to
  /// find out which period was theirs to open, an advisor had to go into the
  /// period list and read the timings. Since `openSession` now refuses anything
  /// outside a period's own hours, "which period can I open right now" is the
  /// single most useful thing this screen can answer, so it answers it first.
  ///
  /// The period phase is computed from the campus clock the same way
  /// [OpenPeriodScreen] does; the server remains the authority on whether an
  /// open is actually permitted.
  Widget _nowCard(StaffProfile staff) {
    final plan = _plan;
    if (plan == null) {
      // Year-3 sections get a plan; others legitimately do not, and this card
      // is simply not for them. Silence rather than an error — nothing is
      // wrong.
      return const SizedBox.shrink();
    }

    final now = CampusClock.nowMinutes();
    final live = _openSession;
    final liveLeft = (live != null && live.isOpen)
        ? live.closesAt.difference(DateTime.now())
        : null;

    DayPlanPeriod? current;
    DayPlanPeriod? next;
    for (final p in plan.periods) {
      switch (p.phaseAt(now)) {
        case PeriodPhase.live:
          current ??= p;
        case PeriodPhase.upcoming:
          next ??= p;
        case PeriodPhase.over:
        case PeriodPhase.untimed:
          break;
      }
    }

    // A window this advisor already has running takes precedence over
    // everything: it is the thing with a deadline attached.
    if (liveLeft != null && !liveLeft.isNegative) {
      return _nowShell(
        tone: AppTheme.successGreen,
        // Names the SUBJECT where the session carries one — an advisor with
        // back-to-back periods should not have to work out which of them the
        // running window belongs to.
        title: '${live!.label} is open',
        line: [
          if (live.subject != null && live.periodNo != null) 'P${live.periodNo}',
          live.venueName ?? live.classroomId,
          'closes in '
              '${liveLeft.inMinutes}:${(liveLeft.inSeconds % 60).toString().padLeft(2, '0')}',
        ].join(' · '),
        action: null,
      );
    }

    if (current != null) {
      final spent = _usedPeriodsToday.contains(current.no);
      final leftInPeriod = current.remainingFrom(now);
      return _nowShell(
        tone: spent ? AppTheme.textHint : AppTheme.accentCyan,
        title: 'Period ${current.no} · ${current.timeRange}',
        line: [
          current.venueName ?? current.venueId ?? 'No venue set',
          if (current.subject != null) current.subject!,
          if (leftInPeriod != null) '${leftInPeriod.inMinutes} min left',
        ].join(' · '),
        action: spent
            ? null
            : _NowAction(
                label: 'Open attendance',
                onPressed: () => _pushThenReload(
                  '/open-period',
                  arguments: {'sectionId': _primarySection(staff)},
                ),
              ),
        note: spent ? 'Already taken today.' : null,
      );
    }

    if (next != null) {
      final until = next.startsInFrom(now);
      return _nowShell(
        tone: AppTheme.textHint,
        title: 'No class right now',
        line: 'Next: period ${next.no} at ${next.start}'
            '${until != null ? ' · in ${until.inMinutes} min' : ''}',
        action: null,
        // The rule, stated once where it will actually be read. An advisor who
        // taps "Open" at 07:55 and is refused deserves to have known.
        note: 'Attendance can only be opened while a period is running.',
      );
    }

    return _nowShell(
      tone: AppTheme.textHint,
      title: 'No more classes today',
      line: 'Nothing further is timetabled for this section.',
      action: null,
    );
  }

  Widget _nowShell({
    required Color tone,
    required String title,
    required String line,
    _NowAction? action,
    String? note,
  }) {
    return Container(
      padding: const EdgeInsets.all(AppTheme.spacingMd),
      decoration: BoxDecoration(
        color: AppTheme.surfaceDark,
        borderRadius: BorderRadius.circular(AppTheme.radiusLg),
        border: Border.all(color: tone.withOpacity(0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: AppTheme.headlineMedium),
                    const SizedBox(height: 2),
                    Text(line,
                        style: AppTheme.dataSmall,
                        overflow: TextOverflow.ellipsis),
                    if (note != null) ...[
                      const SizedBox(height: 2),
                      Text(note, style: AppTheme.labelSmall),
                    ],
                  ],
                ),
              ),
            ],
          ),
          if (action != null) ...[
            const SizedBox(height: AppTheme.spacingMd),
            ElevatedButton(
              onPressed: _busy ? null : action.onPressed,
              child: Text(action.label),
            ),
          ],
        ],
      ),
    );
  }

  Widget _sessionCard(StaffProfile staff) {
    final open = _openSession != null;
    return GlassmorphicCard(
      margin: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(open ? Icons.radio_button_checked : Icons.radio_button_off,
                  color: open ? AppTheme.successGreen : AppTheme.textHint),
              const SizedBox(width: 8),
              Text(open ? 'Session open' : 'No open session',
                  style: AppTheme.headlineMedium.copyWith(fontSize: 16)),
            ],
          ),
          const SizedBox(height: 6),
          Text('Section ${staff.section ?? '—'} · Classroom ${staff.classroomId ?? '—'}',
              style: AppTheme.bodySmall),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              onPressed: _busy ? null : (open ? _closeSessionAction : _openSessionAction),
              icon: Icon(open ? Icons.stop_circle_outlined : Icons.play_circle_outline),
              label: Text(open ? 'Close session' : 'Open attendance'),
              style: ElevatedButton.styleFrom(
                backgroundColor: open ? AppTheme.errorRed : AppTheme.accentCyan,
                foregroundColor: open ? Colors.white : AppTheme.backgroundDark,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// A centred message that is still scrollable, so the RefreshIndicator above
  /// can be pulled in empty and error states too — which is precisely when the
  /// user wants to retry.
  Widget _scrollableMessage(String text, {Color? color}) => ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(AppTheme.spacingLg),
        children: [
          SizedBox(height: MediaQuery.of(context).size.height * 0.15),
          Text(
            text,
            textAlign: TextAlign.center,
            style: AppTheme.bodyMedium.copyWith(color: color),
          ),
        ],
      );

  Widget _liveList() {
    final session = _openSession;
    if (session == null) {
      return _scrollableMessage(
          'Open a session to see students marked live.\n\nPull down to refresh.');
    }
    return StreamBuilder<List<AttendanceRecord>>(
      // Built from a cached stream keyed on the session id (see _liveStream).
      // Calling liveRecords() inline here created a NEW Firestore listener on
      // every setState — and this screen setStates on a 1 Hz-ish cadence — so
      // the live list flickered and burned reads.
      stream: _liveStream(session.sessionId),
      builder: (context, snap) {
        // A stream error rendered as "No submissions yet…", which is
        // indistinguishable from a working-but-empty session. A permission or
        // index failure would have looked exactly like a quiet classroom.
        if (snap.hasError) {
          return _scrollableMessage(
            'Could not load the live list: ${snap.error}',
            color: AppTheme.warningAmber,
          );
        }
        if (snap.connectionState == ConnectionState.waiting && !snap.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        final records = snap.data ?? [];
        if (records.isEmpty) {
          return _scrollableMessage('No submissions yet…');
        }
        return ListView.builder(
          padding: const EdgeInsets.symmetric(horizontal: AppTheme.spacingMd),
          itemCount: records.length,
          itemBuilder: (context, i) {
            final r = records[i];
            final present = r.isPresent;
            return GlassmorphicCard(
              margin: const EdgeInsets.only(bottom: AppTheme.spacingSm),
              padding: const EdgeInsets.all(AppTheme.spacingMd),
              child: Row(
                children: [
                  Icon(present ? Icons.check_circle : Icons.error_outline,
                      color: present ? AppTheme.successGreen : AppTheme.warningAmber, size: 20),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(r.studentId, style: AppTheme.headlineMedium.copyWith(fontSize: 15)),
                        Text('${r.status} · ${r.decisionReason}', style: AppTheme.labelSmall),
                      ],
                    ),
                  ),
                  PopupMenuButton<String>(
                    icon: const Icon(Icons.more_vert, color: AppTheme.textSecondary),
                    onSelected: (v) => _manualMark(r, v),
                    itemBuilder: (_) => const [
                      PopupMenuItem(value: 'absent', child: Text('Mark Absent')),
                      PopupMenuItem(value: 'od', child: Text('Mark OD')),
                      PopupMenuItem(value: 'other', child: Text('Mark Other')),
                    ],
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Future<String?> _askReason(String status) async {
    final ctrl = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: AppTheme.surfaceDark,
        title: Text('Mark $status', style: AppTheme.headlineMedium),
        content: TextField(
          controller: ctrl,
          style: AppTheme.bodyLarge,
          decoration: const InputDecoration(labelText: 'Reason'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          ElevatedButton(
            onPressed: () => Navigator.pop(context, ctrl.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }
}

/// The single action offered by the "now" card, when there is one.
///
/// A tiny value type rather than a pair of nullable `String?`/`VoidCallback?`
/// parameters on [_AdvisorHomeScreenState._nowShell], because the two are only
/// ever meaningful together: a label with no callback renders a button that
/// does nothing, and a callback with no label renders one nobody can read.
/// Making the pair indivisible removes both states from the type.
class _NowAction {
  final String label;
  final VoidCallback onPressed;

  const _NowAction({required this.label, required this.onPressed});
}
