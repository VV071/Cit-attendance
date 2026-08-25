import 'dart:typed_data';

import 'package:camera/camera.dart';

/// Read-only luminance access over a live [CameraImage] that honours the
/// plane's ROW STRIDE.
///
/// ── Why this exists ────────────────────────────────────────────────────────
///
/// A camera plane is not a packed `width * height` array. Android's
/// YUV_420_888 lets the HAL pad every row out to an aligned `rowStride`, and
/// many devices do: at ResolutionPreset.medium a 720-wide frame is commonly
/// delivered with a stride of 768. iOS BGRA is worse — plane 0 is four
/// INTERLEAVED channels, not luma at all.
///
/// [PalmPreprocessor] has always read the planes correctly (`sy * bytesPerRow
/// + sx`). [QualityGate] and [LivenessDetector] did not: both indexed the same
/// frame as `y * width + x`. On any padded device that shears the image by
/// (rowStride - width) pixels per row — after 15 rows of a 48-byte pad you are
/// reading a full row off — so the two halves of one pipeline were measuring
/// different pictures of the same frame.
///
/// MEASURED on a synthetic 720x480 frame at stride 768 — the exact geometry
/// ResolutionPreset.medium produces on a padding device — comparing the old
/// `y * width + x` against the correct indexing:
///
/// | measure     | old   | correct | gate threshold |
/// |-------------|-------|---------|----------------|
/// | brightness  | 94.15 | 100.35  | min 40         |
/// | sharpness   | 80.91 | 29.46   | min 8          |
/// | centerScore | 0.447 | 0.471   | min 0.25       |
///
/// **The sharpness row is the damaging one.** Vertically-adjacent samples were
/// being read 48 pixels apart horizontally, so the variance-of-Laplacian focus
/// measure was reading the SHEAR rather than the image — 2.7x inflated. That
/// does not reject good frames; it does something quieter and worse. It
/// defeats the blur gate entirely: on a padding device `minSharpness` was
/// unreachable from below, so out-of-focus frames were accepted, embedded, and
/// averaged into the template. A student whose enrolment ran on such a device
/// has a template built partly from blurred crops — and a template like that
/// mis-scores every honest scan afterwards, which is what "I can't mark
/// attendance with the hand I recorded" describes from the far side.
///
/// The brightness and centre errors are smaller (~6% and ~5%) and only bite
/// near the threshold — a genuinely dim frame at true luma 42 reported as 39
/// and was refused as "Too dark" with nothing the student could do about it.
///
/// None of it is visible on an unpadded device, where `rowStride == width` and
/// the two index expressions coincide exactly. That is why it survived: the
/// same build is flawless on one phone and unreliable on another, and every
/// existing test built frames with `bytesPerRow == width`.
///
/// One caveat worth knowing: correcting the indexing also moves the LIVENESS
/// texture and moire readings on padding devices, because those were measuring
/// the shear too. They now measure the image. The thresholds they are compared
/// against were only ever meaningful for the unpadded case, so this brings
/// padding devices into line rather than away from it — but if
/// `liveness_texture:screenDetected` starts showing up in
/// [CaptureController.gateStats], that threshold is the thing to re-check.
///
/// Every read goes through [at], so there is one place left that can get the
/// arithmetic wrong.
class LumaView {
  /// The raw plane bytes, exactly as the platform delivered them.
  final Uint8List bytes;

  /// Dimensions of the IMAGE — not of the buffer, which is usually wider.
  final int width;
  final int height;

  /// Bytes per row of the buffer. `>= width * pixelStride`; the excess is
  /// padding and must never be read as image data.
  final int rowStride;

  /// Bytes between horizontally adjacent samples. 1 for a YUV luma plane,
  /// 4 for interleaved BGRA.
  final int pixelStride;

  /// Byte offset of the channel being read within each pixel. 0 for luma;
  /// 1 (green) for BGRA — see [LumaView.of].
  final int channelOffset;

  const LumaView({
    required this.bytes,
    required this.width,
    required this.height,
    required this.rowStride,
    required this.pixelStride,
    this.channelOffset = 0,
  });

  /// Wrap the luminance of [frame].
  ///
  /// YUV420 / NV21: plane 0 IS luma. BGRA8888 (iOS): there is no luma plane,
  /// so the GREEN channel stands in for it — green carries roughly 70% of
  /// perceptual luminance and needs no per-pixel arithmetic. That was always
  /// the stated intent ("we approximate with the green channel"); the old code
  /// simply never did it, and read B, G, R and A bytes indiscriminately as if
  /// they were adjacent pixels.
  factory LumaView.of(CameraImage frame) {
    final plane = frame.planes.first;
    final isBgra = frame.format.group == ImageFormatGroup.bgra8888;
    return LumaView(
      bytes: plane.bytes,
      width: frame.width,
      height: frame.height,
      rowStride: plane.bytesPerRow,
      pixelStride:
          isBgra ? (plane.bytesPerPixel ?? 4) : (plane.bytesPerPixel ?? 1),
      channelOffset: isBgra ? 1 : 0,
    );
  }

  /// True when the buffer is actually big enough to hold the image it claims
  /// to be. Callers treat a false here as "cannot evaluate" and pass the frame
  /// through rather than failing it — a malformed frame is not the student's
  /// fault and must not be reported to them as a bad palm.
  bool get isValid =>
      width > 0 &&
      height > 0 &&
      rowStride >= width * pixelStride &&
      bytes.length >= (height - 1) * rowStride + width * pixelStride;

  /// Luminance at image coordinate ([x], [y]). No bounds check — callers stay
  /// inside `0 <= x < width`, `0 <= y < height`.
  int at(int x, int y) =>
      bytes[y * rowStride + x * pixelStride + channelOffset];

  /// Mean luminance over the image, sampling every [step]th pixel on both
  /// axes.
  ///
  /// Padding is excluded by construction: the loop is bounded by [width], not
  /// by `bytes.length`.
  double mean({int step = 4}) {
    var sum = 0;
    var count = 0;
    for (var y = 0; y < height; y += step) {
      final row = y * rowStride;
      for (var x = 0; x < width; x += step) {
        sum += bytes[row + x * pixelStride + channelOffset];
        count++;
      }
    }
    return count == 0 ? 0 : sum / count;
  }

  /// Fraction of sampled pixels at or above [level] — localized blowout
  /// (specular glare), which is what actually degrades the model.
  double blowoutFraction(double level, {int step = 4}) {
    var saturated = 0;
    var count = 0;
    for (var y = 0; y < height; y += step) {
      final row = y * rowStride;
      for (var x = 0; x < width; x += step) {
        if (bytes[row + x * pixelStride + channelOffset] >= level) saturated++;
        count++;
      }
    }
    return count == 0 ? 0 : saturated / count;
  }

  /// A PACKED `width * height` copy, with the padding removed.
  ///
  /// For the frame-to-frame motion check, which holds the previous frame's
  /// luma across calls. Packed rather than raw so the two frames are indexed
  /// identically even if the platform hands back a different stride.
  Uint8List toPacked() {
    final out = Uint8List(width * height);
    for (var y = 0; y < height; y++) {
      final src = y * rowStride;
      final dst = y * width;
      for (var x = 0; x < width; x++) {
        out[dst + x] = bytes[src + x * pixelStride + channelOffset];
      }
    }
    return out;
  }
}
