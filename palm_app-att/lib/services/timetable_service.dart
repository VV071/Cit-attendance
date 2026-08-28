import 'dart:convert';
import 'dart:typed_data';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_controller.dart' show PassTemplate;
import 'firestore_ref.dart';
import 'hand_detector.dart';
import 'wifi_scan_service.dart';
import 'wire_codec.dart';

/// Where a period sits relative to the clock.
///
/// [untimed] is NOT an error state — a timetable entry may legitimately carry
/// no start/end, and a period like that can never be judged against the clock.
/// It is kept distinct from [over] so the UI can say "no timing set for this
/// period" instead of the flatly wrong "period is over".
enum PeriodPhase { upcoming, live, over, untimed }

/// Campus wall-clock, in minutes since midnight Asia/Kolkata.
///
/// The whole system decides in campus-local time — `openSession` refuses a
/// period outside its own hours, day plans are keyed by IST date — while the
/// phone may be set to any timezone at all. Reading `DateTime.now().hour`
/// therefore puts a student in Dubai an hour and a half out of step with the
/// period they are standing in.
///
/// ADVISORY ONLY. This decides what the UI SHOWS — which period is
/// highlighted, what the countdown reads. It never decides what is permitted:
/// the server re-derives the period window from its own clock on every open
/// and every submission, so a phone with a wrong time sees a wrong screen and
/// gets exactly the same verdicts.
class CampusClock {
  CampusClock._();

  /// Asia/Kolkata is UTC+05:30 year-round — no DST, no historical shift within
  /// any period this app operates over — so the offset can be a constant
  /// rather than a timezone database.
  static const Duration istOffset = Duration(minutes: 330);

  /// Campus-local time now, derived from UTC so the device's own timezone
  /// setting cannot move it.
  static DateTime now() => DateTime.now().toUtc().add(istOffset);

  /// Minutes since campus midnight, 0..1439.
  static int nowMinutes() {
    final t = now();
    return t.hour * 60 + t.minute;
  }

  /// Campus-local calendar date as `yyyy-MM-dd`.
  static String today() => now().toIso8601String().substring(0, 10);

  /// Parse `"HH:mm"` (or `"H:mm"`) into minutes since midnight, or null if it
  /// is absent or malformed.
  ///
  /// Returns null rather than throwing or defaulting to 0: a period with a
  /// broken time string must read as [PeriodPhase.untimed], not as one that
  /// started at midnight and is therefore permanently over.
  static int? parseHhMm(String? s) {
    if (s == null) return null;
    final parts = s.trim().split(':');
    if (parts.length < 2) return null;
    final h = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    if (h == null || m == null) return null;
    if (h < 0 || h > 23 || m < 0 || m > 59) return null;
    return h * 60 + m;
  }
}

/// One period of a section's day, as the server resolved it.
class DayPlanPeriod {
  final int no;
  final String start;
  final String end;

  /// The RESOLVED venue — override or timetable default, already applied
  /// server-side. Null means nothing resolves for this period, and attendance
  /// for it will be rejected `venue_not_resolved` rather than falling back to
  /// some default room.
  final String? venueId;
  final String? venueName;
  final String? staffUid;
  final String? subject;
  final bool isOverride;
  final bool isSubstitute;

  const DayPlanPeriod({
    required this.no,
    required this.start,
    required this.end,
    this.venueId,
    this.venueName,
    this.staffUid,
    this.subject,
    this.isOverride = false,
    this.isSubstitute = false,
  });

  factory DayPlanPeriod.fromMap(Map m) => DayPlanPeriod(
        no: (m['no'] as num).toInt(),
        start: m['start'] as String? ?? '',
        end: m['end'] as String? ?? '',
        venueId: m['venue_id'] as String?,
        venueName: m['venue_name'] as String?,
        staffUid: m['staff_uid'] as String?,
        subject: m['subject'] as String?,
        isOverride: m['is_override'] as bool? ?? false,
        isSubstitute: m['is_substitute'] as bool? ?? false,
      );

  Map<String, dynamic> toJson() => {
        'no': no, 'start': start, 'end': end,
        'venue_id': venueId, 'venue_name': venueName,
        'staff_uid': staffUid, 'subject': subject,
        'is_override': isOverride, 'is_substitute': isSubstitute,
      };

