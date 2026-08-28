import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';

import '../models/attendance_record.dart';
import '../models/attendance_session.dart';
import 'firestore_ref.dart';
import 'timetable_service.dart';

/// One period of today, and what happened to it.
///
/// Built by pairing the day plan (what was TIMETABLED) against the sessions
/// that were actually opened and the student's own records. All three are
/// needed: the plan alone cannot say whether a class was held, the sessions
/// alone cannot name the subject, and the records alone cannot tell "absent"
/// apart from "the period has not happened yet".
class TodayPeriod {
  final DayPlanPeriod period;

  /// The window opened for this period today, if one was. Null means the class
  /// has not been taken — which is NOT the same as the student being absent.
  final AttendanceSession? session;

  /// This student's record for that session, if they submitted at all.
  final AttendanceRecord? record;

  const TodayPeriod({required this.period, this.session, this.record});

  int get no => period.no;
  String? get subject => period.subject;

  /// A window is open for this period right now.
  bool get isOpen => session != null && session!.isOpen;

  /// The class was held (a window was opened), whether or not it is still open.
  bool get wasHeld => session != null;

  /// Marked present. Only ever true against a session that was actually held.
  bool get isPresent => record?.isPresent ?? false;

  /// Held, and this student was not marked present. The only state that
  /// actually costs the student attendance.
  bool get isMissed => wasHeld && !isOpen && !isPresent;

  /// Where this period sits on the campus clock.
  PeriodPhase phaseAt(int nowMinutes) => period.phaseAt(nowMinutes);
}

/// A period with a window open right now.
///
/// Carries the full [DayPlanPeriod] rather than just a number so callers can
/// name the SUBJECT, not only "period 3". Which class is open is the thing a
/// student actually needs to recognise — a period number alone means checking
/// a timetable to find out whether this is the one they are sitting in.
class OpenPeriod {
  final DayPlanPeriod period;
  final AttendanceSession session;

  const OpenPeriod({required this.period, required this.session});

  int get no => period.no;

  /// Prefers the SESSION's own subject over the day plan's.
  ///
  /// They are normally identical — `openSession` copies the subject off the
  /// plan as it writes the session — but where they differ the session is
  /// right: it records what the timetable said at the moment the class was
  /// opened, whereas the plan is re-derived on read and may already reflect an
  /// edit made since.
  String? get subject {
    final fromSession = session.subject;
    if (fromSession != null && fromSession.isNotEmpty) return fromSession;
    final fromPlan = period.subject;
    if (fromPlan != null && fromPlan.isNotEmpty) return fromPlan;
    return null;
  }

  String? get venue =>
      session.venueName ?? period.venueName ?? period.venueId ?? session.classroomId;

  /// A single line naming this period the way a student would: the subject if
  /// it is known, the period number if it is not.
  String get label => subject ?? 'Period $no';
}

/// The student's own attendance picture.
///
/// Built ENTIRELY from data a student may already read under firestore.rules:
/// their own `attendance` records, the `attendance_sessions` collection, and
/// the `getDayPlan` callable (which requires auth and nothing more). Nothing
/// here needed a rules change, and nothing here is authoritative — the server
/// remains the only writer of an attendance decision.
class AttendanceSummary {
  /// Attendance percentage, or null when no session has been held for this
  /// section since the student enrolled.
  ///
  /// NULL IS MEANINGFUL and must not be shown as 0%. A student in their first
  /// week has taken no classes, which is not the same as having missed them
  /// all — and "0%" on the home screen of someone who has done nothing wrong
  /// is the kind of thing that generates support requests.
  final double? percentage;

  /// Sessions held for this section since the student enrolled, and how many
  /// of them the student was marked present for.
  final int sessionsHeld;
  final int presentCount;

  /// The period with a window open right now, if any.
  final OpenPeriod? openNow;

  /// Today, period by period, in timetable order.
  final List<TodayPeriod> today;

  /// True when every period timetabled for today has had its window.
  final bool todayComplete;

  /// How many of today's periods have not been held yet.
  final int pendingToday;

  const AttendanceSummary({
    this.percentage,
    this.sessionsHeld = 0,
    this.presentCount = 0,
    this.openNow,
    this.today = const [],
    this.todayComplete = false,
    this.pendingToday = 0,
  });

  static const empty = AttendanceSummary();

  /// Periods held today that this student missed.
  int get missedToday => today.where((p) => p.isMissed).length;
}

/// Builds [AttendanceSummary] for one student.
///
/// Read-only and side-effect free. Every failure mode degrades rather than
/// throws where it sensibly can: a section with no day plan still yields a
/// percentage, and a day plan that cannot be fetched still yields today's
/// sessions. The one thing that does propagate is a failure to read the
/// student's own records, because a summary computed without them would
/// silently under-report attendance — better to show an error than a wrong
/// percentage.
class AttendanceSummaryService {
  final FirebaseFirestore _firestore;
  final TimetableService _timetable;

  AttendanceSummaryService({
    FirebaseFirestore? firestore,
    TimetableService? timetable,
  })  : _firestore = firestore ?? appFirestore,
        _timetable = timetable ?? TimetableService();

