import 'dart:convert';
import 'dart:math';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:palmpay/palm/embedding.dart';
import 'package:palmpay/shared/api.dart';
import 'package:palmpay/shared/app_theme.dart';
import 'package:palmpay/shared/widgets.dart';
import 'package:palmpay/terminal/offline_engine.dart';
import 'package:palmpay/terminal/offline_store.dart';
import 'package:palmpay/terminal/terminal_controller.dart';
import 'package:palmpay/terminal/terminal_home.dart';
import 'package:palmpay/terminal/terminal_signer.dart';
import 'package:shared_preferences/shared_preferences.dart';

class MemSecrets implements SecretStore {
  final m = <String, String>{};
  @override
  Future<String?> read(String key) async => m[key];
  @override
  Future<void> write(String key, String value) async => m[key] = value;
  @override
  Future<void> delete(String key) async => m.remove(key);
}

class FakeApi implements Api {
  final calls = <(String, Map<String, dynamic>?)>[];
  Object? throwOnCharge;
  Map<String, dynamic> chargeResult = {'status': 'approved', 'factor': 'palm'};
  Map<String, dynamic> syncResult = {'results': [], 'slices': [], 'model': {'threshold': 0.5508}};
  @override
  Future<Map<String, dynamic>> call(String name, [Map<String, dynamic>? data]) async {
    calls.add((name, data));
    if (name == 'chargeOnlineFn') {
      if (throwOnCharge != null) throw throwOnCharge!;
      return chargeResult;
    }
    if (name == 'syncOfflineFn') return syncResult;
    return {};
  }
}

List<double> palmVec(int seed, [List<double>? around]) {
  final r = Random(seed);
  return EmbeddingMath.l2Normalize([
    for (var i = 0; i < 256; i++) (around?[i] ?? 0) + (r.nextDouble() * 2 - 1) * (around == null ? 1 : 0.05),
  ]).toList();
}

void main() {
  final palm = palmVec(1);
  const now = 1000000;
  late FakeApi api;
  late TerminalController c;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final secrets = MemSecrets();
    api = FakeApi();
    final store = await OfflineStore.open(await SharedPreferences.getInstance(), secrets);
    store.slices = [
      Slice(
        sliceId: 's1', uid: 'u1', shortId4: '3210', shortId6: '543210', handSide: 'right', templates: [palm],
        amountPaise: 100000, perTxnMaxPaise: 50000, issuedAt: now, expiresAt: now + 86400000, purgeAt: now + 604800000,
      ),
    ];
    c = TerminalController(api: api, store: store, signer: TerminalSigner(secrets), terminalId: 'T1', clock: () => now + 1);
  });

  group('TerminalController', () {
    test('online approval queues nothing', () async {
      final out = await c.charge(amountPaise: 10000, shortId: '3210', probe: palmVec(2, palm));
      expect(out.approved, isTrue);
      expect(out.offline, isFalse);
      expect(c.store.queue, isEmpty);
      final sent = api.calls.single.$2!;
      expect(sent['probe'], isA<String>(), reason: 'probe goes over the wire int8-packed');
      expect(sent.containsKey('pin'), isFalse);
    });

    test('network failure falls back to a signed offline record linked to the online attempt', () async {
      api.throwOnCharge = FirebaseFunctionsException(code: 'unavailable', message: 'offline');
      final out = await c.charge(amountPaise: 20000, shortId: '3210', probe: palmVec(3, palm));
      expect(out.approved, isTrue);
      expect(out.offline, isTrue);
      final rec = c.store.queue.single;
      final p = jsonDecode(rec.payload) as Map;
      expect(p['amount_paise'], 20000);
      expect(p['terminal_id'], 'T1');
      expect(p['online_key'], api.calls.single.$2!['idempotency_key']);
      expect(c.store.slices.single.spentPaise, 20000);
    });

    test('offline fallback still enforces ₹500 cap and the palm match', () async {
      api.throwOnCharge = FirebaseFunctionsException(code: 'deadline-exceeded', message: 'slow');
      expect((await c.charge(amountPaise: 60000, shortId: '3210', probe: palmVec(4, palm))).reason, 'over-offline-limit');
      expect((await c.charge(amountPaise: 1000, shortId: '3210', probe: palmVec(99))).reason, 'palm-not-matched');
      expect(c.store.queue, isEmpty);
    });

    test('a server-side error never triggers the offline path', () async {
      api.throwOnCharge = FirebaseFunctionsException(code: 'permission-denied', message: 'no');
      await expectLater(c.charge(amountPaise: 1000, shortId: '3210', probe: palmVec(5, palm)), throwsA(isA<FirebaseFunctionsException>()));
      expect(c.store.queue, isEmpty);
    });

    test('sync uploads the queue and clears it', () async {
      api.throwOnCharge = FirebaseFunctionsException(code: 'unavailable', message: 'offline');
      await c.charge(amountPaise: 1000, shortId: '3210', probe: palmVec(6, palm));
      await c.sync();
      final syncCall = api.calls.lastWhere((x) => x.$1 == 'syncOfflineFn').$2!;
      expect((syncCall['records'] as List).length, 1);
      expect(c.store.queue, isEmpty);
      expect(c.store.slices, isEmpty, reason: 'server slice set replaces the local one');
      expect(c.lastSyncError, isNull);
    });
  });

  group('keypad', () {
    test('applyKey handles decimals, length and backspace', () {
      expect(applyKey('', '0'), '0');
      expect(applyKey('0', '5'), '5');
      expect(applyKey('12', '.', decimal: true), '12.');
      expect(applyKey('12.', '.', decimal: true), '12.');
      expect(applyKey('12.50', '1', decimal: true), '12.50');
      expect(applyKey('12', '.'), '12');
      expect(applyKey('1234', '5', maxLength: 4), '1234');
      expect(applyKey('12', '⌫'), '1');
    });
  });

  group('widgets', () {
    Widget wrap(Widget w) => MaterialApp(theme: AppTheme.darkTheme, home: w);

    testWidgets('charge flow: scan button only enables after 4 ID digits', (t) async {
      t.view.physicalSize = const Size(1080, 2340); // portrait phone, like a real terminal
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(wrap(ChargeFlow(controller: c, amountPaise: 10000, pinAbovePaise: 50000)));
      Finder scan() => find.widgetWithText(ElevatedButton, 'Scan palm');
      expect(t.widget<ElevatedButton>(scan()).onPressed, isNull);
      for (final k in ['3', '2', '1', '0']) {
        await t.tap(find.byKey(ValueKey('key_$k')));
        await t.pump();
      }
      expect(find.text('3210'), findsOneWidget);
      expect(t.widget<ElevatedButton>(scan()).onPressed, isNotNull);
    });

    testWidgets('result screen explains offline settlement and decline reasons', (t) async {
      await t.pumpWidget(wrap(const ResultScreen(outcome: ChargeOutcome(approved: true, offline: true), amountPaise: 25000)));
      expect(find.textContaining('settles when this terminal syncs'), findsOneWidget);
      await t.pumpWidget(wrap(const ResultScreen(outcome: ChargeOutcome(approved: false, reason: 'pin-locked'), amountPaise: 25000)));
      expect(find.textContaining('locked for 30 minutes'), findsOneWidget);
    });
  });
}
