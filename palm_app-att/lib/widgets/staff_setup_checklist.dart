import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../config/app_theme.dart';
import '../providers/providers.dart';
import '../services/staff_service.dart';
import 'glassmorphic_card.dart';

/// One prerequisite for opening a year-3 period, with a concrete next action.
///
/// Replaces the old failure mode where an advisor tapped "Open attendance" and
/// got a single opaque snack bar ("missing a section or classroom") with no
/// indication of what specifically was missing or how to fix it. Every item
/// here states what is checked and what to do about it.
class _ChecklistItem {
  final String label;
  final bool done;
  final String pendingHint;
  final String actionLabel;
  final VoidCallback? onAction;

  const _ChecklistItem({
    required this.label,
    required this.done,
    required this.pendingHint,
    required this.actionLabel,
    this.onAction,
  });
}

/// Progress toward being able to open a year-3 period, computed live from the
/// four things `openSession` actually requires: an assigned section, an
/// enrolled staff palm, at least one fingerprinted venue, and at least one
/// timetable entry for the section (§1's precedence order bottoms out at
/// `venue_not_resolved` without one).
///
/// Each unmet item carries a button straight to the screen that fixes it,
/// rather than a message telling the advisor to "contact an admin" for
/// something they can do themselves in the app.
class StaffSetupChecklist extends ConsumerStatefulWidget {
  final StaffProfile staff;

  /// Re-fetches the PARENT's staff profile (and whatever else it holds, e.g.
  /// the open session). Needed because `palmEnrolled` lives on [staff], which
  /// this widget does not own — after the palm-enrol action returns, only the
  /// parent re-reading `staffProfileProvider` can make that item flip to done.
  /// Without this the progress bar would sit on stale state until the advisor
  /// manually hit the refresh icon, which defeats the point of showing
  /// progress at all.
  final Future<void> Function()? onRefresh;

  const StaffSetupChecklist({super.key, required this.staff, this.onRefresh});

  @override
  ConsumerState<StaffSetupChecklist> createState() => _StaffSetupChecklistState();
}

class _StaffSetupChecklistState extends ConsumerState<StaffSetupChecklist> {
  bool _loading = true;
  bool _venueFingerprinted = false;
  bool _timetableSet = false;

  @override
  void initState() {
    super.initState();
    _check();
  }

  @override
  void didUpdateWidget(covariant StaffSetupChecklist old) {
    super.didUpdateWidget(old);
    // Re-check when the section changes or a palm gets enrolled elsewhere —
    // this widget is rebuilt by the parent's own refresh, so a stale section
    // id here would silently check the wrong section's timetable.
    if (old.staff.section != widget.staff.section ||
        old.staff.palmEnrolled != widget.staff.palmEnrolled) {
      _check();
    }
  }

  Future<void> _check() async {
    // Callable from the action buttons AFTER an await (they push a screen, wait
    // for it to pop, then re-check), so this entry point itself needs the
    // guard — not just the setState further down.
    if (!mounted) return;
    final section = widget.staff.section ??
        (widget.staff.sections.isNotEmpty ? widget.staff.sections.first : null);
    setState(() => _loading = true);
    try {
      final results = await Future.wait([
        ref.read(classroomServiceProvider).fingerprinted(),
        if (section != null)
          ref.read(timetableServiceProvider).hasAnyEntries(section)
        else
          Future.value(false),
      ]);
      if (!mounted) return;
      setState(() {
        _venueFingerprinted = (results[0] as List).isNotEmpty;
        _timetableSet = results[1] as bool;
        _loading = false;
      });
    } catch (_) {
      // A failed check must not block the rest of the screen — show items as
      // pending (the honest default) rather than crash the home screen.
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final staff = widget.staff;
    final section = staff.section ?? (staff.sections.isNotEmpty ? staff.sections.first : null);

    final items = [
      _ChecklistItem(
        label: 'Section assigned',
        done: section != null,
        pendingHint: 'No section is on your staff record yet. A coordinator '
            'assigns this — it cannot be self-served.',
        actionLabel: 'Contact coordinator',
        onAction: null,
      ),
      _ChecklistItem(
        label: 'Palm enrolled',
        done: staff.palmEnrolled,
        pendingHint: 'Opening a period palm-verifies YOU first — that palm '
            'check is what starts the students\' 5-minute window.',
        actionLabel: 'Enrol my palm',
        onAction: () async {
          await Navigator.of(context)
              .pushNamed('/open-period', arguments: {'sectionId': section});
          await widget.onRefresh?.call();
          await _check();
        },
      ),
      _ChecklistItem(
        label: 'A venue is fingerprinted',
        done: _venueFingerprinted,
        pendingHint: 'No room has a Wi-Fi fingerprint yet. Until one does, '
            'every period fails venue_not_fingerprinted.',
        actionLabel: 'Fingerprint a venue',
        onAction: () async {
          await Navigator.of(context).pushNamed('/wifi-fingerprint');
          await _check();
        },
      ),
      _ChecklistItem(
        label: 'Timetable set for your section',
        done: _timetableSet,
        pendingHint: 'No period has a venue to resolve to yet. Until one '
            'does, attendance for this section fails venue_not_resolved for '
            'every period.',
        actionLabel: 'Set timetable',
        onAction: section == null
            ? null
            : () => Navigator.of(context)
                .pushNamed('/timetable-edit', arguments: {'sectionId': section})
                .then((_) => _check()),
      ),
    ];

    final remaining = items.where((i) => !i.done).length;
    if (_loading) {
      return const GlassmorphicCard(
        margin: EdgeInsets.zero,
        child: SizedBox(
          height: 24,
          child: Center(
            child: SizedBox(
              width: 16, height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          ),
        ),
      );
    }
    if (remaining == 0) return const SizedBox.shrink();

    final done = items.length - remaining;
    return GlassmorphicCard(
      margin: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text('Setup — $done of ${items.length} done',
                    style: AppTheme.headlineMedium.copyWith(fontSize: 16)),
              ),
              IconButton(
                tooltip: 'Recheck',
                icon: const Icon(Icons.refresh, size: 18),
                onPressed: _check,
              ),
            ],
          ),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: done / items.length,
              minHeight: 6,
              backgroundColor: AppTheme.textHint.withOpacity(0.2),
              valueColor: const AlwaysStoppedAnimation(AppTheme.accentCyan),
            ),
          ),
          const SizedBox(height: AppTheme.spacingSm),
          for (final item in items) _row(item),
        ],
      ),
    );
  }

  Widget _row(_ChecklistItem item) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              item.done ? Icons.check_circle : Icons.radio_button_unchecked,
              size: 18,
              color: item.done ? AppTheme.successGreen : AppTheme.textHint,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(item.label, style: AppTheme.bodyMedium),
                  if (!item.done) ...[
                    const SizedBox(height: 2),
                    Text(item.pendingHint, style: AppTheme.labelSmall),
                    if (item.onAction != null) ...[
                      const SizedBox(height: 4),
                      TextButton(
                        style: TextButton.styleFrom(
                          padding: EdgeInsets.zero,
                          minimumSize: const Size(0, 28),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: item.onAction,
                        child: Text(item.actionLabel,
                            style: AppTheme.labelSmall.copyWith(color: AppTheme.accentCyan)),
                      ),
                    ],
                  ],
                ],
              ),
            ),
          ],
        ),
      );
}
