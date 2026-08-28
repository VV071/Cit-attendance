import 'package:cloud_firestore/cloud_firestore.dart';

import 'firestore_ref.dart';

import '../models/attendance_record.dart';
import '../models/attendance_session.dart';
import 'timetable_service.dart';

/// Advisor-side session control (spec §7). The advisor opens an attendance
/// window for their section, watches the live marked list, closes early, and
/// applies manual marking (absent / od / other) for students who fail or don't
/// attempt — preserving the human oversight the old advisor-device flow had.
///
/// Session docs use SERVER timestamps; the server enforces the window on every
/// submission regardless of what the client shows.
class SessionService {
  final FirebaseFirestore _firestore;
  SessionService({FirebaseFirestore? firestore})
      : _firestore = firestore ?? appFirestore;

  CollectionReference<Map<String, dynamic>> get _sessions =>
      _firestore.collection('attendance_sessions');

  Future<AttendanceSession> openSession({
    required String classroomId,
    required String section,
    required String advisorId,
    Duration window = const Duration(minutes: 10),
    String? rotatingCode,
  }) async {
    final ref = _sessions.doc();
    final closesAt = Timestamp.fromDate(DateTime.now().add(window));
    await ref.set({
      'classroom_id': classroomId,
      'section': section,
      'advisor_id': advisorId,
      'opened_at': FieldValue.serverTimestamp(),
      'closes_at': closesAt,
      'status': 'open',
      // THE FIELD THIS PATH WAS MISSING.
      //
      // `sessionsOn` — which both the advisor home and the period screen use
      // to work out which periods are already spent — queries
      // `where('date', isEqualTo: ...)`. A document with no `date` field
      // cannot match ANY equality on it, so every session opened through this
      // legacy path was invisible to that query. The screens then showed the
      // period as free, the advisor opened it, and the server refused with
      // `period_already_completed` — an app that contradicted itself.
      //
      // Campus-local, matching the server's own `campusNow().date`, so a
      // session opened at 01:00 IST from a phone set to UTC still files under
      // the right campus day.
      'date': CampusClock.today(),
      if (rotatingCode != null) 'rotating_code': rotatingCode,
    });
    // Read back from the SERVER so `opened_at` is the resolved timestamp
    // rather than the null a still-pending FieldValue reads back as from the
    // local cache — which parses to epoch 0 and makes a brand new session look
    // like it opened in 1970.
    //
    // Falls back to the cached read rather than failing the whole open: by
    // this point `set()` has already been acknowledged by the backend, so the
    // session genuinely exists and refusing to return it would be worse than
    // returning one with an approximate `opened_at`.
    DocumentSnapshot<Map<String, dynamic>> snap;
    try {
      snap = await ref.get(const GetOptions(source: Source.server));
    } catch (_) {
      snap = await ref.get();
    }
    return AttendanceSession.fromFirestore(snap.data()!, ref.id);
  }

  /// Close a window early.
  ///
  /// Writes `status` and NOTHING ELSE, deliberately. firestore.rules permits
  /// exactly one changed key on this collection
  /// (`affectedKeys().hasOnly(['status'])`) so that a client can end a window
  /// but never extend one, move it to another room, or reassign it. Adding a
  /// `closed_at` audit stamp here — however harmless it looks — is rejected by
  /// that rule as permission-denied, which would leave advisors unable to
  /// close a session at all. If a close timestamp is ever wanted, it has to be
  /// written by a Cloud Function, not from here.
  Future<void> closeSession(String sessionId) async {
    await _sessions.doc(sessionId).update({'status': 'closed'});
  }

  /// The advisor's currently open session — one that is BOTH flagged open and
  /// still inside its window.
  ///
  /// `status` alone is not enough. Nothing ever flips it to "closed" when the
  /// window lapses (the server only checks `closes_at` at submit time), so a
  /// finished session stayed "open" for ever. That made the period screen show
  /// "Session live" against every period and refuse to open a new one —
  /// permanently, until someone closed it by hand.
  ///
  /// Expired ones are closed here, lazily, as they are found. That keeps the
  /// data honest without needing a scheduled job, and it is safe to race: two
  /// clients writing status="closed" is idempotent.
  ///
  /// INDEX: `attendance_sessions (advisor_id ASC, status ASC)`.
  Future<AttendanceSession?> myOpenSession(String advisorId) async {
    final snap = await _sessions
        .where('advisor_id', isEqualTo: advisorId)
        .where('status', isEqualTo: 'open')
        .get();
    AttendanceSession? live;
    for (final d in snap.docs) {
      final s = AttendanceSession.fromFirestore(d.data(), d.id);
      if (s.isOpen) {
        live ??= s;
      } else {
        // Lapsed but still flagged open — tidy it up so it stops blocking.
        try {
          await d.reference.update({'status': 'closed'});
        } catch (_) {
          // Best effort. A failure here must not stop us returning the live
          // session (or null), which is what the UI actually needs.
        }
      }
    }
    return live;
  }

  /// Every session already created for a section on a date, whatever its
  /// status.
  ///
  /// INDEX: `attendance_sessions (section ASC, date ASC)` — declared in
  /// firestore.indexes.json. Without it this throws FAILED_PRECONDITION and
  /// both callers fall back to an empty set, which reads on screen as "every
  /// period is still free" and sends the advisor into a
  /// `period_already_completed` refusal.
  ///
  /// A period gets ONE attendance window per day: once its window has run, the
  /// server refuses to open it again (`period_already_completed`). The period
  /// list needs to show that BEFORE the advisor palm-verifies, otherwise the
  /// only way to discover a period is spent is to scan and be refused.
  Future<List<AttendanceSession>> sessionsOn(String section, String date) async {
    final wanted = <String>{
      section,
      TimetableService.normalizeSectionId(section),
    }.toList();
    final snap = await _sessions
        .where('section', whereIn: wanted)
        .where('date', isEqualTo: date)
        .get();
    return snap.docs
        .map((d) => AttendanceSession.fromFirestore(d.data(), d.id))
        .toList();
  }

  /// Live marked list for a session (attendance records as they land).
  Stream<List<AttendanceRecord>> liveRecords(String sessionId) {
    return _firestore
        .collection('attendance')
        .where('session_id', isEqualTo: sessionId)
        .snapshots()
        .map((s) => s.docs
            .map((d) => AttendanceRecord.fromFirestore(d.data(), d.id))
            .toList());
  }

  /// Manual marking (absent / od / other) — the advisor updates the human
  /// oversight fields. Rules allow staff to update `attendance`, but the server
  /// is the only writer of a "present" palm decision.
  Future<void> manualMark({
    required String attendanceId,
    required String status, // absent | od | other
    required String reason,
    required String advisorId,
  }) async {
    await _firestore.collection('attendance').doc(attendanceId).update({
      'status': status,
      'decision_reason': 'manual_$status',
      'manual_reason': reason,
      'marked_by_advisor': advisorId,
      'manual_marked_at': FieldValue.serverTimestamp(),
    });
  }
}