  // ── Clock helpers ─────────────────────────────────────────────────────────
  //
  // All take `nowMinutes` rather than reading the clock themselves. A screen
  // rendering a list of periods must judge every row against ONE instant, or a
  // list drawn across a minute boundary can show two periods live at once. It
  // also makes every one of these directly testable without faking time.

  /// Start of this period, in minutes since campus midnight. Null when the
  /// period carries no usable start time.
  int? get startMinutes => CampusClock.parseHhMm(start);

  /// End of this period. Null when unusable — see [startMinutes].
  int? get endMinutes => CampusClock.parseHhMm(end);

  /// `"09:00 – 09:50"`, or an empty string when this period has no timing set.
  ///
  /// Empty rather than a placeholder so callers can choose their own wording;
  /// the period list says "no timing set", which is more use than a dash.
  String get timeRange =>
      (start.isEmpty || end.isEmpty) ? '' : '$start – $end';

  /// Where this period sits relative to [nowMinutes].
  ///
  /// The window is half-open, `[start, end)` — matching `openSession`'s own
  /// period gate exactly. A period is NOT live at its own end minute, so two
  /// back-to-back periods can never both report live.
  PeriodPhase phaseAt(int nowMinutes) {
    final s = startMinutes, e = endMinutes;
    if (s == null || e == null || e <= s) return PeriodPhase.untimed;
    if (nowMinutes < s) return PeriodPhase.upcoming;
    if (nowMinutes < e) return PeriodPhase.live;
    return PeriodPhase.over;
  }

  /// How long until this period starts, or null if it is not [upcoming].
  Duration? startsInFrom(int nowMinutes) {
    final s = startMinutes;
    if (s == null || nowMinutes >= s) return null;
    return Duration(minutes: s - nowMinutes);
  }

  /// How much of this period is left, or null if it is not [live].
  Duration? remainingFrom(int nowMinutes) {
    final s = startMinutes, e = endMinutes;
    if (s == null || e == null) return null;
    if (nowMinutes < s || nowMinutes >= e) return null;
    return Duration(minutes: e - nowMinutes);
  }
}

/// The one small document per section per day (build brief §3).
///
/// Deliberately contains NO Wi-Fi fingerprint data — fingerprints are matching
/// secrets and never leave the server. The phone scans, sends what it saw, and
/// the server compares.
class DayPlan {
  final String sectionId;
  final String date;
  final int year;
  final int version;
  final List<DayPlanPeriod> periods;
  final List<Map<String, dynamic>> breaks;
  final int studentWindowMinutes;

  const DayPlan({
    required this.sectionId,
    required this.date,
    required this.year,
    required this.version,
    required this.periods,
    required this.breaks,
    required this.studentWindowMinutes,
  });

  factory DayPlan.fromMap(Map m) => DayPlan(
        sectionId: m['section_id'] as String,
        date: m['date'] as String,
        year: (m['year'] as num?)?.toInt() ?? 0,
        version: (m['version'] as num?)?.toInt() ?? 0,
        periods: ((m['periods'] as List?) ?? const [])
            .map((e) => DayPlanPeriod.fromMap(e as Map))
            .toList(),
        breaks: ((m['breaks'] as List?) ?? const [])
            .map((e) => (e as Map).cast<String, dynamic>())
            .toList(),
        studentWindowMinutes:
            (m['student_window_minutes'] as num?)?.toInt() ?? 5,
      );

  Map<String, dynamic> toJson() => {
        'section_id': sectionId, 'date': date, 'year': year, 'version': version,
        'periods': periods.map((p) => p.toJson()).toList(),
        'breaks': breaks,
        'student_window_minutes': studentWindowMinutes,
      };
}

/// One recurring weekly entry: `timetable/{sectionId}/entries/{weekday}_{period}`.
class TimetableEntry {
  final int weekday; // 1=Mon .. 6=Sat
  final int periodNo;
  final String? venueId;
  final String? subject;
  final String? staffUid;

  const TimetableEntry({
    required this.weekday,
    required this.periodNo,
    this.venueId,
    this.subject,
    this.staffUid,
  });

