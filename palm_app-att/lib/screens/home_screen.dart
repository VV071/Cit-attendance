import 'package:flutter/material.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../config/app_theme.dart';
import '../models/student_profile.dart';
import '../providers/providers.dart';
import '../services/hand_detector.dart';
import '../services/parity_test.dart';
import '../widgets/glassmorphic_card.dart';
import '../widgets/particle_background.dart';

/// Student home. Shows enrollment status (one palm per student) and the entry
/// point to mark attendance. Advisors/admins are routed to their own home from
/// the splash screen, so this screen is student-facing.
class HomeScreen extends ConsumerWidget {
  const HomeScreen({super.key});

  Future<void> _delete(BuildContext context, WidgetRef ref, StudentProfile profile) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: AppTheme.surfaceDark,
        title: Text('Delete Biometric Data?', style: AppTheme.headlineMedium),
        content: Text(
          'This permanently deletes your palm template from this device and the '
          'servers. You will need to re-enroll to mark attendance.\n\n'
          'You stay on your section roster, so you can re-enroll at any time '
          'without asking your advisor to add you again.',
          style: AppTheme.bodyMedium,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text('Cancel', style: TextStyle(color: Colors.white.withOpacity(0.6))),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: ElevatedButton.styleFrom(backgroundColor: AppTheme.errorRed),
            child: const Text('Delete Data'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      final svc = await ref.read(studentServiceProvider.future);
      await svc.deleteProfile(profile.studentId);
      ref.invalidate(studentProfileProvider);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Deleted from device — syncing to cloud…')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final studentId = ref.watch(studentIdProvider) ?? 'Student';
    final profileAsync = ref.watch(studentProfileProvider);
    final parityAsync = ref.watch(parityResultProvider);

    return Scaffold(
      body: ParticleBackground(
        particleCount: 30,
        child: SafeArea(
          child: RefreshIndicator(
            onRefresh: () async => ref.invalidate(studentProfileProvider),
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.all(AppTheme.spacingMd),
              children: [
                // Header
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('Welcome,', style: AppTheme.bodyMedium),
                          Text(studentId, style: AppTheme.displayMedium),
                        ],
                      ),
                    ),
                    IconButton(
                      onPressed: () =>
                          Navigator.of(context).pushNamed('/profile'),
                      icon: const Icon(Icons.account_circle_outlined,
                          color: AppTheme.textSecondary),
                      tooltip: 'My profile',
                    ),
                    IconButton(
                      onPressed: () async {
                        await ref.read(authServiceProvider).signOut();
                        if (context.mounted) {
                          Navigator.of(context).pushReplacementNamed('/signin');
                        }
                      },
                      icon: const Icon(Icons.logout, color: AppTheme.textSecondary),
                      tooltip: 'Sign Out',
                    ),
                  ],
                ).animate().fadeIn(duration: 400.ms),

                const SizedBox(height: AppTheme.spacingMd),

                // Attendance standing + what is open right now. Tapping opens
                // the full profile. Put here because "where do I stand" and
                // "can I mark right now" are the two questions this screen is
                // opened to answer, and neither had an answer on it before.
                const _AttendanceStrip(),

                const SizedBox(height: AppTheme.spacingMd),

                // Parity self-test warning
                parityAsync.maybeWhen(
                  data: (res) => res.status == ParityStatus.failed
                      ? _warningBanner(
                          'Model Parity Validation Failed: ${res.message}')
                      : const SizedBox.shrink(),
                  orElse: () => const SizedBox.shrink(),
                ),

                profileAsync.when(
                  loading: () => const Padding(
                    padding: EdgeInsets.all(40),
                    child: Center(child: CircularProgressIndicator(color: AppTheme.accentCyan)),
                  ),
                  error: (e, _) => _warningBanner('Could not load your profile: $e'),
                  data: (profile) {
                    // A template from a superseded model can't be matched, so
                    // surface it as needing re-enrollment here rather than
                    // letting it look enrolled right up until it fails.
                    final modelVersion =
                        ref.watch(deployConfigProvider).value?.modelVersion;
                    final usable = profile != null &&
                        (modelVersion == null
                            ? profile.isEnrolled
                            : profile.isUsableWith(modelVersion));
                    return usable
                        ? _enrolled(context, ref, profile)
                        : _notEnrolled(context, profile);
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }


  Widget _notEnrolled(BuildContext context, StudentProfile? profile) {
    final section = profile?.section;
    // Enrolled, but under a superseded model — a materially different state
    // from "never enrolled", and the copy should say so.
    final stale = profile?.isEnrolled ?? false;
    return Column(
      children: [
        const SizedBox(height: AppTheme.spacingLg),
        Icon(stale ? Icons.update : Icons.fingerprint_rounded,
            size: 72, color: Colors.white.withOpacity(0.2)),
        const SizedBox(height: AppTheme.spacingMd),
        Text(stale ? 'Re-enrollment needed' : 'No palm enrolled yet',
            style: AppTheme.headlineLarge, textAlign: TextAlign.center),
        const SizedBox(height: 8),
        Text(
          stale
              ? 'The palm recognition model was updated. Your earlier scan '
                  'can no longer be matched, so please enroll again.'
              : section != null
                  ? "You're on the roster for section $section. Enroll your palm to mark attendance."
                  : 'Enroll your palm once to enable attendance marking.',
          style: AppTheme.bodyMedium,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: AppTheme.spacingLg),
        SizedBox(
          width: double.infinity,
          child: ElevatedButton.icon(
            onPressed: () => Navigator.of(context).pushNamed('/consent'),
            icon: Icon(stale ? Icons.refresh : Icons.add_circle_outline),
            label: Text(stale ? 'Re-enroll Now' : 'Enroll Now'),
            style: ElevatedButton.styleFrom(
              backgroundColor: AppTheme.accentCyan,
              foregroundColor: AppTheme.backgroundDark,
              padding: const EdgeInsets.symmetric(vertical: 16),
            ),
          ),
        ),
      ],
    ).animate().fadeIn(delay: 200.ms);
  }

  Widget _enrolled(BuildContext context, WidgetRef ref, StudentProfile profile) {
    final isLeft = profile.handSide == HandSide.left;
    final dateStr = DateFormat('MMM d, yyyy · h:mm a').format(profile.updatedAt);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Big "Mark Attendance" CTA — the daily action.
        AccentGlassCard(
          margin: EdgeInsets.zero,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.how_to_reg_rounded, color: AppTheme.accentCyan),
                  const SizedBox(width: 8),
                  Text('Mark Attendance',
                      style: AppTheme.headlineMedium.copyWith(fontSize: 18)),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                'Scan your palm in class to mark yourself present.',
                style: AppTheme.bodyMedium,
              ),
              const SizedBox(height: 14),
              ElevatedButton.icon(
                onPressed: () => Navigator.of(context).pushNamed('/attendance'),
                icon: const Icon(Icons.front_hand_outlined),
                label: const Text('Start Attendance'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppTheme.accentCyan,
                  foregroundColor: AppTheme.backgroundDark,
                  minimumSize: const Size.fromHeight(48),
                ),
              ),
            ],
          ),
        ).animate().fadeIn(delay: 150.ms).slideY(begin: 0.1),

