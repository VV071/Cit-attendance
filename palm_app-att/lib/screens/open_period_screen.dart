import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../config/app_theme.dart';
import '../providers/providers.dart';
import '../models/attendance_session.dart';
import '../services/capture_controller.dart' show PassTemplate;
import '../services/hand_detector.dart';
import '../services/timetable_service.dart';
import '../widgets/animated_gradient_button.dart';
import '../widgets/glassmorphic_card.dart';
import '../widgets/particle_background.dart';

/// YEAR 3 ONLY — the staff side of §5.
///
/// Shows today's resolved plan for a section and lets the authorised staff
/// member palm-verify to open a period. That palm check is what starts the
/// 5-minute student window, so the window is anchored to a verified person
/// standing in the room rather than to a clock.
///
/// This screen decides nothing. Which venue a period is in, who may open it,
/// and whether it is currently a break are all resolved server-side; the UI
/// only renders the answer and relays the rejection reason.
class OpenPeriodScreen extends ConsumerStatefulWidget {
  const OpenPeriodScreen({super.key});

  @override
  ConsumerState<OpenPeriodScreen> createState() => _OpenPeriodScreenState();
}

class _OpenPeriodScreenState extends ConsumerState<OpenPeriodScreen> {
  DayPlan? _plan;
  bool _loading = true;
  bool _busy = false;
  String? _message;
  bool _messageOk = false;
  /// The session that is ACTUALLY open right now, re-read from the server on
  /// every load. `_opened` (the return value of the last openSession call) was
  /// not enough: it is null after leaving and returning to this screen, so a
  /// period that really was live rendered as though nothing had happened — and
  /// it never expired, so a finished window still showed as open.
  AttendanceSession? _liveSession;

  /// Period numbers that already had their window today, whether it is still
  /// running or long finished. A period gets ONE window per day — the server
  /// refuses a second with `period_already_completed` — so these are shown as
  /// done rather than letting the advisor palm-verify only to be refused.
  Set<int> _usedPeriods = const {};

  String? _sectionId;

  /// Ticks once a second purely to re-render the remaining-time countdown and
  /// to flip the tile back to "Open" the moment the window lapses.
  Timer? _tick;

  Map? _args;
  bool _argsRead = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Guarded by an explicit flag, NOT by `_sectionId == null`:
    // didChangeDependencies fires again on any inherited-widget change (the
    // keyboard opening, a theme or rotation change), and for a staff member
    // with no section assigned `_sectionId` stays null forever — so the null
    // check re-ran _load() every single time.
    if (_argsRead) return;
    _argsRead = true;
    _args = ModalRoute.of(context)?.settings.arguments as Map?;
    _sectionId = _args?['sectionId'] as String?;
    _load();
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  /// Campus-local date (Asia/Kolkata), matching the server's campusNow(). Only
  /// used to ask which periods are spent; every decision uses server time.
  static String _todayIst() =>
      DateTime.now().toUtc().add(const Duration(minutes: 330))
          .toIso8601String()
          .substring(0, 10);

  static String _fmt(Duration d) {
    final m = d.inMinutes;
    final sec = d.inSeconds % 60;
    return '$m:${sec.toString().padLeft(2, '0')}';
  }