  static const weekdayNames = ['', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
  String get weekdayName =>
      weekday >= 1 && weekday <= 6 ? weekdayNames[weekday] : '?';

  factory TimetableEntry.fromMap(Map m) => TimetableEntry(
        weekday: (m['weekday'] as num).toInt(),
        periodNo: (m['period_no'] as num).toInt(),
        venueId: m['venue_id'] as String?,
        subject: m['subject'] as String?,
        staffUid: m['staff_uid'] as String?,
      );
}

/// Result of a staff member palm-opening a period.
class OpenedSession {
  final String sessionId;
  final int periodNo;
  final String date;
  final String resolvedVenueId;
  final String venueSource;
  final DateTime closesAt;
  final int windowMinutes;
  final double staffPalmScore;

  const OpenedSession({
    required this.sessionId,
    required this.periodNo,
    required this.date,
    required this.resolvedVenueId,
    required this.venueSource,
    required this.closesAt,
    required this.windowMinutes,
    required this.staffPalmScore,
  });

  factory OpenedSession.fromMap(Map m) => OpenedSession(
        sessionId: m['session_id'] as String,
        periodNo: (m['period_no'] as num).toInt(),
        date: m['date'] as String,
        resolvedVenueId: m['resolved_venue_id'] as String,
        venueSource: m['venue_source'] as String? ?? 'timetable',
        closesAt:
            DateTime.fromMillisecondsSinceEpoch((m['closes_at_ms'] as num).toInt()),
        windowMinutes: (m['window_minutes'] as num?)?.toInt() ?? 5,
        staffPalmScore: (m['staff_palm_score'] as num?)?.toDouble() ?? 0,
      );
}

/// Client for the YEAR-3 timetable / venue / session endpoints.
///
/// Every call here reaches a function that re-checks the year server-side, so a
/// year-1/2/4 section cannot be driven through these paths even if the UI
/// somehow offered it. The client decides nothing: not the venue, not the
/// authorisation, not whether it is break time.
class TimetableService {
  final FirebaseFunctions _functions;
  TimetableService({FirebaseFunctions? functions})
      : _functions =
            functions ?? FirebaseFunctions.instanceFor(region: 'asia-south1');

  static String _cacheKey(String sectionId, String date) =>
      'day_plan_${sectionId}_$date';

  /// Today's plan for a section, cached locally and revalidated by VERSION.
  ///
  /// On a bad connection the common case must be cheap: we send the cached
  /// `version` and the server answers `{changed:false}` — a few bytes — instead
  /// of shipping the whole document again. The full plan only crosses the wire
  /// when it has actually changed.
  Future<DayPlan?> dayPlan(String sectionId, {String? date, bool forceRefresh = false}) async {
    final prefs = await SharedPreferences.getInstance();
    final d = date ?? _todayIst();
    final key = _cacheKey(sectionId, d);

    DayPlan? cached;
    final raw = prefs.getString(key);
    if (raw != null && !forceRefresh) {
      try {
        cached = DayPlan.fromMap(jsonDecode(raw) as Map);
      } catch (_) {
        await prefs.remove(key);
      }
    }

    try {
      final res = await _functions.httpsCallable('getDayPlan').call({
        'section_id': sectionId,
        'date': d,
        if (cached != null && !forceRefresh) 'known_version': cached.version,
      });
      final m = (res.data as Map).cast<String, dynamic>();
      if (m['changed'] == false && cached != null) return cached;
      final plan = DayPlan.fromMap((m['plan'] as Map));
      await prefs.setString(key, jsonEncode(plan.toJson()));
      return plan;
    } catch (e) {
      // Offline or the call failed: a cached plan is far better than nothing,
      // since it still tells staff which period and venue to expect.
      if (cached != null) return cached;
      rethrow;
    }
  }

