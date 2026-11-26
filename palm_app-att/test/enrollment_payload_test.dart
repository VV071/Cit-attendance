import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:palmpay_enroll/models/palm_template.dart';
import 'package:palmpay_enroll/models/student_profile.dart';
import 'package:palmpay_enroll/services/hand_detector.dart';

/// The enrolment payload is what every future verification is scored against,
/// and it is scored SERVER-SIDE — so a student never sees it and cannot tell a
/// bad one from a bad palm.
///
/// The failure this file guards is specific and was reported from the field: a
/// genuine palm scoring ~0.46 while an impostor scored ~0.08. Right person,
/// wrong template. `submitAttendance` prefers the multi-template `embeddings`
/// array and only falls back to the single averaged `embedding`; measured on
/// 144 real crops, that fallback is the difference between an 11.1% and a
/// 28.7% false-reject rate. So if `embeddings` does not survive the trip into
/// Firestore, every scan afterwards is compared against one blurred vector and
/// the student is told their hand is the problem.
void main() {
  List<double> vec(double seed) =>
      List<double>.generate(256, (i) => (seed + i) / 1000.0);

  PalmTemplate tpl(double seed, {double? luma}) => PalmTemplate(
        vec: vec(seed),
        handSide: HandSide.right,
        modelVersion: 'palm_256_l2_fp32_v5',
        enrollLumaMean: luma,
        enrollLumaStd: 2.5,
        capturedAt: DateTime.utc(2026, 8, 20, 10),
      );

  StudentProfile enrolment({int passes = 4}) => StudentProfile.fromTemplate(
        studentId: 'AB1234',
        section: 'CSE-F',
        handSide: HandSide.right,
        template: Float32List.fromList(
            vec(0).map((e) => e.toDouble()).toList()),
        modelVersion: 'palm_256_l2_fp32_v5',
        consentAt: DateTime.utc(2026, 8, 20, 9),
        templates: [
          for (var i = 0; i < passes; i++) tpl(i * 10.0, luma: 90.0 + i * 12),
        ],
      );

  group('the enrolment payload carries every template', () {
    test('toFirestore writes the multi-template array, not just the average',
        () {
      final d = enrolment().toFirestore();

      // The array is what the server actually scores. Its absence is the
      // whole bug.
      expect(d['embeddings'], isA<List>());
      expect((d['embeddings'] as List).length, 4);
      expect(d['embedding_count'], 4);

      // The legacy averaged vector rides along for older readers, but it must
      // never be the ONLY thing sent.
      expect((d['embedding'] as List).length, 256);

      for (final e in (d['embeddings'] as List).cast<Map>()) {
        expect((e['vec'] as List).length, 256,
            reason: 'a template with the wrong length is dropped by the '
                "server's loadTemplates and silently reduces the count");
        expect(e['hand_side'], 'right');
        expect(e['model_version'], 'palm_256_l2_fp32_v5');
      }
    });

    test('every template carries the model version the server gates on', () {
      // loadTemplates drops any template whose model_version differs from the
      // deployed one. A template missing that field falls back to the
      // document-level value, so both must be present and agree — otherwise
      // the count silently drops and scoring falls back to the average.
      final d = enrolment().toFirestore();
      expect(d['model_version'], 'palm_256_l2_fp32_v5');
      for (final e in (d['embeddings'] as List).cast<Map>()) {
        expect(e['model_version'], d['model_version']);
      }
    });

    test('every template carries the hand side the server gates on', () {
      // Same shape of failure: loadTemplates rejects a template whose
      // hand_side differs from the probe's, before any comparison.
      final d = enrolment().toFirestore();
      for (final e in (d['embeddings'] as List).cast<Map>()) {
        expect(e['hand_side'], d['hand_side']);
      }
    });

    test('a round trip through Firestore preserves all four templates', () {
      final before = enrolment();
      final after = StudentProfile.fromFirestore(before.toFirestore());

      expect(after.templates.length, before.templates.length);
      expect(after.templateCount, 4);
      expect(after.handSide, before.handSide);
      expect(after.modelVersion, before.modelVersion);
      for (var i = 0; i < after.templates.length; i++) {
        expect(after.templates[i].vec, before.templates[i].vec);
        expect(after.templates[i].enrollLumaMean,
            before.templates[i].enrollLumaMean);
      }
    });

    test('the lighting spread survives, since it is what multi-template needs',
        () {
      // Templates that do not span a lighting range are near-duplicates and
      // buy nothing. The spread has to survive serialization or the flag that
      // reports it is computed from nothing.
      final after = StudentProfile.fromFirestore(enrolment().toFirestore());
      final spread = after.templateLumaSpread;
      expect(spread, isNotNull);
      expect(spread, closeTo(36.0, 0.001)); // 90 -> 126 across four passes
    });
  });

  group('degenerate enrolments are recognisable, not silent', () {
    test('a legacy single-template record still reads as enrolled', () {
      // The migration case: one averaged vector, no array. It must keep
      // working — but allTemplates reports ONE, which is the signal that this
      // record is on the weaker scoring path.
      final legacy = StudentProfile.fromFirestore({
        'student_id': 'AB1234',
        'hand_side': 'right',
        'embedding': vec(0),
        'model_version': 'palm_256_l2_fp32_v5',
        'consent': true,
        'consent_at': DateTime.utc(2026, 8, 20).toIso8601String(),
        'created_at': DateTime.utc(2026, 8, 20).toIso8601String(),
        'updated_at': DateTime.utc(2026, 8, 20).toIso8601String(),
      });
      expect(legacy.isEnrolled, isTrue);
      expect(legacy.templateCount, 1);
    });

    test('a roster-only document is not enrolled', () {
      final roster = StudentProfile.fromFirestore({
        'student_id': 'AB1234',
        'section': 'CSE-F',
        'created_at': DateTime.utc(2026, 8, 20).toIso8601String(),
      });
      expect(roster.isEnrolled, isFalse);
      expect(roster.templateCount, 0);
    });

    test('templates of the wrong length are dropped on read', () {
      // loadTemplates does the same server-side. Surfacing it here means a
      // truncated write shows up as a reduced count rather than as a wrong
      // score months later.
      final p = StudentProfile.fromFirestore({
        'student_id': 'AB1234',
        'hand_side': 'right',
        'model_version': 'v5',
        'embeddings': [
          {'vec': vec(0), 'hand_side': 'right', 'model_version': 'v5'},
          {'vec': [1.0, 2.0, 3.0], 'hand_side': 'right', 'model_version': 'v5'},
        ],
        'consent': true,
        'consent_at': DateTime.utc(2026, 8, 20).toIso8601String(),
        'created_at': DateTime.utc(2026, 8, 20).toIso8601String(),
        'updated_at': DateTime.utc(2026, 8, 20).toIso8601String(),
      });
      expect(p.templateCount, 1, reason: 'the 3-element vector must be dropped');
    });
  });

  group('erasure removes BOTH biometric shapes', () {
    test('withoutBiometrics clears the array as well as the legacy vector', () {
      // firestore.rules `isBiometricErasure` requires that NEITHER 'embedding'
      // nor 'embeddings' is present in the resulting document. Clearing only
      // one makes the erasure write itself permission-denied — and leaves the
      // biometric on the server while the phone shows "not enrolled".
      final cleared = enrolment().withoutBiometrics();
      expect(cleared.embedding, isEmpty);
      expect(cleared.templates, isEmpty);
      expect(cleared.isEnrolled, isFalse);
      expect(cleared.consent, isFalse);

      final d = cleared.toFirestore();
      expect(d.containsKey('embedding'), isFalse);
      expect(d.containsKey('embeddings'), isFalse);

      // The roster fields the ADVISOR owns must survive — erasing the palm
      // must not drop the student off their section.
      expect(cleared.section, 'CSE-F');
      expect(cleared.studentId, 'AB1234');
    });
  });
}