  Future<AttendanceSummary> forStudent({
    required String studentId,
    required String section,
    DateTime? enrolledAt,
  }) async {
    final today = CampusClock.today();

    // Sessions are keyed by the section spelling the WRITER used, and the two
    // spellings ("F" and "CSE-F") both occur in live data — the year-3
    // function normalizes, the legacy client path does not. Query for both or
    // half the sessions go missing, which shows up as an attendance
    // percentage that is quietly too high.
    final sectionKeys = <String>{
      section,
      TimetableService.normalizeSectionId(section),
    }.toList();

    final results = await Future.wait([
      _sessionsFor(sectionKeys),
      _myRecords(studentId),
      _planOrNull(section),
    ]);
    final sessions = results[0] as List<AttendanceSession>;
    final records = results[1] as List<AttendanceRecord>;
    final plan = results[2] as DayPlan?;

    // ── Standing ───────────────────────────────────────────────────────────
    // Only sessions from on or after the enrolment date count. A student who
    // enrolled in September is not absent for August: counting those would
    // open every new student's account at a punitive percentage they can
    // never recover from.
    final fromDate = enrolledAt == null
        ? null
        : enrolledAt.toUtc().add(CampusClock.istOffset);
    final counted = sessions.where((s) {
      if (fromDate == null) return true;
      // Compare on the calendar day, not the instant: a session opened earlier
      // on the same day the student enrolled still counts as one they were
      // present for if they marked it.
      return !_dayOf(s.openedAt).isBefore(_dayOf(fromDate));
    }).toList();

    final recordBySession = <String, AttendanceRecord>{
      for (final r in records) r.sessionId: r,
    };

    final presentCount = counted
        .where((s) => recordBySession[s.sessionId]?.isPresent ?? false)
        .length;
    final sessionsHeld = counted.length;
    final percentage =
        sessionsHeld == 0 ? null : (presentCount * 100.0) / sessionsHeld;

    // ── Today ──────────────────────────────────────────────────────────────
    final todaysSessions = sessions.where((s) => _isToday(s, today)).toList();
    final sessionByPeriod = <int, AttendanceSession>{};
    for (final s in todaysSessions) {
      final no = s.periodNo;
      if (no == null) continue;
      // If a period somehow has two sessions, prefer a live one — that is the
      // one the student can still act on.
      final existing = sessionByPeriod[no];
      if (existing == null || (!existing.isOpen && s.isOpen)) {
        sessionByPeriod[no] = s;
      }
    }

    final periods = plan?.periods ?? const <DayPlanPeriod>[];
    final todayList = [
      for (final p in periods)
        TodayPeriod(
          period: p,
          session: sessionByPeriod[p.no],
          record: sessionByPeriod[p.no] == null
              ? null
              : recordBySession[sessionByPeriod[p.no]!.sessionId],
        ),
    ];

    // The open window, paired with its period so the subject can be named.
    OpenPeriod? openNow;
    for (final t in todayList) {
      if (t.isOpen) {
        openNow = OpenPeriod(period: t.period, session: t.session!);
        break;
      }
    }
    // A session with no matching plan period (a legacy session, or a plan that
    // failed to load) still has to surface — a student must never be unable to
    // see that attendance is open just because the timetable did not resolve.
    if (openNow == null) {
      for (final s in todaysSessions) {
        if (!s.isOpen) continue;
        final no = s.periodNo;
        openNow = OpenPeriod(
          period: periods.firstWhere(
            (p) => p.no == no,
            orElse: () => DayPlanPeriod(no: no ?? 0, start: '', end: ''),
          ),
          session: s,
        );
        break;
      }
    }

    final pendingToday = todayList.where((t) => !t.wasHeld).length;

    return AttendanceSummary(
      percentage: percentage,
      sessionsHeld: sessionsHeld,
      presentCount: presentCount,
      openNow: openNow,
      today: todayList,
      // Vacuously "complete" with no periods would render "Today complete" on
      // a Sunday, or on any day the plan did not load. Require at least one
      // known period before claiming the day is done.
      todayComplete: todayList.isNotEmpty && pendingToday == 0,
      pendingToday: pendingToday,
    );
  }

  Future<List<AttendanceSession>> _sessionsFor(List<String> sectionKeys) async {
    final snap = await _firestore
        .collection('attendance_sessions')
        .where('section', whereIn: sectionKeys)
        .get();
    return snap.docs
        .map((d) => AttendanceSession.fromFirestore(d.data(), d.id))
        .toList();
  }

  Future<List<AttendanceRecord>> _myRecords(String studentId) async {
    final snap = await _firestore
        .collection('attendance')
        .where('student_id', isEqualTo: studentId)
        .get();
    return snap.docs
        .map((d) => AttendanceRecord.fromFirestore(d.data(), d.id))
        .toList();
  }

  /// The day plan, or null if this section does not have one.
  ///
  /// Day plans are year-3 only and `getDayPlan` throws `failed-precondition`
  /// for anything else. That is an expected answer, not a fault: a year-1
  /// student simply gets a summary with no per-period breakdown.
  Future<DayPlan?> _planOrNull(String section) async {
    try {
      return await _timetable.dayPlan(section);
    } catch (e) {
      debugPrint('[AttendanceSummary] no day plan for $section: $e');
      return null;
    }
  }

  /// Whether a session belongs to [date] (campus-local `yyyy-MM-dd`).
  ///
  /// Prefers the session's own `date` field, which the year-3 `openSession`
  /// function writes. Falls back to deriving it from `opened_at` for sessions
  /// created by the legacy client path, which does not set one — without that
  /// fallback a legacy session is invisible to every per-day view.
  bool _isToday(AttendanceSession s, String date) {
    if (s.date != null && s.date!.isNotEmpty) return s.date == date;
    final ist = s.openedAt.toUtc().add(CampusClock.istOffset);
    return ist.toIso8601String().substring(0, 10) == date;
  }

  static DateTime _dayOf(DateTime t) => DateTime(t.year, t.month, t.day);
}
