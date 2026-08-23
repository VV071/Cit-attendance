import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../config/app_theme.dart';
import '../models/attendance_record.dart';
import '../models/attendance_session.dart';
import '../providers/providers.dart';
import '../services/staff_service.dart';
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

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  static String? _primarySection(StaffProfile s) =>
      s.section ?? (s.sections.isNotEmpty ? s.sections.first : null);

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