  /// Palm-verify as the period's staff member and open the student window.
  ///
  /// The 5-minute window starts HERE — the session's life is anchored to a
  /// verified human being present at the start of it, not to a wall clock.
  Future<OpenedSession> openSessionWithPalm({
    required String sectionId,
    required int periodNo,
    required Float32List probeEmbedding,
    required HandSide handSide,
    // The advisor's own Wi-Fi scan, taken standing in the room right now.
    // Becomes the session's self-calibrating anchor (BUILD BRIEF Part 2) if
    // non-empty; an empty/omitted scan just means this session falls back to
    // the venue's stored fingerprint, same as before this shipped.
    List<WifiAccessPointInfo> wifi = const [],
    // How many frames each capture gate rejected building this probe. Staff
    // scan through the SAME pipeline students do, on the same range of phones,
    // so a device that cannot produce a clean palm frame locks an advisor out
    // of opening their own period — the most disruptive form of the fault.
    // Recorded for the same reason it is on a student's submission: so the
    // next report of "it won't scan on my phone" arrives with evidence.
    Map<String, dynamic>? captureGates,
  }) async {
    final res = await _functions.httpsCallable('openSession').call({
      'section_id': sectionId,
      'period_no': periodNo,
      // Packed transport (BUILD BRIEF §1.2) — the function decodes this the
      // same way as a student's submitAttendance probe.
      'embedding_packed': WireCodec.packEmbeddingInt8(probeEmbedding),
      'hand_side': handSide.label,
      if (wifi.isNotEmpty) 'wifi_packed': WireCodec.packWifiScan(wifi),
      'capture_gates': captureGates,
    });
    return OpenedSession.fromMap((res.data as Map));
  }

  /// Enrol this staff member's palm. Reuses the student capture pipeline
  /// unchanged; only the destination document differs (`staff/{uid}.palm`).
  Future<void> enrollStaffPalm({
    required Float32List template,
    required HandSide handSide,
    required String modelVersion,
    List<PassTemplate> passTemplates = const [],
    Map<String, dynamic>? illumination,
    Map<String, dynamic>? pose,
    Map<String, dynamic>? captureGates,
  }) async {
    await _functions.httpsCallable('enrollStaffPalm').call({
      // The averaged vector, still sent so anything reading the legacy single
      // `embedding` field keeps working.
      'embedding': template.toList(),
      // MULTI-TEMPLATE: the per-pass vectors kept SEPARATE, each with the
      // lighting it was captured under. This is what openSession scores
      // max() against — averaging them into one blurred template is what made
      // advisors unable to open their own periods.
      if (passTemplates.isNotEmpty)
        'embeddings': [
          for (final t in passTemplates)
            {
              'vec': t.vec.toList(),
              'enroll_luma_mean': t.lumaMean,
              'enroll_luma_std': t.lumaStd,
            },
        ],
      'hand_side': handSide.label,
      'model_version': modelVersion,
      'illumination': illumination,
      'pose': pose,
      'capture_gates': captureGates,
    });
  }

  Future<int?> setVenueOverride({
    required String sectionId,
    required String date,
    required int periodNo,
    String? venueId,
    String? reason,
    bool clear = false,
  }) async {
    final res = await _functions.httpsCallable('setVenueOverride').call({
      'section_id': sectionId, 'date': date, 'period_no': periodNo,
      'venue_id': venueId, 'reason': reason, 'clear': clear,
    });
    return ((res.data as Map)['day_plan_version'] as num?)?.toInt();
  }

  Future<int?> setODAssignment({
    required String sectionId,
    required String date,
    required String studentId,
    String? venueId,
    String? reason,
    bool clear = false,
  }) async {
    final res = await _functions.httpsCallable('setODAssignment').call({
      'section_id': sectionId, 'date': date, 'student_id': studentId,
      'venue_id': venueId, 'reason': reason, 'clear': clear,
    });
    return ((res.data as Map)['day_plan_version'] as num?)?.toInt();
  }

  Future<int?> setSubstitution({
    required String sectionId,
    required String date,
    required int periodNo,
    String? substituteStaffUid,
    String? originalStaffUid,
    bool clear = false,
  }) async {
    final res = await _functions.httpsCallable('setStaffSubstitution').call({
      'section_id': sectionId, 'date': date, 'period_no': periodNo,
      'substitute_staff_uid': substituteStaffUid,
      'original_staff_uid': originalStaffUid, 'clear': clear,
    });
    return ((res.data as Map)['day_plan_version'] as num?)?.toInt();
  }

