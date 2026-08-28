/// An attendance window opened by an advisor for one section (spec §7, §8).
///
/// `opened_at` / `closes_at` are set from SERVER time when created; the server
/// enforces the window on every submission. The client copy is display-only.
class AttendanceSession {
  final String sessionId;
  final String classroomId;
  final String section;
  final String advisorId;
  final DateTime openedAt;
  final DateTime closesAt;
  final String status; // "open" | "closed"
  final String? rotatingCode; // optional defence-in-depth / iOS fallback

  /// Which period this session was opened for. Null on a LEGACY session (the
  /// old single-classroom flow had no concept of periods); set by the year-3
  /// `openSession` function. Without this the period-opening screen cannot
  /// tell WHICH period is currently live, so returning to it showed nothing as
  /// open even while a session was running.
  final int? periodNo;
  final String? resolvedVenueId;
  final bool openedViaPalm;

  /// Campus-local date (`yyyy-MM-dd`) this session belongs to.
  ///
  /// Written by the year-3 `openSession` function and queried directly by
  /// [SessionService.sessionsOn]. Null on sessions created by the legacy
  /// client-side path, which did not set one — anything reading this must fall
  /// back to deriving the day from [openedAt] rather than treating a null as
  /// "not today", or legacy sessions vanish from every per-day view.
  final String? date;

  /// What this period IS — subject, room name and timings, copied onto the
  /// session by `openSession` at the moment it was created.
  ///
  /// Denormalised on purpose. A student being told "Period 3 is open" has to
  /// go and find a timetable to know whether that is the class they are
  /// sitting in; being told "Computer Networks" does not. Resolving it from
  /// the day plan on every client would mean an extra fetch per student just
  /// to render a label, and no label at all whenever that fetch failed.
  ///
  /// Null on legacy sessions and on any session whose day plan could not be
  /// read when it opened — callers fall back to the period number.
  final String? subject;
  final String? venueName;
  final String? periodStart;
  final String? periodEnd;

  /// The subject if this session has one, else "Period N", else a generic
  /// label. The one-line answer to "which class is this?".
  String get label {
    if (subject != null && subject!.isNotEmpty) return subject!;
    if (periodNo != null) return 'Period $periodNo';
    return 'Attendance';
  }

  const AttendanceSession({
    required this.sessionId,
    required this.classroomId,
    required this.section,
    required this.advisorId,
    required this.openedAt,
    required this.closesAt,
    required this.status,
    this.rotatingCode,
    this.periodNo,
    this.resolvedVenueId,
    this.openedViaPalm = false,
    this.date,
    this.subject,
    this.venueName,
    this.periodStart,
    this.periodEnd,
  });

  bool get isOpen =>
      status == 'open' && DateTime.now().isBefore(closesAt);

  factory AttendanceSession.fromFirestore(Map<String, dynamic> d, String id) {
    DateTime parseTs(dynamic v) {
      if (v == null) return DateTime.fromMillisecondsSinceEpoch(0);
      // Firestore Timestamp has a toDate(); ISO strings are also accepted for
      // sessions created client-side before a server write lands.
      try {
        return (v as dynamic).toDate() as DateTime;
      } catch (_) {
        return DateTime.tryParse(v.toString()) ??
            DateTime.fromMillisecondsSinceEpoch(0);
      }
    }

    return AttendanceSession(
      sessionId: id,
      classroomId: d['classroom_id'] as String? ?? '',
      section: d['section'] as String? ?? '',
      advisorId: d['advisor_id'] as String? ?? '',
      openedAt: parseTs(d['opened_at']),
      closesAt: parseTs(d['closes_at']),
      status: d['status'] as String? ?? 'closed',
      rotatingCode: d['rotating_code'] as String?,
      periodNo: (d['period_no'] as num?)?.toInt(),
      resolvedVenueId: d['resolved_venue_id'] as String?,
      openedViaPalm: d['opened_via_palm'] as bool? ?? false,
      date: d['date'] as String?,
      subject: d['subject'] as String?,
      venueName: d['venue_name'] as String?,
      periodStart: d['period_start'] as String?,
      periodEnd: d['period_end'] as String?,
    );
  }
}
