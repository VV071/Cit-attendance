import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../config/app_theme.dart';
import '../models/student_profile.dart';
import '../providers/providers.dart';
import '../services/attendance_summary_service.dart';
import '../services/hand_detector.dart';
import '../services/timetable_service.dart';
import '../widgets/glassmorphic_card.dart';
import '../widgets/particle_background.dart';

/// The student's own record: who they are, how their attendance stands, what
/// today looks like period by period, and which device their account is tied
/// to.
///
/// Everything here is READ-ONLY apart from signing out. A student cannot edit
/// their section, their roster entry, or their attendance — those are staff
/// and server decisions — so this screen never pretends otherwise with a
/// disabled-looking form. What it does do is answer, in one place, the four
/// questions that previously required asking an advisor: what my percentage
/// is, which class is open right now, what I missed today, and why this phone
/// is or is not the one that can mark me present.
class StudentProfileScreen extends ConsumerStatefulWidget {
  const StudentProfileScreen({super.key});

  @override
  ConsumerState<StudentProfileScreen> createState() =>
      _StudentProfileScreenState();
}

class _StudentProfileScreenState extends ConsumerState<StudentProfileScreen> {
  Future<void> _refresh() async {
    // Both, and in this order: the summary is derived from the profile, so
    // refreshing only the summary would recompute it against a stale section
    // or enrolment date.
    ref.invalidate(studentProfileProvider);
    ref.invalidate(attendanceSummaryProvider);
    await ref.read(attendanceSummaryProvider.future).catchError(
          (_) => AttendanceSummary.empty,
        );
  }

