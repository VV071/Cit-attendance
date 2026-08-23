import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../config/app_theme.dart';
import '../models/classroom.dart';
import '../providers/providers.dart';
import '../services/wifi_scan_service.dart';
import '../widgets/glassmorphic_card.dart';
import '../widgets/particle_background.dart';

/// Staff classroom Wi-Fi fingerprint capture (build brief §6). Stand in the
/// room, enter the classroom id, and run several scans a few seconds apart.
///
/// EXACTLY ONE access point is registered per classroom. The scan lists every
/// AP it can see — in a large building that can be dozens — and the staff
/// member picks the one that belongs to this room (strongest first,
/// pre-selected).
///
/// Storing the whole visible set was worse than storing nothing: matched
/// against 60-odd building-wide BSSIDs, a student two floors away still
/// passed, which defeats the presence check entirely. One AP means one
/// wall-mounted radio the student must physically be near.
///
/// Tradeoff worth knowing: the server's RSSI-profile match degrades to
/// "is that one AP in range, at roughly the right strength" — which is a
/// signal-strength check, not a room fingerprint. It cannot reliably separate
/// adjacent rooms served by the same radio. The staff-opened, palm-verified,
/// time-boxed session remains the real presence anchor; Wi-Fi is a supporting
/// check (README states this).
class WifiFingerprintScreen extends ConsumerStatefulWidget {
  const WifiFingerprintScreen({super.key});

  @override
  ConsumerState<WifiFingerprintScreen> createState() => _WifiFingerprintScreenState();
}

class _WifiFingerprintScreenState extends ConsumerState<WifiFingerprintScreen> {
  final _classroomCtrl = TextEditingController();
  Timer? _lookupDebounce;

  // Venue metadata. `room` becomes the human-readable venue name in a day plan
  // (without it the plan can only show the raw id); the rest is for the console
  // and for telling two similarly-named rooms apart.
  final _roomCtrl = TextEditingController();
  final _buildingCtrl = TextEditingController();
  final _floorCtrl = TextEditingController();
  bool _isLab = false;

  /// True once the admin has touched the classroom id field or the lab switch
  /// themselves. Guards the async prefills below: `initState` fetches the
  /// admin's own classroom via `staffProfileProvider.future`, and if that
  /// fetch is slow, it must not overwrite text the admin already typed while
  /// waiting on it. Without this flag the field could be silently wiped
  /// mid-entry — exactly what "I can't get text to stay" looks like.
  bool _classroomIdTouchedByUser = false;
  bool _isLabTouchedByUser = false;

  bool _scanning = false;
  bool _saving = false;
  bool _loadingExisting = false;

  /// Every AP the capture saw, strongest first — the candidates to choose from.
  List<WifiAccessPointInfo> _candidates = [];

  /// The single AP that will be written. Null until a capture produces one.
  WifiAccessPointInfo? _selected;

  /// The fingerprint already registered for the classroom in the id field.
  Classroom? _existing;

  /// Every venue that already has a fingerprint. Shown when no classroom id is
  /// typed, so an already-configured room stays VISIBLE until it is changed —
  /// previously this screen rendered completely empty on open (the id field
  /// starts blank now that classroom_id is no longer set on staff), which made
  /// a saved fingerprint look lost.
  List<Classroom> _registered = const [];
  bool _loadingRegistered = true;

  String? _error;
  String? _warning;