        const SizedBox(height: AppTheme.spacingLg),

        Text('Your Enrollment', style: AppTheme.headlineLarge),
        const SizedBox(height: AppTheme.spacingSm),

        GlassmorphicCard(
          margin: EdgeInsets.zero,
          child: Row(
            children: [
              Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: isLeft
                        ? [AppTheme.accentCyan.withOpacity(0.2), AppTheme.accentTeal.withOpacity(0.1)]
                        : [AppTheme.accentPurple.withOpacity(0.2), AppTheme.accentPink.withOpacity(0.1)],
                  ),
                  borderRadius: BorderRadius.circular(AppTheme.radiusMd),
                ),
                child: Transform(
                  alignment: Alignment.center,
                  transform: isLeft ? Matrix4.identity() : (Matrix4.identity()..scale(-1.0, 1.0)),
                  child: Icon(Icons.back_hand_rounded,
                      color: isLeft ? AppTheme.accentCyan : AppTheme.accentPurple, size: 28),
                ),
              ),
              const SizedBox(width: AppTheme.spacingMd),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('${isLeft ? 'Left' : 'Right'} Palm enrolled',
                        style: AppTheme.headlineMedium.copyWith(fontSize: 16)),
                    const SizedBox(height: 4),
                    Text('Updated $dateStr', style: AppTheme.bodySmall),
                    if (profile.assignedClassroom != null) ...[
                      const SizedBox(height: 4),
                      Text('Classroom: ${profile.assignedClassroom}',
                          style: AppTheme.bodySmall),
                    ],
                    const SizedBox(height: 6),
                    _syncBadge(profile.synced),
                  ],
                ),
              ),
            ],
          ),
        ).animate().fadeIn(delay: 250.ms),

        // An enrolment that is only on this phone is not an enrolment.
        //
        // Palm verification is a SERVER-side comparison against the Firestore
        // document, so a template stuck in the local cache cannot be matched
        // by anything. Worse, if an EARLIER enrolment did reach the server,
        // the student is not refused outright — they are scored against the
        // old template and told their palm did not match closely enough.
        //
        // The badge above already said "Pending", which reads as a background
        // detail. It is not: it is the difference between being able to mark
        // attendance and not.
        if (!profile.synced) ...[
          const SizedBox(height: AppTheme.spacingSm),
          _warningBanner(
            'This enrolment has not reached the server yet, so attendance '
            'will not work and other devices will not see it. Reconnect, then '
            'open Mark attendance to finish the upload — or re-enrol.',
          ),
        ],

        const SizedBox(height: AppTheme.spacingMd),

        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () => Navigator.of(context).pushNamed('/consent'),
                icon: const Icon(Icons.refresh),
                label: const Text('Re-enroll'),
              ),
            ),
            const SizedBox(width: AppTheme.spacingMd),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () => _delete(context, ref, profile),
                icon: const Icon(Icons.delete_outline, color: AppTheme.errorRed),
                label: const Text('Delete', style: TextStyle(color: AppTheme.errorRed)),
                style: OutlinedButton.styleFrom(
                  side: BorderSide(color: AppTheme.errorRed.withOpacity(0.5)),
                ),
              ),
            ),
          ],
        ).animate().fadeIn(delay: 350.ms),
      ],
    );
  }

  Widget _syncBadge(bool synced) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(
          color: (synced ? AppTheme.successGreen : AppTheme.warningAmber).withOpacity(0.15),
          borderRadius: BorderRadius.circular(AppTheme.radiusSm),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(synced ? Icons.cloud_done : Icons.cloud_upload_outlined,
                size: 12, color: synced ? AppTheme.successGreen : AppTheme.warningAmber),
            const SizedBox(width: 4),
            // "Not on server", not "Pending". Pending sounds like something
            // that will resolve itself; this will not, and it stops attendance
            // working until it does.
            Text(synced ? 'Synced' : 'Not on server',
                style: AppTheme.labelSmall.copyWith(
                    color: synced ? AppTheme.successGreen : AppTheme.warningAmber)),
          ],
        ),
      );

  Widget _warningBanner(String msg) => Container(
        padding: const EdgeInsets.all(12),
        margin: const EdgeInsets.only(bottom: AppTheme.spacingMd),
        decoration: BoxDecoration(
          color: AppTheme.errorRed.withOpacity(0.1),
          borderRadius: BorderRadius.circular(AppTheme.radiusMd),
          border: Border.all(color: AppTheme.errorRed.withOpacity(0.3)),
        ),
        child: Row(
          children: [
            const Icon(Icons.warning_amber_rounded, color: AppTheme.errorRed),
            const SizedBox(width: 12),
            Expanded(
              child: Text(msg, style: AppTheme.bodySmall.copyWith(color: AppTheme.errorRed)),
            ),
          ],
        ),
      );
}

