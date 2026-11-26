import 'dart:typed_data';

import 'package:cloud_firestore/cloud_firestore.dart';

import 'firestore_ref.dart';
import 'package:cloud_functions/cloud_functions.dart';

import '../models/attendance_record.dart';
import '../models/attendance_session.dart';
import '../services/hand_detector.dart';
import 'location_service.dart';
import 'timetable_service.dart';
import 'wifi_scan_service.dart';
import 'wire_codec.dart';

/// Everything the attendance FLOW does client-side (spec §5). The client only
/// gathers evidence and calls the server — it never decides pass/fail. All
/// verdict logic lives in the `submitAttendance` Cloud Function.
class AttendanceService {
  final FirebaseFunctions _functions;
  final FirebaseFirestore _firestore;

  AttendanceService({FirebaseFunctions? functions, FirebaseFirestore? firestore})
      : _functions =
            functions ?? FirebaseFunctions.instanceFor(region: 'asia-south1'),
        _firestore = firestore ?? appFirestore;

  /// Finds the open session for a section, or null. Read-only; the server still
  /// re-checks the window on submit (this is a UX convenience only, spec §5.2).
  Future<AttendanceSession?> openSessionFor(String section) async {
    // "CSE-F" and "F" name the same section. Students carry the "CSE-<letter>"
    // spelling; year-3 sessions are written under the bare letter (the server
    // normalizes before building any path). A plain equality query on the
    // student's own string therefore matched NOTHING — the advisor's session
    // was open and the student was still told "no open session".
    //
    // Query BOTH spellings. `whereIn` is one round trip, and the two values are
    // identical when the section is already bare.
    final wanted = <String>{
      section,
      TimetableService.normalizeSectionId(section),
    }.toList();

    final snap = await _firestore
        .collection('attendance_sessions')
        .where('section', whereIn: wanted)
        .where('status', isEqualTo: 'open')
        .get();
    if (snap.docs.isEmpty) return null;

    // Several may come back (a stale one that was never closed, plus the live
    // one), so pick the first that is genuinely still inside its window rather
    // than whichever Firestore happened to return first.
    for (final d in snap.docs) {
      final s = AttendanceSession.fromFirestore(d.data(), d.id);
      if (s.isOpen) return s;
    }
    return null;
  }

  /// Single-use replay-protection token from the server (spec §5.3) — LEGACY.
  /// The live submit flow no longer calls this (see `submit`'s
  /// `idempotencyKey`, generated locally); kept only so a server still on the
  /// old protocol, or a caller that explicitly wants the nonce path, keeps
  /// working.
  Future<String> requestNonce() async {
    final res = await _functions.httpsCallable('requestNonce').call();
    return (res.data as Map)['nonce'] as String;
  }

  /// Submit the gathered evidence. Returns the server's decision — the client
  /// renders it, it does not compute it.
  ///
  /// Sends the packed wire format (int8+scale embedding, raw-byte Wi-Fi scan
  /// — BUILD BRIEF §1.2/§1.3): ~0.5 KB versus ~2.5 KB as plain JSON. Replay
  /// protection no longer needs a pre-flight nonce fetch — `idempotencyKey`
  /// is generated locally and the server enforces freshness via the session
  /// window, one-record-per-student-per-session, and a captured-payload
  /// reuse check (§1.4).
  Future<AttendanceDecision> submit({
    required String sessionId,
    required String idempotencyKey,
    required Float32List probeEmbedding,
    required HandSide handSide,
    required List<WifiAccessPointInfo> wifi,
    GpsReading? gps,
    required bool isMockLocation,
    required String deviceId,
    Map<String, dynamic>? illumination,
    Map<String, dynamic>? pose,
    Map<String, dynamic>? captureGates,
  }) async {
    final res = await _functions.httpsCallable('submitAttendance').call({
      'session_id': sessionId,
      'idempotency_key': idempotencyKey,
      'embedding_packed': WireCodec.packEmbeddingInt8(probeEmbedding),
      'hand_side': handSide.label,
      'wifi_packed': WireCodec.packWifiScan(wifi),
      'gps': gps?.toPayload(),
      'is_mock_location': isMockLocation,
      'device_id': deviceId,
      'client_timestamp': DateTime.now().toIso8601String(),
      // Illumination the probe was captured under. The server stores it next
      // to palm_score and, where the template carries the same stat, records
      // the delta — see issue.md, cross-illumination genuine rejects.
      'illumination': illumination,
      // Pose the probe was captured at — out-of-plane tilt is the largest
      // uncorrected nuisance factor. See issue.md.
      'pose': pose,
      // How many frames each capture gate rejected before this probe was
      // assembled. Two scans that produce equally valid vectors can differ by
      // an order of magnitude in how much work they took, and that difference
      // is the whole content of "it doesn't detect clearly on my phone" — a
      // complaint that was previously impossible to answer from the record.
      // Diagnostic only; the server stores it and nothing reads it to decide.
      'capture_gates': captureGates,
    });
    return AttendanceDecision.fromMap((res.data as Map).cast<String, dynamic>());
  }