  @override
  void initState() {
    super.initState();
    // Prefill the admin's own classroom so the saved fingerprint shows up
    // immediately rather than only after they type the room id.
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final staff = await ref.read(staffProfileProvider.future);
      final id = staff?.classroomId;
      // The admin may already be typing by the time this network fetch
      // resolves. Back off entirely rather than stomp whatever is there.
      if (!mounted || id == null || id.isEmpty) return;
      if (_classroomIdTouchedByUser || _classroomCtrl.text.isNotEmpty) return;
      _classroomCtrl.text = id;
      await _loadExisting(id);
    });
    _loadRegistered();
  }

  /// All fingerprinted venues, for the always-visible list below.
  Future<void> _loadRegistered() async {
    try {
      final all = await ref.read(classroomServiceProvider).fingerprinted();
      if (!mounted) return;
      setState(() {
        _registered = all;
        _loadingRegistered = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loadingRegistered = false);
    }
  }

  @override
  void dispose() {
    _lookupDebounce?.cancel();
    _classroomCtrl.dispose();
    _roomCtrl.dispose();
    _buildingCtrl.dispose();
    _floorCtrl.dispose();
    super.dispose();
  }

  /// Fetch whatever is already registered for [id] so the admin can see the
  /// current fingerprint before deciding to overwrite it.
  Future<void> _loadExisting(String id) async {
    if (id.isEmpty) {
      setState(() => _existing = null);
      return;
    }
    setState(() => _loadingExisting = true);
    try {
      final room = await ref.read(classroomServiceProvider).get(id);
      if (mounted) setState(() {
        _existing = room;
        // Prefill so an edit does not silently blank the venue metadata.
        if (room != null) {
          if (_roomCtrl.text.isEmpty) _roomCtrl.text = room.room ?? '';
          if (_buildingCtrl.text.isEmpty) _buildingCtrl.text = room.building ?? '';
          if (_floorCtrl.text.isEmpty) _floorCtrl.text = room.floor ?? '';
          // Same rule as the text fields: don't clobber a choice the admin
          // already made themselves.
          if (!_isLabTouchedByUser) _isLab = room.isLab;
        }
      });
    } catch (_) {
      // A lookup failure is not worth an error banner — the admin is mid-typing
      // and the capture flow below still works.
      if (mounted) setState(() => _existing = null);
    } finally {
      if (mounted) setState(() => _loadingExisting = false);
    }
  }

  void _onClassroomChanged(String value) {
    _classroomIdTouchedByUser = true;
    _lookupDebounce?.cancel();
    _lookupDebounce = Timer(
      const Duration(milliseconds: 600),
      () => _loadExisting(value.trim().toUpperCase()),
    );
  }

  Future<void> _capture() async {
    setState(() {
      _scanning = true;
      _error = null;
      _warning = null;
      _candidates = [];
      _selected = null;
    });
    final result = await ref.read(wifiScanServiceProvider).captureFingerprint();
    if (!mounted) return;
    setState(() {
      _scanning = false;
      _candidates = result.aps;
      // Strongest AP is almost always the one in this room — pre-select it,
      // but leave the choice with the staff member, who knows which radio is
      // actually on the wall.
      _selected = result.aps.isNotEmpty ? result.aps.first : null;
      _error = switch (result.failure) {
        null => result.aps.isEmpty
            ? 'Scan succeeded but saw no access points. Move further into the '
                'room and capture again.'
            : null,
        WifiScanFailure.permissionDenied =>
          'Location permission is required to read Wi-Fi. Grant it in '
              'Settings → Apps → Cit Attendance → Permissions → Location.',
        WifiScanFailure.locationServiceOff =>
          'Turn on Location (the system toggle, not just the permission) — '
              'Android returns no BSSIDs while it is off.',
        WifiScanFailure.unsupported =>
          'This device cannot scan Wi-Fi. Capture the fingerprint from another '
              'phone.',
        WifiScanFailure.cannotScan =>
          'Could not scan. Turn Wi-Fi on, then wait about two minutes before '
              'retrying — Android limits an app to 4 Wi-Fi scans every 2 '
              'minutes and blocks the ones after that.',
      };
      _warning = _error == null ? _warnAbout(result) : null;
    });
  }

  /// Advisory checks on the AP that will actually be registered. None of these
  /// block saving — the staff member is standing in the room and knows more
  /// than we do.
  String? _warnAbout(WifiFingerprintCapture result) {
    final ap = _selected;
    if (ap == null) return null;
    if (_looksLikeHotspot(ap.ssid)) {
      return '"${ap.ssid}" looks like a personal hotspot. It walks out of the '
          'room with its owner and takes attendance with it — pick a '
          'wall-mounted campus AP instead.';
    }
    if (ap.rssi < -75) {
      return 'The strongest AP here is only ${ap.rssi} dBm. A weak radio '
          'is not seen reliably by every phone; students may be refused. '
          'Capture closer to the room\'s access point if you can.';
    }
    if (result.passesWithResults < 2) {
      return 'Only ${result.passesWithResults} scan pass returned results '
          '(Android throttling). What is listed below is usable, but '
          're-capturing in a few minutes gives more reliable signal readings.';
    }
    return null;
  }

  static bool _looksLikeHotspot(String ssid) {
    final s = ssid.toLowerCase();
    return s.contains('androidap') ||
        s.contains('iphone') ||
        s.contains('hotspot') ||
        s.contains('galaxy') ||
        s.contains('redmi') ||
        s.contains('oneplus');
  }

  Future<void> _save() async {
    final id = _classroomCtrl.text.trim().toUpperCase();
    final ap = _selected;
    if (id.isEmpty) {
      setState(() => _error = 'Enter the classroom id (e.g. C302).');
      return;
    }
    if (ap == null) {
      setState(() =>
          _error = 'Capture a fingerprint and choose an access point first.');
      return;
    }
    // Overwriting a registered fingerprint invalidates the room for every
    // student until the new AP is verified — make it a deliberate act.
    if (_existing?.isFingerprinted ?? false) {
      final confirmed = await _confirmOverwrite(id);
      if (!mounted || confirmed != true) return;
    }
    setState(() => _saving = true);
    try {
      // ONE access point, deliberately. Storing the whole visible set matched
      // students from two floors away; one AP means one wall-mounted radio
      // they must physically be near.
      //
      // min_bssid_matches is 1 because there IS only one — anything higher is
      // unsatisfiable and would refuse every student in the room.
      await ref.read(classroomServiceProvider).saveFingerprint(
            id,
            [ap],
            minBssidMatches: 1,
            room: _roomCtrl.text.trim().isEmpty ? id : _roomCtrl.text.trim(),
            building: _buildingCtrl.text.trim(),
            floor: _floorCtrl.text.trim(),
            isLab: _isLab,
          );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
              '$id registered to ${ap.ssid.isEmpty ? ap.bssid : ap.ssid}'),
        ),
      );
      // Re-read and show the stored record rather than popping. _loadExisting
      // is what actually proves the write landed: a fresh read, not a local
      // echo of what we just sent.
      setState(() {
        _candidates = [];
        _selected = null;
        _warning = null;
      });
      await _loadExisting(id);
      await _loadRegistered();
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = 'Save failed: $e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<bool?> _confirmOverwrite(String id) {
    final current = _existing!.wifiFingerprint.first;
    return showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: AppTheme.surfaceDark,
        title: Text('Replace $id fingerprint?', style: AppTheme.headlineMedium),
        content: Text(
          '$id is currently registered to ${current.ssid ?? '(hidden)'} '
          '(${current.bssid}). Replacing it means attendance in this room only '
          'works from the new access point.',
          style: AppTheme.bodyMedium,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(context, true),
            style: ElevatedButton.styleFrom(backgroundColor: AppTheme.errorRed),
            child: const Text('Replace'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        title: const Text('Classroom Wi-Fi Setup'),
      ),
      extendBodyBehindAppBar: true,
      body: ParticleBackground(
        particleCount: 20,
        child: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(AppTheme.spacingLg),
            children: [
              TextField(
                controller: _classroomCtrl,
                style: AppTheme.bodyLarge,
                textCapitalization: TextCapitalization.characters,
                onChanged: _onClassroomChanged,
                decoration: const InputDecoration(
                  labelText: 'Classroom ID',
                  hintText: 'C302',
                  prefixIcon: Icon(Icons.meeting_room_outlined, color: AppTheme.accentCyan),
                ),
              ),
              const SizedBox(height: AppTheme.spacingMd),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _roomCtrl,
                      style: AppTheme.bodyLarge,
                      decoration: const InputDecoration(
                        labelText: 'Room name',
                        hintText: 'Lab 2 / C302',
                      ),
                    ),
                  ),
                  const SizedBox(width: AppTheme.spacingSm),
                  SizedBox(
                    width: 96,
                    child: TextField(
                      controller: _floorCtrl,
                      style: AppTheme.bodyLarge,
                      decoration: const InputDecoration(labelText: 'Floor'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppTheme.spacingMd),
              TextField(
                controller: _buildingCtrl,
                style: AppTheme.bodyLarge,
                decoration: const InputDecoration(
                  labelText: 'Building',
                  hintText: 'Main block',
                ),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: _isLab,
                onChanged: (v) => setState(() {
                  _isLab = v;
                  _isLabTouchedByUser = true;
                }),
                title: Text('This is a lab', style: AppTheme.bodyMedium),
                subtitle: Text('Labs are common override targets when a class moves.',
                    style: AppTheme.labelSmall),
              ),
              const SizedBox(height: AppTheme.spacingLg),
              _registeredCard(),
              const SizedBox(height: AppTheme.spacingLg),
              GlassmorphicCard(
                margin: EdgeInsets.zero,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Stand inside the classroom, then capture.',
                        style: AppTheme.bodyMedium),
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton.icon(
                        onPressed: _scanning ? null : _capture,
                        icon: _scanning
                            ? const SizedBox(
                                width: 18, height: 18,
                                child: CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.wifi_find),
                        label: Text(_scanning
                            ? 'Scanning (several passes)…'
                            : 'Capture fingerprint'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppTheme.accentCyan,
                          foregroundColor: AppTheme.backgroundDark,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: AppTheme.spacingMd),
                Text(_error!, style: AppTheme.bodySmall.copyWith(color: AppTheme.errorRed)),
              ],
              if (_warning != null) ...[
                const SizedBox(height: AppTheme.spacingMd),
                Text(_warning!,
                    style: AppTheme.bodySmall.copyWith(color: AppTheme.warningAmber)),
              ],
              if (_candidates.isNotEmpty) ...[
                const SizedBox(height: AppTheme.spacingLg),
                Text('Choose this room\'s access point',
                    style: AppTheme.headlineMedium),
                const SizedBox(height: 4),
                Text(
                  '${_candidates.length} visible · strongest first. Exactly one '
                  'is registered per classroom.',
                  style: AppTheme.labelSmall,
                ),
                const SizedBox(height: AppTheme.spacingSm),
                ..._candidates.map(_candidateTile),
                const SizedBox(height: AppTheme.spacingLg),
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton.icon(
                    onPressed: _saving || _selected == null ? null : _save,
                    icon: const Icon(Icons.save_outlined),
                    label: Text(_saving ? 'Saving…' : 'Register selected AP'),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// Every venue that already has a fingerprint.
  ///
  /// Shown whenever the id field is empty — which is the state this screen
  /// OPENS in now that `classroom_id` is no longer set on staff records. It
  /// used to render nothing at all there, so a room that had been fingerprinted
  /// minutes earlier looked like it had never been saved. Tapping a row loads
  /// it for editing.
  /// Self-calibrating Wi-Fi boundary status (BUILD BRIEF Part 2 §2.4/§2.6) —
  /// honest about what's actually known: a venue starts on the generic
  /// default, learns its own boundary from real accepted-attendance samples,
  /// and is called out explicitly if that learning shows the room can't
  /// actually be told apart from its neighbours over Wi-Fi.
  String _calibrationLabel(Classroom c) {
    if (c.wifiIndiscriminate) return '⚠ Wi-Fi can\'t tell this room apart';
    if (c.boundaryDb == null) {
      return c.boundarySamples > 0
          ? 'Wi-Fi calibrating (${c.boundarySamples}/100)'
          : 'Wi-Fi: default boundary';
    }
    return 'Wi-Fi: learned ±${c.boundaryDb!.toStringAsFixed(0)} dB';
  }

  Widget _registeredList() {
    if (_loadingRegistered) {
      return const GlassmorphicCard(
        margin: EdgeInsets.zero,
        child: SizedBox(
          height: 20,
          child: Center(
            child: SizedBox(
                width: 16, height: 16,
                child: CircularProgressIndicator(strokeWidth: 2)),
          ),
        ),
      );
    }
    if (_registered.isEmpty) {
      return GlassmorphicCard(
        margin: EdgeInsets.zero,
        child: Row(
          children: [
            const Icon(Icons.wifi_off_outlined,
                size: 18, color: AppTheme.warningAmber),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'No venue is fingerprinted yet. Type a classroom id above and '
                'capture — until at least one room is registered, no period can '
                'be opened.',
                style: AppTheme.bodySmall,
              ),
            ),
          ],
        ),
      );
    }
    return GlassmorphicCard(
      margin: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Registered venues (${_registered.length})',
              style: AppTheme.headlineMedium.copyWith(fontSize: 15)),
          const SizedBox(height: 2),
          Text('Tap one to view or replace its access point.',
              style: AppTheme.labelSmall),
          const SizedBox(height: 10),
          for (final c in _registered)
            InkWell(
              onTap: () {
                _classroomIdTouchedByUser = true;
                _classroomCtrl.text = c.classroomId;
                _loadExisting(c.classroomId);
              },
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(
                  children: [
                    const Icon(Icons.check_circle,
                        size: 16, color: AppTheme.successGreen),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(c.room ?? c.classroomId,
                              style: AppTheme.bodyMedium),
                          Text(
                            [
                              c.classroomId,
                              if (c.building != null) c.building!,
                              '${c.wifiFingerprint.length} AP',
                              _calibrationLabel(c),
                            ].join(' · '),
                            style: AppTheme.labelSmall,
                          ),
                        ],
                      ),
                    ),
                    const Icon(Icons.chevron_right,
                        size: 18, color: AppTheme.textHint),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// The fingerprint currently registered for the classroom in the id field.
  Widget _registeredCard() {
    final id = _classroomCtrl.text.trim().toUpperCase();
    if (id.isEmpty) return _registeredList();
    if (_loadingExisting) {
      return GlassmorphicCard(
        margin: EdgeInsets.zero,
        child: Row(
          children: [
            const SizedBox(
                width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
            const SizedBox(width: 12),
            Text('Checking $id…', style: AppTheme.bodyMedium),
          ],
        ),
      );
    }

    final room = _existing;
    if (room == null || !room.isFingerprinted) {
      return GlassmorphicCard(
        margin: EdgeInsets.zero,
        child: Row(
          children: [
            const Icon(Icons.wifi_off_outlined, size: 18, color: AppTheme.warningAmber),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                room == null
                    ? '$id is not registered yet. Capturing here will create it.'
                    : '$id has no access point registered. Attendance there is '
                        'refused with classroom_not_configured until one is set.',
                style: AppTheme.bodySmall,
              ),
            ),
          ],
        ),
      );
    }

    final aps = [...room.wifiFingerprint]
      ..sort((a, b) => (b.typicalRssi ?? -999).compareTo(a.typicalRssi ?? -999));
    return GlassmorphicCard(
      margin: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.check_circle, size: 18, color: AppTheme.successGreen),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  aps.length == 1
                      ? 'Registered access point'
                      : 'Registered — ${aps.length} APs (older capture)',
                  style: AppTheme.headlineMedium.copyWith(fontSize: 15),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            [
              'needs ${room.minBssidMatches} match',
              '±${room.rssiTolerance} dBm tolerance',
              if (room.updatedAt != null) 'set ${_formatDate(room.updatedAt!)}',
              _calibrationLabel(room),
            ].join(' · '),
            style: AppTheme.labelSmall,
          ),
          if (room.wifiIndiscriminate) ...[
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(Icons.warning_amber_rounded,
                    size: 16, color: AppTheme.warningAmber),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Real attendance data shows this room\'s Wi-Fi signal is as '
                    'variable as the gap to its neighbours — Wi-Fi alone can\'t '
                    'reliably tell whether a student is in $id or next door. '
                    'Palm + the open session window are still enforced; '
                    'consider a closer-range check for this room.',
                    style: AppTheme.labelSmall.copyWith(color: AppTheme.warningAmber),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 10),
          for (final ap in aps)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(ap.ssid?.isNotEmpty == true ? ap.ssid! : '(hidden network)',
                            style: AppTheme.bodyMedium),
                        Text(ap.bssid, style: AppTheme.labelSmall),
                      ],
                    ),
                  ),
                  if (ap.typicalRssi != null)
                    Text('${ap.typicalRssi} dBm', style: AppTheme.labelSmall),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _candidateTile(WifiAccessPointInfo ap) {
    final selected = _selected?.bssid == ap.bssid;
    final hotspot = _looksLikeHotspot(ap.ssid);
    return GestureDetector(
      onTap: () => setState(() {
        _selected = ap;
        _warning = hotspot
            ? '"${ap.ssid}" looks like a personal hotspot — it moves with its '
                'owner. Prefer a wall-mounted campus AP.'
            : null;
      }),
      child: GlassmorphicCard(
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.all(12),
        child: Row(
          children: [
            Icon(
              selected ? Icons.radio_button_checked : Icons.radio_button_off,
              size: 18,
              color: selected ? AppTheme.accentCyan : AppTheme.textHint,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(ap.ssid.isEmpty ? '(hidden)' : ap.ssid,
                      style: AppTheme.bodyMedium),
                  Text(
                    hotspot ? '${ap.bssid} · looks like a hotspot' : ap.bssid,
                    style: AppTheme.labelSmall
                        .copyWith(color: hotspot ? AppTheme.warningAmber : null),
                  ),
                ],
              ),
            ),
            Text('${ap.rssi} dBm', style: AppTheme.labelSmall),
          ],
        ),
      ),
    );
  }

  static String _formatDate(DateTime d) {
    final l = d.toLocal();
    return '${l.day.toString().padLeft(2, '0')}/${l.month.toString().padLeft(2, '0')} '
        '${l.hour.toString().padLeft(2, '0')}:${l.minute.toString().padLeft(2, '0')}';
  }
}
