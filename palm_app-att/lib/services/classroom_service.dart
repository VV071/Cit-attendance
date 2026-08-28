import 'package:cloud_firestore/cloud_firestore.dart';

import 'firestore_ref.dart';

import '../models/classroom.dart';
import 'wifi_scan_service.dart';

/// Reads classrooms and writes the Wi-Fi fingerprint. STAFF ONLY — enforced by
/// firestore.rules, which no longer lets ordinary students read this collection
/// at all.
///
/// The reason is that these documents carry `wifi_fingerprint`, and a
/// fingerprint is a matching SECRET: handing it to a client tells an attacker
/// exactly which BSSIDs at which strengths to fake. Students never needed it —
/// the phone scans, sends what it saw, and `submitAttendance` does the
/// comparison server-side. The only in-app reader is the staff fingerprint
/// capture screen.
class ClassroomService {
  final FirebaseFirestore _firestore;
  ClassroomService({FirebaseFirestore? firestore})
      : _firestore = firestore ?? appFirestore;

  CollectionReference<Map<String, dynamic>> get _col =>
      _firestore.collection('classrooms');

  Future<Classroom?> get(String classroomId) async {
    final snap = await _col.doc(classroomId).get();
    if (!snap.exists) return null;
    return Classroom.fromFirestore(snap.data()!);
  }

  Future<List<Classroom>> all() async {
    final snap = await _col.get();
    return snap.docs.map((d) => Classroom.fromFirestore(d.data())).toList();
  }

  /// Every venue that actually has a fingerprint — the only ones usable as a
  /// timetable entry, override, or OD target (the server refuses an
  /// unfingerprinted room with `venue_not_fingerprinted`).
  Future<List<Classroom>> fingerprinted() async {
    final all0 = await all();
    return all0.where((c) => c.isFingerprinted).toList();
  }

  /// Admin fingerprint capture (§7): write the chosen AP set onto the
  /// classroom. Preserves existing geo/config fields via merge.
  ///
  /// [minBssidMatches] is clamped to the number of APs actually stored. The
  /// server rejects a submission unless it matches at least this many of the
  /// registered BSSIDs, so a fingerprint of 1 AP with a threshold of 2 is
  /// unsatisfiable — every student in the room would be refused with
  /// `wifi_mismatch` and nothing in the UI would explain why.
  Future<void> saveFingerprint(
    String classroomId,
    List<WifiAccessPointInfo> aps, {
    int minBssidMatches = 2,
    String? room,
    String? building,
    String? floor,
    bool? isLab,
    int rssiTolerance = 12,
    double? boundaryDb,
  }) async {
    if (aps.isEmpty) {
      throw ArgumentError('Refusing to save an empty fingerprint for $classroomId');
    }
    final threshold = minBssidMatches.clamp(1, aps.length);
    await _col.doc(classroomId).set({
      'classroom_id': classroomId,
      // `room` is what students and staff see as the venue name in a day plan;
      // without it the plan falls back to the raw id.
      if (room != null && room.isNotEmpty) 'room': room,
      if (building != null && building.isNotEmpty) 'building': building,
      if (floor != null && floor.isNotEmpty) 'floor': floor,
      if (isLab != null) 'is_lab': isLab,
      'wifi_fingerprint': aps
          .map((a) => {'bssid': a.bssid.toLowerCase(), 'ssid': a.ssid, 'typical_rssi': a.rssi})
          .toList(),
      'min_bssid_matches': threshold,
      // How far an observed signal may sit from `typical_rssi` and still count.
      // The server matches on the RSSI-ranked PROFILE, not bare BSSID presence,
      // because roof-mounted routers mean adjacent rooms see the same APs at
      // nearly the same strength — set overlap alone cannot separate 301 from
      // 302. Stored per venue since labs and classrooms differ.
      'rssi_tolerance': rssiTolerance,
      // MANUALLY SET ROOM BOUNDARY (optional).
      //
      // How far the dominant AP's signal may fall between the advisor's scan
      // at session-open and a student's scan, in dB, before that student is
      // judged to be outside the room. The server learns this from accepted
      // attendance once a venue has enough samples; setting it here is the
      // staff member walking to the edge of the room and saying "this far".
      //
      // `boundary_manual` is what stops the learner overwriting it later — see
      // foldBoundarySample. Only written when a value is actually supplied, so
      // re-saving a fingerprint without touching the boundary leaves an
      // existing manual or learned value alone.
      if (boundaryDb != null) ...{
        'boundary_db': boundaryDb.clamp(
            Classroom.boundaryMinDb, Classroom.boundaryMaxDb),
        'boundary_manual': true,
        'boundary_set_at': DateTime.now().toIso8601String(),
      },
      'updated_at': DateTime.now().toIso8601String(),
    }, SetOptions(merge: true));
  }
}