  @override
  Widget build(BuildContext context) {
    final profileAsync = ref.watch(studentProfileProvider);
    final studentId = ref.watch(studentIdProvider) ?? '—';

    return Scaffold(
      backgroundColor: AppTheme.backgroundDark,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('My profile'),
      ),
      extendBodyBehindAppBar: true,
      body: ParticleBackground(
        particleCount: 18,
        child: SafeArea(
          child: RefreshIndicator(
            onRefresh: _refresh,
            color: AppTheme.accentCyan,
            backgroundColor: AppTheme.surfaceDark,
            child: ListView(
              // Always scrollable, so pull-to-refresh works even when the
              // content is short enough to fit — otherwise the one gesture
              // that recovers from a stale screen is unavailable exactly when
              // the screen is emptiest.
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(
                  AppTheme.spacingMd, 0, AppTheme.spacingMd, AppTheme.spacingXl),
              children: [
                _identityCard(studentId, profileAsync.value),
                const SizedBox(height: AppTheme.spacingMd),
                _standingCard(),
                const SizedBox(height: AppTheme.spacingMd),
                _todayCard(),
                const SizedBox(height: AppTheme.spacingMd),
                _enrolmentCard(profileAsync.value),
                const SizedBox(height: AppTheme.spacingMd),
                _deviceCard(profileAsync.value),
                const SizedBox(height: AppTheme.spacingLg),
                _signOutButton(),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ── Identity ──────────────────────────────────────────────────────────────

  Widget _identityCard(String studentId, StudentProfile? p) {
    return GlassmorphicCard(
      margin: EdgeInsets.zero,
      padding: const EdgeInsets.all(AppTheme.spacingLg),
      child: Row(
        children: [
          Container(
            width: 56,
            height: 56,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: AppTheme.accentGradient,
            ),
            child: Center(
              child: Text(
                studentId.isEmpty ? '?' : studentId.characters.first,
                style: AppTheme.headlineLarge
                    .copyWith(color: AppTheme.backgroundDark),
              ),
            ),
          ),
          const SizedBox(width: AppTheme.spacingMd),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(studentId, style: AppTheme.headlineLarge),
                const SizedBox(height: 4),
                Text(
                  [
                    if (p?.department != null) p!.department!,
                    if (p?.year != null) 'Year ${p!.year}',
                    if (p?.section != null) 'Section ${p!.section}',
                  ].join(' · '),
                  style: AppTheme.bodySmall,
                ),
                if (p?.section == null) ...[
                  const SizedBox(height: 4),
                  Text(
                    'No section assigned — ask your advisor.',
                    style: AppTheme.labelSmall
                        .copyWith(color: AppTheme.warningAmber),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ── Attendance standing ───────────────────────────────────────────────────

  Widget _standingCard() {
    final async = ref.watch(attendanceSummaryProvider);
    return _section(
      title: 'Attendance',
      child: async.when(
        loading: () => const Padding(
          padding: EdgeInsets.symmetric(vertical: AppTheme.spacingMd),
          child: Center(
            child: SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(
                  strokeWidth: 2, color: AppTheme.accentCyan),
            ),
          ),
        ),
        // Reported here, unlike on the home screen. On the home screen the
        // summary is a secondary readout and a failure is better swallowed;
        // here, looking at it IS the task, so a silent blank would just look
        // like the app had lost their attendance.
        error: (e, __) => Text(
          'Could not load your attendance right now. Pull down to retry.',
          style: AppTheme.bodySmall.copyWith(color: AppTheme.warningAmber),
        ),
        data: (s) {
          final pct = s.percentage;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    pct == null ? '—' : '${pct.toStringAsFixed(1)}%',
                    style: AppTheme.displayMedium.copyWith(
                      color: pct == null
                          ? AppTheme.textHint
                          : _toneFor(pct),
                      fontFeatures: null,
                    ),
                  ),
                  const SizedBox(width: AppTheme.spacingSm),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text(
                      pct == null
                          ? 'No classes taken yet'
                          : '${s.presentCount} of ${s.sessionsHeld} held',
                      style: AppTheme.bodySmall,
                    ),
                  ),
                ],
              ),
              if (pct != null) ...[
                const SizedBox(height: AppTheme.spacingSm),
                ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    value: (pct / 100).clamp(0.0, 1.0),
                    minHeight: 6,
                    backgroundColor: AppTheme.surfaceLight,
                    valueColor: AlwaysStoppedAnimation(_toneFor(pct)),
                  ),
                ),
              ],
              const SizedBox(height: AppTheme.spacingSm),
              Text(
                pct == null
                    ? 'Your percentage appears once your section has held its '
                        'first class after you enrolled.'
                    : 'Counted from the day you enrolled. Classes held before '
                        'that are not counted against you.',
                style: AppTheme.labelSmall,
              ),
            ],
          );
        },
      ),
    );
  }

  /// 75% is the usual campus minimum, so the colour changes where the
  /// consequence does rather than at arbitrary thirds.
  static Color _toneFor(double pct) {
    if (pct >= 75) return AppTheme.successGreen;
    if (pct >= 65) return AppTheme.warningAmber;
    return AppTheme.errorRed;
  }

  // ── Today, period by period ───────────────────────────────────────────────

  Widget _todayCard() {
    final async = ref.watch(attendanceSummaryProvider);
    return _section(
      title: 'Today',
      trailing: Text(
        DateFormat('EEE d MMM').format(CampusClock.now()),
        style: AppTheme.labelSmall,
      ),
      child: async.when(
        loading: () => const SizedBox(height: 40),
        error: (_, __) => const SizedBox.shrink(),
        data: (s) {
          if (s.today.isEmpty) {
            return Text(
              'No timetable for today.',
              style: AppTheme.bodySmall,
            );
          }
          final now = CampusClock.nowMinutes();
          return Column(
            children: [
              for (final t in s.today) _periodRow(t, now),
            ],
          );
        },
      ),
    );
  }

  /// One period of today.
  ///
  /// The SUBJECT leads, not the period number. A student knows they have
  /// Networks at 11; asking them to translate "period 4" against a timetable
  /// to work out whether the open window is the class they are sitting in is
  /// the whole reason this row exists.
  Widget _periodRow(TodayPeriod t, int nowMinutes) {
    final (Color tone, IconData icon, String state) = switch (t) {
      _ when t.isOpen => (AppTheme.accentCyan, Icons.how_to_reg, 'Open now'),
      _ when t.isPresent => (AppTheme.successGreen, Icons.check_circle, 'Present'),
      _ when t.isMissed => (AppTheme.errorRed, Icons.cancel_outlined, 'Missed'),
      _ when t.phaseAt(nowMinutes) == PeriodPhase.over =>
        (AppTheme.textHint, Icons.remove_circle_outline, 'Not taken'),
      _ => (AppTheme.textHint, Icons.schedule, 'Upcoming'),
    };

    final subject = t.subject;
    final title = (subject != null && subject.isNotEmpty)
        ? subject
        : 'Period ${t.no}';
    final detail = [
      if (subject != null && subject.isNotEmpty) 'P${t.no}',
      if (t.period.timeRange.isNotEmpty) t.period.timeRange,
      if (t.period.venueName != null || t.period.venueId != null)
        (t.period.venueName ?? t.period.venueId)!,
    ].join(' · ');

    return Padding(
      padding: const EdgeInsets.only(bottom: AppTheme.spacingSm),
      child: Row(
        children: [
          Icon(icon, size: 18, color: tone),
          const SizedBox(width: AppTheme.spacingSm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: AppTheme.bodyLarge.copyWith(fontSize: 15),
                    overflow: TextOverflow.ellipsis),
                if (detail.isNotEmpty)
                  Text(detail,
                      style: AppTheme.dataSmall
                          .copyWith(fontSize: 12, color: AppTheme.textHint),
                      overflow: TextOverflow.ellipsis),
              ],
            ),
          ),
          const SizedBox(width: AppTheme.spacingSm),
          Text(state, style: AppTheme.labelSmall.copyWith(color: tone)),
        ],
      ),
    );
  }

  // ── Palm enrolment ────────────────────────────────────────────────────────

  Widget _enrolmentCard(StudentProfile? p) {
    final enrolled = p?.isEnrolled ?? false;
    return _section(
      title: 'Palm enrolment',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                enrolled ? Icons.verified_user : Icons.gpp_maybe_outlined,
                size: 18,
                color: enrolled ? AppTheme.successGreen : AppTheme.warningAmber,
              ),
              const SizedBox(width: AppTheme.spacingSm),
              Text(
                enrolled ? 'Enrolled' : 'Not enrolled',
                style: AppTheme.bodyLarge.copyWith(fontSize: 15),
              ),
            ],
          ),
          if (enrolled && p != null) ...[
            const SizedBox(height: 6),
            _kv('Hand', p.handSide.label == 'left' ? 'Left palm' : 'Right palm'),
            _kv('Enrolled', DateFormat('d MMM yyyy').format(p.createdAt)),
            _kv('Model', p.modelVersion),
            if (!p.templateSpreadOk)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  'Your palm was enrolled under a narrow range of lighting, so '
                  'scans in very different light may not match. Re-enrolling '
                  'somewhere you can move between bright and shaded spots will '
                  'make it more reliable.',
                  style: AppTheme.labelSmall
                      .copyWith(color: AppTheme.warningAmber),
                ),
              ),
          ] else ...[
            const SizedBox(height: 6),
            Text('Enrol your palm before you can mark attendance.',
                style: AppTheme.bodySmall),
            const SizedBox(height: AppTheme.spacingSm),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                onPressed: () =>
                    Navigator.of(context).pushNamed('/consent'),
                child: const Text('Enrol now'),
              ),
            ),
          ],
        ],
      ),
    );
  }

  // ── Registered device ─────────────────────────────────────────────────────

  Widget _deviceCard(StudentProfile? p) {
    final bound = p?.boundDeviceId;
    return _section(
      title: 'Registered device',
      child: FutureBuilder<String>(
        future: ref.read(deviceServiceProvider).deviceId(),
        builder: (context, snap) {
          final thisDevice = snap.data;
          final isThis = bound != null && thisDevice != null && bound == thisDevice;
          if (bound == null) {
            return Text(
              'No device registered yet. The phone you enrol your palm on '
              'becomes your registered device.',
              style: AppTheme.bodySmall,
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    isThis ? Icons.smartphone : Icons.phonelink_erase_outlined,
                    size: 18,
                    color: isThis ? AppTheme.successGreen : AppTheme.warningAmber,
                  ),
                  const SizedBox(width: AppTheme.spacingSm),
                  Expanded(
                    child: Text(
                      isThis
                          ? 'This phone is your registered device'
                          : 'Your account is registered to a different phone',
                      style: AppTheme.bodyLarge.copyWith(fontSize: 15),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              // The id itself, shortened. Enough for a student to read out to
              // an advisor who is looking at the same value on their console,
              // and not enough to be useful to anyone else.
              _kv('Device', _shortId(bound)),
              if (p?.deviceBoundAt != null)
                _kv('Since',
                    DateFormat('d MMM yyyy').format(p!.deviceBoundAt!)),
              const SizedBox(height: 6),
              Text(
                isThis
                    ? 'Attendance can only be marked from this phone. Ask your '
                        'advisor to release it if you change devices.'
                    : 'Attendance will be refused on this phone. Sign in on '
                        'your registered device, or ask your advisor to '
                        'release the old one.',
                style: AppTheme.labelSmall.copyWith(
                    color: isThis ? AppTheme.textHint : AppTheme.warningAmber),
              ),
            ],
          );
        },
      ),
    );
  }

  static String _shortId(String id) =>
      id.length <= 12 ? id : '${id.substring(0, 6)}…${id.substring(id.length - 4)}';

  // ── Sign out ──────────────────────────────────────────────────────────────

  Widget _signOutButton() {
    return SizedBox(
      width: double.infinity,
      child: OutlinedButton.icon(
        icon: const Icon(Icons.logout, size: 18),
        label: const Text('Sign out'),
        style: OutlinedButton.styleFrom(
          foregroundColor: AppTheme.errorRed,
          side: BorderSide(color: AppTheme.errorRed.withOpacity(0.5)),
          padding: const EdgeInsets.symmetric(vertical: 14),
        ),
        onPressed: () async {
          final confirmed = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              backgroundColor: AppTheme.surfaceDark,
              title: Text('Sign out?', style: AppTheme.headlineMedium),
              content: Text(
                'Your palm enrolment stays registered — you can sign back in '
                'on this phone without enrolling again.',
                style: AppTheme.bodyMedium,
              ),
              actions: [
                TextButton(
                    onPressed: () => Navigator.of(ctx).pop(false),
                    child: const Text('Cancel')),
                ElevatedButton(
                  onPressed: () => Navigator.of(ctx).pop(true),
                  style: ElevatedButton.styleFrom(
                      backgroundColor: AppTheme.errorRed),
                  child: const Text('Sign out'),
                ),
              ],
            ),
          );
          if (confirmed != true || !mounted) return;
          await ref.read(authServiceProvider).signOut();
          if (!mounted) return;
          Navigator.of(context)
              .pushNamedAndRemoveUntil('/signin', (route) => false);
        },
      ),
    );
  }

  // ── Shared chrome ─────────────────────────────────────────────────────────

  Widget _section({
    required String title,
    required Widget child,
    Widget? trailing,
  }) {
    return GlassmorphicCard(
      margin: EdgeInsets.zero,
      padding: const EdgeInsets.all(AppTheme.spacingLg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(title.toUpperCase(),
                    style: AppTheme.labelSmall
                        .copyWith(letterSpacing: 1.2)),
              ),
              if (trailing != null) trailing,
            ],
          ),
          const SizedBox(height: AppTheme.spacingSm),
          child,
        ],
      ),
    );
  }

  Widget _kv(String k, String v) => Padding(
        padding: const EdgeInsets.only(top: 3),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 76,
              child: Text(k, style: AppTheme.labelSmall),
            ),
            Expanded(
              child: Text(v,
                  style: AppTheme.dataSmall.copyWith(fontSize: 12)),
            ),
          ],
        ),
      );
}
