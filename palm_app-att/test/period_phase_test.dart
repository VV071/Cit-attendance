import 'package:flutter_test/flutter_test.dart';
import 'package:palmpay_enroll/services/timetable_service.dart';

/// [DayPlanPeriod]'s clock helpers decide what three separate screens show:
/// which period the advisor home offers to open, which row of the period list
/// is actionable, and whether a student's period reads as upcoming, open or
/// missed. They are pure functions of (period, minutes-since-midnight), which
/// is exactly why they take the instant as an argument — so they can be
/// checked here without faking a clock.
void main() {
  DayPlanPeriod p(String start, String end, {int no = 1}) =>
      DayPlanPeriod(no: no, start: start, end: end);

  int at(int h, int m) => h * 60 + m;

  group('phaseAt', () {
    final period = p('09:00', '09:50');

    test('before the start is upcoming', () {
      expect(period.phaseAt(at(8, 59)), PeriodPhase.upcoming);
      expect(period.phaseAt(at(0, 0)), PeriodPhase.upcoming);
    });

    test('the start minute is already live', () {
      expect(period.phaseAt(at(9, 0)), PeriodPhase.live);
    });

    test('inside the period is live', () {
      expect(period.phaseAt(at(9, 25)), PeriodPhase.live);
      expect(period.phaseAt(at(9, 49)), PeriodPhase.live);
    });

    test('the end minute is NOT live', () {
      // Half-open [start, end), matching openSession's own period gate. If the
      // end minute counted as live, two back-to-back periods would both report
      // live for a full minute — and the advisor home, which takes the FIRST
      // live period it finds, would offer to open the one that just ended.
      expect(period.phaseAt(at(9, 50)), PeriodPhase.over);
      expect(period.phaseAt(at(10, 0)), PeriodPhase.over);
    });

    test('back-to-back periods are never both live', () {
      final a = p('09:00', '09:50', no: 1);
      final b = p('09:50', '10:40', no: 2);
      for (var m = at(8, 55); m <= at(10, 45); m++) {
        final live = [a, b].where((x) => x.phaseAt(m) == PeriodPhase.live);
        expect(live.length, lessThanOrEqualTo(1),
            reason: 'two periods reported live at minute $m');
      }
      // And the handover is seamless — no gap where neither is live.
      expect(a.phaseAt(at(9, 49)), PeriodPhase.live);
      expect(b.phaseAt(at(9, 50)), PeriodPhase.live);
    });

    test('a period with no timing is untimed, not over', () {
      // The distinction matters: "no start/end time set for this period" is
      // something an advisor can fix, "period is over" is not, and showing the
      // second for the first sends them looking in the wrong place.
      expect(p('', '').phaseAt(at(9, 0)), PeriodPhase.untimed);
      expect(p('09:00', '').phaseAt(at(9, 0)), PeriodPhase.untimed);
      expect(p('nonsense', 'garbage').phaseAt(at(9, 0)), PeriodPhase.untimed);
      expect(p('25:00', '26:00').phaseAt(at(9, 0)), PeriodPhase.untimed);
    });

    test('an inverted or empty range is untimed rather than permanently live',
        () {
      expect(p('10:00', '09:00').phaseAt(at(9, 30)), PeriodPhase.untimed);
      expect(p('09:00', '09:00').phaseAt(at(9, 0)), PeriodPhase.untimed);
    });
  });

  group('remainingFrom / startsInFrom', () {
    final period = p('09:00', '09:50');

    test('remaining is null outside the period, and counts down inside it', () {
      expect(period.remainingFrom(at(8, 59)), isNull);
      expect(period.remainingFrom(at(9, 0)), const Duration(minutes: 50));
      expect(period.remainingFrom(at(9, 45)), const Duration(minutes: 5));
      expect(period.remainingFrom(at(9, 50)), isNull);
    });

    test('startsIn is null once the period has begun', () {
      expect(period.startsInFrom(at(8, 30)), const Duration(minutes: 30));
      expect(period.startsInFrom(at(9, 0)), isNull);
      expect(period.startsInFrom(at(9, 30)), isNull);
    });

    test('an untimed period yields neither', () {
      expect(p('', '').remainingFrom(at(9, 0)), isNull);
      expect(p('', '').startsInFrom(at(9, 0)), isNull);
    });
  });

  group('timeRange', () {
    test('renders both ends, or nothing at all', () {
      expect(p('09:00', '09:50').timeRange, '09:00 – 09:50');
      // Empty rather than a half-range: callers substitute their own wording
      // ("no timing set"), which is more use than "09:00 – ".
      expect(p('09:00', '').timeRange, '');
      expect(p('', '').timeRange, '');
    });
  });

  group('CampusClock', () {
    test('parses HH:mm and rejects what is not a time', () {
      expect(CampusClock.parseHhMm('00:00'), 0);
      expect(CampusClock.parseHhMm('09:05'), 545);
      expect(CampusClock.parseHhMm('23:59'), 1439);
      expect(CampusClock.parseHhMm('9:05'), 545);
      expect(CampusClock.parseHhMm(null), isNull);
      expect(CampusClock.parseHhMm(''), isNull);
      expect(CampusClock.parseHhMm('0900'), isNull);
      expect(CampusClock.parseHhMm('24:00'), isNull);
      expect(CampusClock.parseHhMm('09:60'), isNull);
      expect(CampusClock.parseHhMm('ab:cd'), isNull);
    });

    test('is IST regardless of the device timezone', () {
      // The whole point of the class: the server decides in Asia/Kolkata, so a
      // phone set to any other zone must not shift which period it thinks is
      // running. Derived from UTC, so this holds without a timezone database.
      final expected = DateTime.now().toUtc().add(CampusClock.istOffset);
      final actual = CampusClock.now();
      expect(actual.difference(expected).inSeconds.abs(), lessThan(2));
      expect(CampusClock.istOffset, const Duration(hours: 5, minutes: 30));
    });

    test('nowMinutes agrees with now()', () {
      final t = CampusClock.now();
      final m = CampusClock.nowMinutes();
      // Allow the minute to tick between the two reads.
      expect((m - (t.hour * 60 + t.minute)).abs(), lessThanOrEqualTo(1));
    });

    test('today() is the campus calendar date', () {
      expect(CampusClock.today(), matches(RegExp(r'^\d{4}-\d{2}-\d{2}$')));
      expect(CampusClock.today(),
          CampusClock.now().toIso8601String().substring(0, 10));
    });
  });
}
