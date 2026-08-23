import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../config/app_theme.dart';
import '../models/classroom.dart';
import '../providers/providers.dart';
import '../services/timetable_service.dart';
import '../widgets/glassmorphic_card.dart';
import '../widgets/particle_background.dart';

/// YEAR 3 ONLY — set the recurring weekly timetable for a section.
///
/// This is the bottom of the §1 venue-resolution precedence (OD > override >
/// timetable > `venue_not_resolved`). Without at least one entry here, a
/// section has no resolvable venue for ANY period, and every attendance
/// attempt in it is rejected before the palm or Wi-Fi checks even run — this
/// screen is what was missing to make that fixable from the app at all.
class TimetableEditScreen extends ConsumerStatefulWidget {
  const TimetableEditScreen({super.key});

  @override
  ConsumerState<TimetableEditScreen> createState() => _TimetableEditScreenState();
}

class _TimetableEditScreenState extends ConsumerState<TimetableEditScreen> {
  String? _sectionId;
  List<TimetableEntry> _entries = const [];
  List<Classroom> _venues = const [];
  bool _loading = true;
  bool _saving = false;
  String? _message;
  bool _messageOk = false;

  // Add-entry form state.
  int _weekday = 1;
  int _periodNo = 1;
  String? _venueId;
  final _subjectCtrl = TextEditingController();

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
    _subjectCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final section = _sectionId;
    if (section == null) {
      setState(() => _loading = false);
      return;
    }
    setState(() => _loading = true);
    try {
      final results = await Future.wait([
        ref.read(timetableServiceProvider).listEntries(section),
        ref.read(classroomServiceProvider).fingerprinted(),
      ]);
      if (!mounted) return;
      setState(() {
        _entries = results[0] as List<TimetableEntry>;
        _venues = results[1] as List<Classroom>;
        // Re-validate rather than only defaulting when null: a venue can be
        // deleted or lose its fingerprint between loads, and a DropdownButton
        // whose `value` is not among its items throws at build time.
        final ids = _venues.map((v) => v.classroomId).toSet();
        if (_venueId == null || !ids.contains(_venueId)) {
          _venueId = _venues.isNotEmpty ? _venues.first.classroomId : null;
        }
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _messageOk = false;
        _message = 'Could not load: $e';
      });
    }
  }

  Future<void> _add() async {
    final section = _sectionId;
    final venue = _venueId;
    if (section == null) return;
    if (venue == null) {
      setState(() {
        _messageOk = false;
        _message = 'No fingerprinted venue available. Fingerprint a room first.';
      });
      return;
    }
    setState(() {
      _saving = true;
      _message = null;
    });
    try {
      final staff = await ref.read(staffProfileProvider.future);
      await ref.read(timetableServiceProvider).setTimetableEntry(
            sectionId: section,
            weekday: _weekday,
            periodNo: _periodNo,
            venueId: venue,
            subject: _subjectCtrl.text.trim().isEmpty ? null : _subjectCtrl.text.trim(),
            staffUid: staff?.uid,
          );
      _subjectCtrl.clear();
      if (!mounted) return;
      setState(() {
        _saving = false;
        _messageOk = true;
        _message = '${TimetableEntry.weekdayNames[_weekday]} P$_periodNo set.';
      });
      await _load();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _messageOk = false;
        _message = TimetableService.messageFor(e);
      });
    }
  }

  Future<void> _remove(TimetableEntry e) async {
    final section = _sectionId;
    if (section == null) return;
    setState(() => _saving = true);
    try {
      await ref.read(timetableServiceProvider).setTimetableEntry(
            sectionId: section,
            weekday: e.weekday,
            periodNo: e.periodNo,
            clear: true,
          );
      await _load();
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _messageOk = false;
        _message = 'Could not remove: $err';
      });
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        title: Text(_sectionId == null ? 'Timetable' : 'Timetable · $_sectionId'),
      ),
      extendBodyBehindAppBar: true,
      body: ParticleBackground(
        particleCount: 16,
        child: SafeArea(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : ListView(
                  padding: const EdgeInsets.all(AppTheme.spacingLg),
                  children: [
                    if (_sectionId == null)
                      Text('No section selected.', style: AppTheme.bodyMedium)
                    else ...[
                      if (_message != null)
                        Padding(
                          padding: const EdgeInsets.only(bottom: AppTheme.spacingMd),
                          child: GlassmorphicCard(
                            margin: EdgeInsets.zero,
                            child: Text(
                              _message!,
                              style: AppTheme.bodyMedium.copyWith(
                                color: _messageOk ? Colors.greenAccent : Colors.orangeAccent,
                              ),
                            ),
                          ),
                        ),
                      if (_venues.isEmpty)
                        GlassmorphicCard(
                          margin: EdgeInsets.zero,
                          child: Text(
                            'No venue is fingerprinted yet. Add one from '
                            '"Add / fingerprint a venue" before setting a '
                            'timetable — an entry pointing at an unfingerprinted '
                            'room fails every student in it.',
                            style: AppTheme.bodyMedium.copyWith(color: Colors.orangeAccent),
                          ),
                        )
                      else
                        _addForm(),
                      const SizedBox(height: AppTheme.spacingLg),
                      Text('Current week (${_entries.length})',
                          style: AppTheme.headlineMedium),
                      const SizedBox(height: AppTheme.spacingSm),
                      if (_entries.isEmpty)
                        Text(
                          'Nothing set yet. Every period below has no resolvable '
                          'venue, so attendance for this section fails '
                          'venue_not_resolved until at least one entry exists.',
                          style: AppTheme.bodyMedium,
                        )
                      else
                        ..._entries.map(_entryTile),
                    ],
                  ],
                ),
        ),
      ),
    );
  }

  Widget _addForm() => GlassmorphicCard(
        margin: EdgeInsets.zero,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Add a period', style: AppTheme.headlineMedium),
            const SizedBox(height: AppTheme.spacingSm),
            Row(
              children: [
                Expanded(
                  child: DropdownButtonFormField<int>(
                    value: _weekday,
                    decoration: const InputDecoration(labelText: 'Day'),
                    items: [
                      for (var w = 1; w <= 6; w++)
                        DropdownMenuItem(
                            value: w, child: Text(TimetableEntry.weekdayNames[w])),
                    ],
                    onChanged: (v) => setState(() => _weekday = v ?? 1),
                  ),
                ),
                const SizedBox(width: AppTheme.spacingSm),
                Expanded(
                  child: DropdownButtonFormField<int>(
                    value: _periodNo,
                    decoration: const InputDecoration(labelText: 'Period'),
                    items: [
                      for (var p = 1; p <= 8; p++)
                        DropdownMenuItem(value: p, child: Text('P$p')),
                    ],
                    onChanged: (v) => setState(() => _periodNo = v ?? 1),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppTheme.spacingSm),
            DropdownButtonFormField<String>(
              value: _venueId,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'Venue'),
              items: [
                for (final v in _venues)
                  DropdownMenuItem(
                    value: v.classroomId,
                    child: Text('${v.room ?? v.classroomId}'
                        '${v.building != null ? ' · ${v.building}' : ''}'),
                  ),
              ],
              onChanged: (v) => setState(() => _venueId = v),
            ),
            const SizedBox(height: AppTheme.spacingSm),
            TextField(
              controller: _subjectCtrl,
              style: AppTheme.bodyMedium,
              decoration: const InputDecoration(labelText: 'Subject (optional)'),
            ),
            const SizedBox(height: AppTheme.spacingMd),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                onPressed: _saving ? null : _add,
                child: Text(_saving ? 'Saving…' : 'Save period'),
              ),
            ),
          ],
        ),
      );

  Widget _entryTile(TimetableEntry e) {
    final venue = _venues.where((v) => v.classroomId == e.venueId).toList();
    final venueName = venue.isNotEmpty ? (venue.first.room ?? e.venueId) : e.venueId;
    return GlassmorphicCard(
      margin: const EdgeInsets.only(bottom: AppTheme.spacingSm),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('${e.weekdayName} · P${e.periodNo}', style: AppTheme.bodyLarge),
                Text(
                  '${venueName ?? '—'}${e.subject != null ? ' · ${e.subject}' : ''}',
                  style: AppTheme.labelSmall,
                ),
              ],
            ),
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline, size: 18),
            onPressed: _saving ? null : () => _remove(e),
          ),
        ],
      ),
    );
  }
}
