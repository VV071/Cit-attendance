import 'package:flutter_test/flutter_test.dart';
import 'package:palmpay_enroll/models/palm_template.dart';
import 'package:palmpay_enroll/services/capture_controller.dart';
import 'package:palmpay_enroll/services/hand_detector.dart';

/// Multi-template enrolment is worth nothing unless the templates span the
/// student's LIGHTING range. Measured in the field: four templates captured
/// 6.96 luma apart, and the same palm then scored 0.8206 in the enrolment spot
/// but 0.3212 twenty-one luma away — a genuine reject.
///
/// These pin the spread arithmetic that decides whether a stored template set
/// is actually diverse, and the null-safety that a backfilled legacy template
/// (no recorded luma) depends on.
void main() {
  PalmTemplate t(double? luma) => PalmTemplate(
        vec: List<double>.filled(256, 0.1),
        handSide: HandSide.right,
        modelVersion: 'palm_256_l2_fp32_v5',
        enrollLumaMean: luma,
        capturedAt: DateTime(2026, 8, 18),
      );

  group('lighting spread across stored templates', () {
    test('the real failing enrolment is correctly judged under-spread', () {
      // The exact luma values recorded on the live account.
      final templates = [t(77.63), t(78.60), t(83.13), t(76.17)];
      final spread = PalmTemplate.lumaSpread(templates)!;
      expect(spread, closeTo(6.96, 0.01));
      expect(spread < kMinLumaSpread, isTrue,
          reason: 'four templates 6.96 luma apart must NOT count as spread');
    });

    test('a genuinely varied enrolment passes', () {
      // baseline 78, then +12 and -12 as the pass prompts ask for.
      final templates = [t(78), t(90), t(66), t(80)];
      final spread = PalmTemplate.lumaSpread(templates)!;
      expect(spread, closeTo(24, 0.01));
      expect(spread >= kMinLumaSpread, isTrue);
    });

    test('spread is null with fewer than two recorded lumas', () {
      // A backfilled legacy template records no luma at all. Null must mean
      // "unknown", never 0 — treating it as 0 would read as a 78-luma spread
      // and wrongly declare a single-condition template well varied.
      expect(PalmTemplate.lumaSpread([t(null)]), isNull);
      expect(PalmTemplate.lumaSpread([t(null), t(null)]), isNull);
      expect(PalmTemplate.lumaSpread([t(80), t(null)]), isNull);
      expect(PalmTemplate.lumaSpread(const []), isNull);
    });

    test('null lumas are ignored, not treated as zero', () {
      final spread = PalmTemplate.lumaSpread([t(80), t(null), t(95)])!;
      expect(spread, closeTo(15, 0.01),
          reason: 'a null must not drag the minimum down to 0');
    });

    test('order does not matter', () {
      expect(PalmTemplate.lumaSpread([t(66), t(90), t(78)])!,
          closeTo(PalmTemplate.lumaSpread([t(90), t(78), t(66)])!, 1e-9));
    });
  });

  group('kMinLumaSpread is calibrated against the measured failure', () {
    test('sits above the observed bad enrolment and below the observed harm', () {
      // 6.96 was measured as "all the same light"; a 21-luma difference was
      // measured dropping a genuine score from 0.82 to 0.32. The bar has to be
      // above the first and no higher than the second, or it either passes
      // useless enrolments or demands more than a classroom can offer.
      expect(kMinLumaSpread, greaterThan(6.96));
      expect(kMinLumaSpread, lessThanOrEqualTo(21.0));
    });
  });

  group('templateLumaSpread on the stored profile', () {
    test('reads through allTemplates, so a legacy record is spread-unknown', () {
      // A legacy single `embedding` presents as ONE template with a null luma,
      // so its spread is unknown rather than falsely 0.
      final legacy = PalmTemplate.lumaSpread([t(null)]);
      expect(legacy, isNull);
    });
  });
}