  /// The recurring weekly default for (section, weekday, period). This is the
  /// bottom of the §1 venue-resolution precedence — without at least one of
  /// these, a section has no resolvable venue for any period and every
  /// attendance attempt is rejected `venue_not_resolved`. The `setTimetableEntry`
  /// Cloud Function existed server-side with no client caller until this —
  /// there was genuinely no way to reach it from the app.
  Future<int?> setTimetableEntry({
    required String sectionId,
    required int weekday, // 1=Mon .. 6=Sat
    required int periodNo,
    String? venueId,
    String? subject,
    String? staffUid,
    bool clear = false,
  }) async {
    final res = await _functions.httpsCallable('setTimetableEntry').call({
      'section_id': sectionId, 'weekday': weekday, 'period_no': periodNo,
      'venue_id': venueId, 'subject': subject, 'staff_uid': staffUid,
      'clear': clear,
    });
    return ((res.data as Map)['day_plan_version'] as num?)?.toInt();
  }

  /// "F" and "CSE-F" name the same section — see the identical
  /// `normalizeSectionId` in functions/timetable.js. Every write to
  /// `timetable/{id}/entries` goes through a Cloud Function that normalizes
  /// before building the path, so a client reading the RAW id it happens to be
  /// holding (typically `staff.section`, in the older "CSE-F" spelling) would
  /// read an empty collection while the real entries sit under "F". The two
  /// direct-read methods below must normalize the same way or they silently
  /// disagree with what the function actually wrote.
  static String normalizeSectionId(String id) {
    final s = id.trim();
    final i = s.lastIndexOf('-');
    return (i == -1 ? s : s.substring(i + 1)).toUpperCase();
  }

  /// Every recurring timetable entry for a section, across all weekdays.
  /// Read directly (not through a function) — firestore.rules already allows
  /// `get, list: if isStaff()` on this collection, and a plain list-and-parse
  /// needs no server round trip.
  Future<List<TimetableEntry>> listEntries(String sectionId) async {
    final snap = await appFirestore
        .collection('timetable/${normalizeSectionId(sectionId)}/entries')
        .get();
    return snap.docs.map((d) => TimetableEntry.fromMap(d.data())).toList()
      ..sort((a, b) {
        final w = a.weekday.compareTo(b.weekday);
        return w != 0 ? w : a.periodNo.compareTo(b.periodNo);
      });
  }

  /// Cheap existence check for the setup checklist — true the moment ANY
  /// period of ANY weekday resolves, without pulling every entry.
  Future<bool> hasAnyEntries(String sectionId) async {
    final snap = await appFirestore
        .collection('timetable/${normalizeSectionId(sectionId)}/entries')
        .limit(1)
        .get();
    return snap.docs.isNotEmpty;
  }

  /// Campus-local date (Asia/Kolkata). Only used to pick a cache key and to
  /// default a request — every decision that matters uses SERVER time.
  ///
  /// Delegates to [CampusClock] rather than recomputing the offset: two
  /// independent definitions of "today on campus" is exactly the kind of thing
  /// that agrees for months and then disagrees for one hour at a boundary,
  /// putting a cache key on one date and the screen on another.
  static String _todayIst() => CampusClock.today();

  /// Human-readable message for the year-3 rejection codes.
  static String messageFor(Object e) {
    if (e is FirebaseFunctionsException) {
      final m = e.message ?? e.code;
      return switch (m) {
        'not_authorised_for_period' =>
          "You aren't the staff member for this period. Only the timetabled "
              'staff, the section advisor, or a recorded substitute can open it.',
        'staff_not_enrolled' =>
          'Enrol your palm first — tap "Enrol my palm" below.',
        'model_version_mismatch' =>
          'The palm model changed since you enrolled. Please re-enrol your palm.',
        'palm_below_threshold' =>
          "Your palm didn't match closely enough. Try again in even lighting, "
              'holding your hand square to the camera.',
        'period_already_completed' =>
          'That period has already had its attendance window today. Each '
              'period can be opened once — pick another period.',
        'venue_not_resolved' =>
          'No venue is set for this period. Add a timetable entry or an '
              'override before opening it.',
        'venue_not_fingerprinted' =>
          "That room has no Wi-Fi fingerprint yet, so every student would fail. "
              'Fingerprint it first.',
        'during_break' => "It's a break for this year — sessions can't open now.",
        'hand_side_mismatch' => 'Wrong hand — you enrolled the other palm.',
        _ => m,
      };
    }
    return '$e';
  }
}