/// Attendance standing, and whether a window is open right now.
///
/// A `ConsumerWidget` of its own rather than inline in [HomeScreen] so that
/// watching [attendanceSummaryProvider] rebuilds only this strip. Folded into
/// the parent it would rebuild the whole home screen — enrolment card, parity
/// banner and all — every time the summary refreshed.
class _AttendanceStrip extends ConsumerWidget {
  const _AttendanceStrip();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(attendanceSummaryProvider);

    return async.when(
      loading: () => Container(
        height: 62,
        decoration: BoxDecoration(
          color: AppTheme.surfaceDark,
          borderRadius: BorderRadius.circular(AppTheme.radiusLg),
          border: Border.all(color: AppTheme.border),
        ),
      ),
      // Silent on failure. This is a secondary readout on the home screen, and
      // the student's actual task — enrol, or mark attendance — is unaffected
      // by not being able to compute a percentage. The profile screen reports
      // the error properly, where looking at it IS the task.
      error: (_, __) => const SizedBox.shrink(),
      data: (s) {
        final open = s.openNow;
        final pct = s.percentage;
        return Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: () => Navigator.of(context).pushNamed('/profile'),
            borderRadius: BorderRadius.circular(AppTheme.radiusLg),
            child: Container(
              padding: const EdgeInsets.all(AppTheme.spacingMd),
              decoration: BoxDecoration(
                color: AppTheme.surfaceDark,
                borderRadius: BorderRadius.circular(AppTheme.radiusLg),
                border: Border.all(
                  color: open != null
                      ? AppTheme.accentCyan.withOpacity(0.55)
                      : AppTheme.border,
                ),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          pct == null
                              ? 'Attendance'
                              : '${pct.toStringAsFixed(1)}%',
                          style: AppTheme.dataMedium,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          pct == null
                              ? 'Not taken for your section yet'
                              : '${s.presentCount} of ${s.sessionsHeld} periods held',
                          style: AppTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                  if (open != null)
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        color: AppTheme.accentCyan.withOpacity(0.12),
                        borderRadius:
                            BorderRadius.circular(AppTheme.radiusSm),
                        border: Border.all(
                            color: AppTheme.accentCyan.withOpacity(0.35)),
                      ),
                      // The SUBJECT, where the timetable gives one — "Period 4
                      // open" is only actionable to a student who is carrying
                      // a timetable. `label` falls back to the period number
                      // when no subject resolved.
                      child: Text(
                        '${open.label} open',
                        style: AppTheme.labelSmall
                            .copyWith(color: AppTheme.accentCyan),
                      ),
                    )
                  else if (s.todayComplete)
                    Text('Today complete', style: AppTheme.labelSmall)
                  else if (s.pendingToday > 0)
                    Text('${s.pendingToday} periods left today',
                        style: AppTheme.labelSmall),
                  const SizedBox(width: AppTheme.spacingSm),
                  const Icon(Icons.chevron_right,
                      color: AppTheme.textHint, size: 20),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
