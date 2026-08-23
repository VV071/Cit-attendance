import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:palmpay_enroll/services/wifi_scan_service.dart';
import 'package:palmpay_enroll/services/wire_codec.dart';

double _cosine(List<double> a, List<double> b) {
  var dot = 0.0, na = 0.0, nb = 0.0;
  for (var i = 0; i < a.length; i++) {
    dot += a[i] * b[i];
    na += a[i] * a[i];
    nb += b[i] * b[i];
  }
  return dot / (sqrt(na) * sqrt(nb));
}

void main() {
  group('WireCodec embedding int8 packing', () {
    test('round-trips a real-shaped 256-d unit vector above the 0.999 bar', () {
      final rnd = Random(7);
      final raw = List<double>.generate(256, (_) => rnd.nextDouble() * 2 - 1);
      final norm = sqrt(raw.fold(0.0, (s, v) => s + v * v));
      final vec = raw.map((v) => v / norm).toList();

      final packed = WireCodec.packEmbeddingInt8(vec);
      final back = WireCodec.unpackEmbeddingInt8(packed);

      expect(back.length, 256);
      expect(_cosine(vec, back), greaterThan(0.999));
    });

    test('packed size is 260 raw bytes regardless of vector content', () {
      final vec = List<double>.filled(256, 0.0)..[0] = 1.0;
      final packed = WireCodec.packEmbeddingInt8(vec);
      // base64 of 260 bytes is ceil(260/3)*4 = 348 chars (with padding).
      expect(packed.length, 348);
    });

    test('an all-zero vector round-trips to all zeros, not NaN', () {
      final vec = List<double>.filled(256, 0.0);
      final back = WireCodec.unpackEmbeddingInt8(WireCodec.packEmbeddingInt8(vec));
      expect(back.every((v) => v == 0.0), isTrue);
    });
  });

  group('WireCodec Wi-Fi scan packing', () {
    test('keeps only the strongest 8 APs, sorted by RSSI descending', () {
      final aps = List.generate(
        12,
        (i) => WifiAccessPointInfo(bssid: '00:00:00:00:00:${i.toRadixString(16).padLeft(2, '0')}', ssid: 'x', rssi: -90 + i),
      );
      final packed = WireCodec.packWifiScan(aps);
      final back = WireCodec.unpackWifiScan(packed);
      expect(back.length, 8);
      for (var i = 1; i < back.length; i++) {
        expect(back[i - 1].$2, greaterThanOrEqualTo(back[i].$2));
      }
    });

    test('BSSID and RSSI survive the round trip exactly', () {
      final aps = [
        const WifiAccessPointInfo(bssid: 'aa:bb:cc:dd:ee:ff', ssid: 'x', rssi: -47),
        const WifiAccessPointInfo(bssid: '11:22:33:44:55:66', ssid: 'y', rssi: -81),
      ];
      final back = WireCodec.unpackWifiScan(WireCodec.packWifiScan(aps));
      expect(back[0].$1, 'aa:bb:cc:dd:ee:ff');
      expect(back[0].$2, -47);
      expect(back[1].$1, '11:22:33:44:55:66');
      expect(back[1].$2, -81);
    });
  });

  test('newIdempotencyKey produces distinct v4 UUIDs', () {
    final a = WireCodec.newIdempotencyKey();
    final b = WireCodec.newIdempotencyKey();
    expect(a, isNot(equals(b)));
    expect(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')
        .hasMatch(a), isTrue);
  });
}
