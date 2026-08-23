import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'wifi_scan_service.dart';

/// Packed transport encoding for the attendance submit payload (BUILD BRIEF —
/// Minimal-Network Verification, §1.2/§1.3). The server decodes these back to
/// plain floats/BSSID+RSSI before touching any scoring or matching code —
/// this file only changes how many bytes go over the wire, never what gets
/// compared or against what threshold.
///
/// int8-per-vector-scale was measured (not assumed) against every real
/// embedding stored in the project: min round-trip cosine 0.999961, against
/// an adoption bar of > 0.999. See scratchpad/advtest/drift.mjs.
class WireCodec {
  static const _embeddingDim = 256;

  /// [4 bytes float32 LE scale][256 bytes int8] -> base64. ~260 bytes raw,
  /// ~348 chars base64 — versus ~2048 bytes for the plain JSON float array.
  static String packEmbeddingInt8(List<double> vec) {
    assert(vec.length == _embeddingDim, 'expected a 256-d embedding');
    var maxAbs = 1e-9;
    for (final v in vec) {
      final a = v.abs();
      if (a > maxAbs) maxAbs = a;
    }
    final scale = maxAbs / 127.0;
    final bytes = ByteData(4 + _embeddingDim);
    bytes.setFloat32(0, scale, Endian.little);
    for (var i = 0; i < _embeddingDim; i++) {
      final q = (vec[i] / scale).round().clamp(-127, 127);
      bytes.setInt8(4 + i, q);
    }
    return base64Encode(bytes.buffer.asUint8List());
  }

  /// The strongest 8 APs only, BSSID as 6 raw bytes (no colons, no SSID) +
  /// 1 signed RSSI byte each -> base64. 7 bytes/AP versus ~40 bytes/AP JSON.
  static String packWifiScan(List<WifiAccessPointInfo> aps) {
    final top = [...aps]..sort((a, b) => b.rssi.compareTo(a.rssi));
    final top8 = top.take(8).toList();
    final bytes = Uint8List(top8.length * 7);
    for (var i = 0; i < top8.length; i++) {
      final hex = top8[i].bssid.replaceAll(':', '').replaceAll('-', '');
      for (var j = 0; j < 6; j++) {
        bytes[i * 7 + j] = int.parse(hex.substring(j * 2, j * 2 + 2), radix: 16);
      }
      final rssi = top8[i].rssi.clamp(-128, 127);
      bytes[i * 7 + 6] = rssi < 0 ? 256 + rssi : rssi; // signed -> unsigned byte
    }
    return base64Encode(bytes);
  }

  /// UUIDv4, generated locally — this IS the request's idempotency key, no
  /// server round trip needed to obtain one (that round trip is the thing
  /// being removed; see BUILD BRIEF §1.4).
  static String newIdempotencyKey() {
    final rnd = Random.secure();
    final bytes = List<int>.generate(16, (_) => rnd.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40; // version 4
    bytes[8] = (bytes[8] & 0x3f) | 0x80; // variant 10
    String hex(int start, int len) =>
        bytes.sublist(start, start + len).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex(0, 4)}-${hex(4, 2)}-${hex(6, 2)}-${hex(8, 2)}-${hex(10, 6)}';
  }

  // ---- round-trip decode, for tests only (the server is the real decoder) ----

  static List<double> unpackEmbeddingInt8(String b64) {
    final bytes = ByteData.sublistView(base64Decode(b64));
    final scale = bytes.getFloat32(0, Endian.little);
    return List<double>.generate(_embeddingDim, (i) => bytes.getInt8(4 + i) * scale);
  }

  static List<(String bssid, int rssi)> unpackWifiScan(String b64) {
    final bytes = base64Decode(b64);
    final out = <(String, int)>[];
    for (var i = 0; i < bytes.length; i += 7) {
      final hex = bytes
          .sublist(i, i + 6)
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join(':');
      var rssi = bytes[i + 6];
      if (rssi > 127) rssi -= 256; // unsigned byte -> signed
      out.add((hex, rssi));
    }
    return out;
  }
}