  /// The student's own attendance history (spec §8 — students read only their
  /// own records).
  Stream<List<AttendanceRecord>> myRecords(String studentId) {
    return _firestore
        .collection('attendance')
        .where('student_id', isEqualTo: studentId)
        .snapshots()
        .map((s) => s.docs
            .map((d) => AttendanceRecord.fromFirestore(d.data(), d.id))
            .toList()
          ..sort((a, b) => (b.serverTimestamp ?? DateTime(0))
              .compareTo(a.serverTimestamp ?? DateTime(0))));
  }
}

/// The server's decision, mirrored client-side for display.
class AttendanceDecision {
  final String status; // present | rejected
  final String reason; // decision_reason
  final String? attendanceId;
  final double? palmScore;
  final int? wifiMatchCount;

  /// How many stored templates the probe was compared against, and which one
  /// won.
  ///
  /// The single most useful number when a genuine palm scores low. Multi-
  /// template enrolment stores one vector per capture pass and the server
  /// takes max() over them; a count of 1 therefore means the array never
  /// reached the server and the comparison fell back to the blurred average —
  /// or to an older enrolment entirely. That is a SYNC fault presenting as a
  /// palm fault, and without this the two are indistinguishable from the
  /// phone.
  final int? templateCount;
  final int? matchedTemplateIndex;

  const AttendanceDecision({
    required this.status,
    required this.reason,
    this.attendanceId,
    this.palmScore,
    this.wifiMatchCount,
    this.templateCount,
    this.matchedTemplateIndex,
  });

  bool get isPresent => status == 'present';

  factory AttendanceDecision.fromMap(Map<String, dynamic> m) => AttendanceDecision(
        status: m['status'] as String? ?? 'rejected',
        reason: m['decision_reason'] as String? ?? 'unknown',
        attendanceId: m['attendance_id'] as String?,
        palmScore: (m['palm_score'] as num?)?.toDouble(),
        wifiMatchCount: (m['wifi_match_count'] as num?)?.toInt(),
        templateCount: (m['template_count'] as num?)?.toInt(),
        matchedTemplateIndex: (m['matched_template_index'] as num?)?.toInt(),
      );

  /// UI message per reason (matches AttendanceRecord.reasonMessage).
  String get message => switch (reason) {
        'ok' => 'Attendance marked present.',
        'outside_session' => 'Attendance is not open for your section right now.',
        'wifi_mismatch' =>
          "You don't appear to be in the classroom. Move inside and try again.",
        'palm_below_threshold' => templateCount == 1
            // Enrolment stores one template per capture pass — four, normally.
            // Exactly one means the multi-template array is not on the server,
            // so this probe was scored against a single blurred average or an
            // older enrolment. Re-enrolling is the fix, and saying so beats
            // telling the student to hold their hand differently.
            ? "Palm didn't match closely enough — and only one stored template "
                "was available to compare against, which usually means your "
                "last enrolment did not finish uploading. Please enrol again."
            : "Palm didn't match your enrolled template closely enough.",
        'hand_side_mismatch' => 'Wrong hand — you enrolled the other palm.',
        'device_not_bound' => 'This device is not the one registered to your account.',
        'duplicate' => 'You have already been marked for this session.',
        'gps_out_of_campus' => "You don't appear to be on campus.",
        'classroom_not_configured' =>
          'Classroom not configured. Contact your advisor.',
        'not_enrolled' => 'You have not enrolled your palm yet.',
        'model_version_mismatch' =>
          'The palm model has been updated. Please re-enroll your palm — your '
              'previous scan is no longer compatible.',
        'section_not_assigned' =>
          'You have not been assigned to a section yet. Ask your coordinator '
              'or advisor to add you to a class, then try again.',
        // Legacy code from the removed pilot allowlist — see AttendanceRecord.
        'section_not_in_pilot' =>
          'Palm attendance is not enabled for your section. Your advisor will '
              'mark attendance manually.',
        'invalid_nonce' => 'Session expired — please try again.',
        'replayed_capture' =>
          'This scan was already used. Please scan your palm again.',
        'wifi_dominant_ap_missing' =>
          "You don't appear to be in the classroom. Move inside and try again.",
        _ => 'Attendance could not be verified.',
      };
}