  /// Drive a 1 Hz rebuild while a window is open, and stop as soon as it is
  /// not — a permanently running timer on a screen with nothing to count would
  /// just burn battery.
  void _startTicking() {
    _tick?.cancel();
    if (_remaining == null) return;
    _tick = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) {
        t.cancel();
        return;
      }
      if (_remaining == null) {
        t.cancel();
        // The window just lapsed. Close it for real rather than only hiding
        // it: nothing else ever flips `status`, so an un-closed session keeps
        // being returned as "open" and blocks the next period from being
        // opened at all.
        _autoCloseLapsed();
        return;
      }
      setState(() {});
    });
  }

  /// Remaining time in the student window, or null when nothing is live.
  Duration? get _remaining {
    final s = _liveSession;
    if (s == null || s.status != 'open') return null;
    final left = s.closesAt.difference(DateTime.now());
    return left.isNegative ? null : left;
  }

  Future<void> _load() async {
    final section = _sectionId;
    if (section == null) {
      setState(() {
        _loading = false;
        _message = 'No section selected.';
      });
      return;
    }
    setState(() => _loading = true);
    try {
      final plan = await ref.read(timetableServiceProvider).dayPlan(section);
      // What is ACTUALLY open, straight from the server — not just whatever
      // this screen happened to open itself.
      final staff = await ref.read(staffProfileProvider.future);
      final live = staff == null
          ? null
          : await ref.read(sessionServiceProvider).myOpenSession(staff.uid);
      // Which periods are already spent today, regardless of who opened them
      // or whether their window has finished.
      final today = await ref
          .read(sessionServiceProvider)
          .sessionsOn(section, plan?.date ?? _todayIst());
      if (!mounted) return;
      setState(() {
        _plan = plan;
        _liveSession = live;
        _usedPeriods = today
            .map((s) => s.periodNo)
            .whereType<int>()
            .toSet();
        _loading = false;
      });
      _startTicking();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _message = TimetableService.messageFor(e);
        _messageOk = false;
      });
    }
  }

  Future<void> _openPeriod(DayPlanPeriod p) async {
    final section = _sectionId;
    if (section == null) return;

    if (p.venueId == null) {
      setState(() {
        _message = 'No venue is set for period ${p.no}. Add a timetable entry '
            'or an override before opening it.';
        _messageOk = false;
      });
      return;
    }

    // The advisor's OWN Wi-Fi scan, taken standing in the room right now —
    // this becomes the session's anchor for matching students against
    // (BUILD BRIEF Part 2), replacing a walk-around fingerprint that can be
    // weeks stale. Deliberately best-effort: a failed scan here should never
    // block opening the period, it just means this session falls back to the
    // stored fingerprint, exactly as it always has.
    final wifi = await ref.read(wifiScanServiceProvider).scan();
    if (!mounted) return;

    // Capture the staff palm through the SAME pipeline students use.
    final captured = await Navigator.of(context).pushNamed<Object?>(
      '/capture',
      arguments: {'mode': 'staff-open', 'handSide': HandSide.right},
    );
    // The capture screen is a full navigation; this one can be disposed while
    // it is up (backgrounded, signed out, popped). Every setState below the
    // await needs this guard.
    if (!mounted) return;
    if (captured is! Map) return;
    final template = captured['template'];
    if (template is! Float32List) return;
    final handSide = (captured['handSide'] as HandSide?) ?? HandSide.right;

    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final opened = await ref.read(timetableServiceProvider).openSessionWithPalm(
            sectionId: section,
            periodNo: p.no,
            probeEmbedding: template,
            handSide: handSide,
            wifi: wifi.ok ? wifi.aps : const [],
          );
      if (!mounted) return;
      setState(() {
        _busy = false;
        _messageOk = true;
        _message = 'Period ${opened.periodNo} open in ${opened.resolvedVenueId} — '
            'students have ${opened.windowMinutes} minutes.';
      });
      // Re-read the session from the server rather than trusting the local
      // return value, so the countdown below is driven by the authoritative
      // closes_at and survives leaving and re-entering this screen.
      await _load();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _messageOk = false;
        _message = TimetableService.messageFor(e);
      });
    }
  }

  Future<void> _enrolMyPalm() async {
    final captured = await Navigator.of(context).pushNamed<Object?>(
      '/capture',
      arguments: {'mode': 'staff-enroll', 'handSide': HandSide.right},
    );
    if (!mounted) return;
    if (captured is! Map) return;
    final template = captured['template'];
    if (template is! Float32List) return;

    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final cfg = await ref.read(deployConfigProvider.future);
      final passes =
          (captured['passTemplates'] as List?)?.cast<PassTemplate>() ??
              const <PassTemplate>[];
      await ref.read(timetableServiceProvider).enrollStaffPalm(
            template: template,
            handSide: (captured['handSide'] as HandSide?) ?? HandSide.right,
            modelVersion: cfg.modelVersion,
            passTemplates: passes,
            illumination:
                (captured['illumination'] as Map?)?.cast<String, dynamic>(),
            pose: (captured['pose'] as Map?)?.cast<String, dynamic>(),
          );
      if (!mounted) return;
      // An under-spread enrolment is stored, never refused — a room that cannot
      // offer different light is not a reason to lock an advisor out of their
      // own periods — but it IS said out loud, because it is the difference
      // between four useful templates and four copies of one.
      final spreadOk = captured['lightingSpreadOk'] as bool? ?? true;
      setState(() {
        _busy = false;
        _messageOk = true;
        _message = spreadOk
            ? 'Palm enrolled (${passes.length} templates). '
                'You can now open your periods.'
            : 'Palm enrolled (${passes.length} templates), but the lighting '
                'barely changed between passes — if opening a period fails '
                'often, re-enrol moving between brighter and dimmer spots.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _messageOk = false;
        _message = TimetableService.messageFor(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final plan = _plan;
    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        title: Text(_sectionId == null ? 'Open a period' : 'Section $_sectionId'),
      ),
      extendBodyBehindAppBar: true,
      body: ParticleBackground(
        particleCount: 18,
        child: SafeArea(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : ListView(
                  padding: const EdgeInsets.all(AppTheme.spacingLg),
                  children: [
                    if (_message != null)
                      GlassmorphicCard(
                        margin: EdgeInsets.zero,
                        child: Text(
                          _message!,
                          style: AppTheme.bodyMedium.copyWith(
                            color: _messageOk ? Colors.greenAccent : Colors.orangeAccent,
                          ),
                        ),
                      ),
                    const SizedBox(height: AppTheme.spacingMd),
                    if (plan == null)
                      GlassmorphicCard(
                        margin: EdgeInsets.zero,
                        child: Text(
                          'No plan available for today. This screen is for '
                          'third-year sections only.',
                          style: AppTheme.bodyMedium,
                        ),
                      )
                    else ...[
                      Text('Today · ${plan.date}', style: AppTheme.headlineMedium),
                      Text(
                        'Students get ${plan.studentWindowMinutes} minutes once you '
                        'palm-verify. Venue shown is the resolved one.',
                        style: AppTheme.labelSmall,
                      ),
                      const SizedBox(height: AppTheme.spacingMd),
                      ...plan.periods.map(_periodTile),
                    ],
                    const SizedBox(height: AppTheme.spacingLg),
                    AnimatedGradientButton(
                      onPressed: _busy ? null : _enrolMyPalm,
                      label: 'Enrol my palm',
                      icon: Icons.back_hand_outlined,
                    ),
                  ],
                ),
        ),
      ),
    );
  }

  /// Close a session whose window has just run out, then refresh.
  ///
  /// Separate from [_closeNow] because this is not a user action: it must not
  /// show a "Session closed." confirmation or flip the busy flag, and a failure
  /// is not worth an error banner — `myOpenSession` tidies lapsed sessions up
  /// on the next load anyway.
  Future<void> _autoCloseLapsed() async {
    final s = _liveSession;
    if (s == null) return;
    try {
      await ref.read(sessionServiceProvider).closeSession(s.sessionId);
    } catch (_) {/* best effort — the next load will retry */}
    if (!mounted) return;
    setState(() {
      _liveSession = null;
      _messageOk = true;
      _message = 'Period ${s.periodNo ?? ''} window ended — session closed.';
    });
  }

  Future<void> _closeNow() async {
    final s = _liveSession;
    if (s == null) return;
    setState(() => _busy = true);
    try {
      await ref.read(sessionServiceProvider).closeSession(s.sessionId);
      if (!mounted) return;
      setState(() {
        _messageOk = true;
        _message = 'Session closed.';
      });
      await _load();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _messageOk = false;
        _message = 'Could not close: $e';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _periodTile(DayPlanPeriod p) {
    final left = _remaining;
    final live = _liveSession;
    // A session only blocks/marks THIS period when it is genuinely live AND
    // carries this period's number. `_remaining` is null once the window has
    // lapsed, so an expired session stops claiming any period at all.
    final isOpen = left != null && live?.periodNo == p.no;
    // Only a live session with a KNOWN period should grey out the others. A
    // legacy session (no period_no) or a lapsed one previously made every row
    // read "Session live" and left no period openable.
    final blockedByOther =
        left != null && live?.periodNo != null && live!.periodNo != p.no;
    // Spent today and no longer live: one window per period per day, so this
    // can never be opened again until tomorrow.
    final spent = !isOpen && _usedPeriods.contains(p.no);
    final unresolved = p.venueId == null;
    return GlassmorphicCard(
      margin: const EdgeInsets.only(bottom: AppTheme.spacingSm),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('P${p.no}  ${p.start}–${p.end}',
                    style: AppTheme.headlineMedium.copyWith(fontSize: 15)),
                const SizedBox(height: 2),
                Text(
                  unresolved
                      ? 'No venue set'
                      : '${p.venueName ?? p.venueId}'
                          '${p.subject != null ? ' · ${p.subject}' : ''}',
                  style: AppTheme.labelSmall.copyWith(
                    color: unresolved ? Colors.orangeAccent : null,
                  ),
                ),
                if (p.isOverride || p.isSubstitute)
                  Text(
                    [
                      if (p.isOverride) 'moved',
                      if (p.isSubstitute) 'substitute',
                    ].join(' · '),
                    style: AppTheme.labelSmall.copyWith(color: Colors.cyanAccent),
                  ),
              ],
            ),
          ),
          if (isOpen) ...[
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.check_circle,
                        color: Colors.greenAccent, size: 18),
                    const SizedBox(width: 6),
                    Text(_fmt(left), style: AppTheme.bodyMedium),
                  ],
                ),
                TextButton(
                  style: TextButton.styleFrom(
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(0, 28),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: _busy ? null : _closeNow,
                  child: Text('Close now',
                      style: AppTheme.labelSmall.copyWith(color: Colors.orangeAccent)),
                ),
              ],
            ),
          ] else if (spent)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.task_alt, size: 18, color: AppTheme.textHint),
                const SizedBox(width: 6),
                Text('Done', style: AppTheme.labelSmall),
              ],
            )
          else
            TextButton(
              onPressed: _busy || unresolved || blockedByOther
                  ? null
                  : () => _openPeriod(p),
              child: Text(blockedByOther
                  ? 'P${live!.periodNo} live'
                  : (unresolved ? 'No venue' : 'Open')),
            ),
        ],
      ),
    );
  }
}
