import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:palmpay_enroll/services/liveness_detector.dart';
import 'package:palmpay_enroll/services/luma_view.dart';
import 'package:palmpay_enroll/services/quality_gate.dart';

/// A camera plane is not a packed `width * height` array — Android's HAL is
/// free to pad every row out to an aligned `bytesPerRow`, and at
/// ResolutionPreset.medium a 720-wide frame commonly arrives with a stride of
/// 768.
///
/// [QualityGate] and [LivenessDetector] used to index the plane as
/// `y * width + x`, which is only correct when the stride happens to equal the
/// width. On a padding device that sheared the image and averaged the padding
/// bytes into the brightness — so the same build behaved differently on two
/// phones, which is the shape of the field report this file exists to close.
/// The measured effect at real capture geometry is tabulated on [LumaView];
/// the damaging one is sharpness, inflated 2.7x by measuring the shear, which
/// silently defeated the blur gate.
///
/// Every test here builds the SAME image twice, once packed and once padded,
/// and asserts the two measure identically. The old tests could not have caught
/// this: they all built frames with `bytesPerRow == width`.
void main() {
  const w = 160, h = 120;
  const pad = 48; // rowStride = 208, a realistic alignment pad

  /// Deterministic image content with real structure: a bright centre disc on
  /// a gradient, plus fine noise. Flat or random content would hide an
  /// indexing error — a gradient with a disc will not.
  int pixelAt(int x, int y) {
    final dx = x - w / 2, dy = y - h / 2;
    final disc = math.sqrt(dx * dx + dy * dy) < 40 ? 70 : 0;
    final noise = ((x * 37 + y * 61) % 17);
    return (60 + x * 40 ~/ w + y * 25 ~/ h + disc + noise).clamp(0, 255);
  }

  Map<dynamic, dynamic> plane(Uint8List b, int rowBytes, int pw, int ph,
          {int bytesPerPixel = 1}) =>
      {
        'bytes': b,
        'bytesPerPixel': bytesPerPixel,
        'bytesPerRow': rowBytes,
        'width': pw,
        'height': ph,
      };

  /// A YUV420 frame whose Y plane has [padBytes] of padding on every row.
  ///
  /// The padding is filled with 0 — what a freshly allocated buffer holds, and
  /// the value that most clearly exposes the old code averaging padding into
  /// the image.
  CameraImage makeFrame(int padBytes) {
    final yStride = w + padBytes;
    final y = Uint8List(yStride * h);
    for (var j = 0; j < h; j++) {
      for (var i = 0; i < w; i++) {
        y[j * yStride + i] = pixelAt(i, j);
      }
    }
    const uvW = w ~/ 2, uvH = h ~/ 2;
    final uvStride = uvW + padBytes;
    final u = Uint8List(uvStride * uvH);
    final v = Uint8List(uvStride * uvH);
    for (var j = 0; j < uvH; j++) {
      for (var i = 0; i < uvW; i++) {
        u[j * uvStride + i] = 110;
        v[j * uvStride + i] = 140;
      }
    }

    // The map-based constructor is deprecated but public, and it is the only
    // one that does not drag camera_platform_interface in as a direct
    // dependency — see the note in preprocessing_equivalence_test.dart.
    // ignore: deprecated_member_use
    return CameraImage.fromPlatformData(<dynamic, dynamic>{
      'format': 35, // android.graphics.ImageFormat.YUV_420_888
      'width': w,
      'height': h,
      'lensAperture': null,
      'sensorExposureTime': null,
      'sensorSensitivity': null,
      'planes': <dynamic>[
        plane(y, yStride, w, h),
        plane(u, uvStride, uvW, uvH),
        plane(v, uvStride, uvW, uvH),
      ],
    });
  }

  group('LumaView', () {
    test('reads the correct pixel through a padded row stride', () {
      final view = LumaView.of(makeFrame(pad));
      expect(view.rowStride, w + pad);
      expect(view.isValid, isTrue);
      for (final p in const [[0, 0], [1, 0], [159, 0], [0, 119], [80, 60], [159, 119]]) {
        expect(view.at(p[0], p[1]), pixelAt(p[0], p[1]),
            reason: 'pixel (${p[0]},${p[1]}) misread');
      }
    });

    test('padding is excluded from the mean, not averaged into it', () {
      final packed = LumaView.of(makeFrame(0)).mean();
      final padded = LumaView.of(makeFrame(pad)).mean();
      expect(padded, closeTo(packed, 1e-9));

      // What the old code did: walk the raw plane treating every 4th BYTE as a
      // sample, padding included. Pinned here so the regression is visible as
      // a number rather than an assertion about code that no longer exists.
      final raw = makeFrame(pad).planes.first.bytes;
      var sum = 0, n = 0;
      for (var i = 0; i < raw.length; i += 4) {
        sum += raw[i];
        n++;
      }
      final oldMean = sum / n;
      expect((packed - oldMean).abs(), greaterThan(15),
          reason: 'the padding must actually drag the mean, or this test is '
              'not exercising the bug. The drag scales with pad/width, so it '
              'is larger here than the ~6 luma measured at 720x480/768 — but '
              'that is enough to refuse a dim-but-usable frame as "Too dark".');
    });

    test('toPacked strips padding and matches the image', () {
      final packed = LumaView.of(makeFrame(pad)).toPacked();
      expect(packed.length, w * h);
      for (var j = 0; j < h; j += 7) {
        for (var i = 0; i < w; i += 5) {
          expect(packed[j * w + i], pixelAt(i, j));
        }
      }
    });

    test('BGRA reads the green channel, not every byte in turn', () {
      // iOS delivers one interleaved BGRA plane and no luma plane at all. The
      // old code read B, G, R and A bytes as if they were adjacent pixels.
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      const stride = w * 4 + 32; // BGRA rows get padded too
      final bytes = Uint8List(stride * h);
      for (var j = 0; j < h; j++) {
        for (var i = 0; i < w; i++) {
          final o = j * stride + i * 4;
          bytes[o] = 7; // B — deliberately not the luma
          bytes[o + 1] = pixelAt(i, j); // G — stands in for luma
          bytes[o + 2] = 250; // R
          bytes[o + 3] = 255; // A
        }
      }
      // ignore: deprecated_member_use
      final frame = CameraImage.fromPlatformData(<dynamic, dynamic>{
        'format': 1111970369, // kCVPixelFormatType_32BGRA
        'width': w,
        'height': h,
        'lensAperture': null,
        'sensorExposureTime': null,
        'sensorSensitivity': null,
        'planes': <dynamic>[plane(bytes, stride, w, h, bytesPerPixel: 4)],
      });

      final view = LumaView.of(frame);
      expect(view.pixelStride, 4);
      expect(view.channelOffset, 1);
      expect(view.at(0, 0), pixelAt(0, 0));
      expect(view.at(w - 1, h - 1), pixelAt(w - 1, h - 1));
      expect(view.mean(), closeTo(LumaView.of(makeFrame(0)).mean(), 1e-9));
    });
  });

  group('QualityGate is stride-independent', () {
    const gate = QualityGate();

    test('same image, padded or not, measures the same', () {
      final packed = gate.evaluate(makeFrame(0));
      final padded = gate.evaluate(makeFrame(pad));

      expect(padded.passed, packed.passed);
      expect(padded.issue, packed.issue);
      expect(padded.brightness, closeTo(packed.brightness, 1e-9));
      expect(padded.blowoutFraction, closeTo(packed.blowoutFraction, 1e-9));
      expect(padded.sharpness, closeTo(packed.sharpness, 1e-9));
      expect(padded.centerScore, closeTo(packed.centerScore, 1e-9));
    });

    test('this frame is one the gate should accept', () {
      // Guards the test above from passing vacuously: two frames that both
      // fail identically would satisfy it while proving nothing.
      final r = gate.evaluate(makeFrame(pad));
      expect(r.passed, isTrue, reason: 'rejected as ${r.issue}');
    });

    test('a buffer too small for its stated size passes through, not fails', () {
      // A malformed frame is a platform fault. Telling the student their palm
      // is wrong for it would be a lie they cannot act on.
      // ignore: deprecated_member_use
      final broken = CameraImage.fromPlatformData(<dynamic, dynamic>{
        'format': 35,
        'width': w,
        'height': h,
        'lensAperture': null,
        'sensorExposureTime': null,
        'sensorSensitivity': null,
        'planes': <dynamic>[plane(Uint8List(10), w, w, h)],
      });
      expect(LumaView.of(broken).isValid, isFalse);
      expect(gate.evaluate(broken).passed, isTrue);
    });
  });

  group('LivenessDetector is stride-independent', () {
    const live = LivenessDetector();

    test('texture and moire scores match across strides', () {
      final packed = live.evaluateTexture(makeFrame(0));
      final padded = live.evaluateTexture(makeFrame(pad));

      expect(padded.passed, packed.passed);
      expect(padded.issue, packed.issue);
      expect(padded.textureVariance, closeTo(packed.textureVariance, 1e-9));
      expect(padded.moireScore, closeTo(packed.moireScore, 1e-9));
    });

    test('a still frame reads as still, whatever the stride', () {
      // The motion check compares this frame against a snapshot of the last.
      // With the raw padded plane held as "previous", each pixel was compared
      // against one progressively further away — a shear read as movement.
      final prev = live.copyLuma(makeFrame(pad));
      expect(prev.length, w * h);

      final r = live.evaluateMotion(makeFrame(pad), prev);
      expect(r.issue, LivenessIssue.noMotion,
          reason: 'an identical frame pair has zero motion by construction');
      expect(r.motionScore, 0);
    });

    test('a packed snapshot and a padded one describe the same frame', () {
      expect(live.copyLuma(makeFrame(pad)), live.copyLuma(makeFrame(0)));
    });
  });
}
