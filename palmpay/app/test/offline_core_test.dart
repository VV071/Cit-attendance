import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:palmpay/palm/embedding.dart';
import 'package:palmpay/shared/money.dart';
import 'package:palmpay/terminal/offline_engine.dart';
import 'package:palmpay/terminal/offline_store.dart';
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

List<double> vec(int seed, {List<double>? around, double noise = 0.05}) {
  final r = Random(seed);
  final v = List<double>.generate(256, (i) => (around?[i] ?? 0) + (around == null ? r.nextDouble() * 2 - 1 : (r.nextDouble() * 2 - 1) * noise));
  return EmbeddingMath.l2Normalize(v).toList();
}

Slice slice({String id = 's1', String four = '3210', String six = '543210', List<double>? palm, int amount = 100000, int now = 1000}) => Slice(
      sliceId: id, uid: 'u_$id', shortId4: four, shortId6: six, handSide: 'right',
      templates: [palm ?? vec(1)], amountPaise: amount, perTxnMaxPaise: 50000,
      issuedAt: now, expiresAt: now + 86400000, purgeAt: now + 7 * 86400000,
    );

void main() {
  const now = 5000;
  final palm = vec(1);

  group('money', () {
    test('parse and format paise without floating point drift', () {
      expect(parseRupees('12'), 1200);
      expect(parseRupees('12.5'), 1250);
      expect(parseRupees('0.10'), 10);
      expect(parseRupees('12.345'), isNull);
      expect(parseRupees('-5'), isNull);
      expect(parseRupees('0'), isNull);
      expect(parseRupees('abc'), isNull);
      expect(rupees(123456), '₹1,234.56');
    });
  });

  group('OfflineEngine', () {
    OfflineDecision auth(List<Slice> s, {String id = '3210', List<double>? probe, int amount = 10000, String hand = 'right'}) =>
        OfflineEngine.authorize(slices: s, shortId: id, probe: probe ?? vec(9, around: palm), handSide: hand, amountPaise: amount, threshold: 0.5508, now: now);

    test('genuine palm within limits is approved 1:1', () {
      final d = auth([slice(palm: palm)]);
      expect(d.approved, isTrue);
      expect(d.score, greaterThan(0.8));
    });
    test('impostor palm and wrong hand are declined', () {
      expect(auth([slice(palm: palm)], probe: vec(77)).reason, 'palm-not-matched');
      expect(auth([slice(palm: palm)], hand: 'left').reason, 'palm-not-matched');
    });
    test('shared last-4 asks for 6 digits; 6 digits resolves', () {
      final s = [slice(id: 'a', six: '111111', palm: palm), slice(id: 'b', six: '222222')];
      expect(auth(s).reason, 'need-more-digits');
      expect(auth(s, id: '111111').approved, isTrue);
    });
    test('₹500 per-transaction cap and remaining slice balance', () {
      expect(auth([slice(palm: palm)], amount: 50001).reason, 'over-offline-limit');
      final s = slice(palm: palm, amount: 20000)..spentPaise = 15000;
      expect(auth([s], amount: 6000).reason, 'offline-balance-low');
      expect(auth([s], amount: 5000).approved, isTrue);
    });
    test('expired slices and unknown ids are not available offline', () {
      expect(auth([slice(palm: palm, now: now - 90000000)]).reason, 'not-available-offline');
      expect(auth([slice(palm: palm)], id: '9999').reason, 'not-available-offline');
      expect(auth([slice(palm: palm)], id: '12a4').reason, 'bad-short-id');
    });
  });

  group('TerminalSigner', () {
    test('RFC 8032 test vector 1 (empty message)', () async {
      final seed = List<int>.generate(32, (i) => int.parse('9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60'.substring(i * 2, i * 2 + 2), radix: 16));
      final store = MemSecrets()..m['palmpay.terminal.ed25519.seed'] = base64Encode(seed);
      final s = TerminalSigner(store);
      String hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
      expect(hex(base64Decode(await s.publicKeyB64())), 'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a');
      expect(hex(base64Decode(await s.sign(''))),
          'e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b');
    });
    test('key persists across instances and signatures verify', () async {
      final store = MemSecrets();
      final a = TerminalSigner(store), b = TerminalSigner(store);
      expect(await a.publicKeyB64(), await b.publicKeyB64());
      final sig = await a.sign('hello');
      final ok = await Ed25519().verify(utf8.encode('hello'),
          signature: Signature(base64Decode(sig), publicKey: SimplePublicKey(base64Decode(await b.publicKeyB64()), type: KeyPairType.ed25519)));
      expect(ok, isTrue);
    });
  });

  group('OfflineStore', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('records are signed, counters strictly increase, state survives reopen encrypted', () async {
      final prefs = await SharedPreferences.getInstance();
      final secrets = MemSecrets();
      final signer = TerminalSigner(secrets);
      final store = await OfflineStore.open(prefs, secrets);
      store.slices = [slice(palm: palm)];
      final r1 = await store.recordPayment(terminalId: 'T', slice: store.slices.first, amountPaise: 1000, probeB64: 'p', handSide: 'right', txnId: 'a', now: now, signer: signer);
      final r2 = await store.recordPayment(terminalId: 'T', slice: store.slices.first, amountPaise: 2000, probeB64: 'q', handSide: 'right', txnId: 'b', now: now, signer: signer);
      expect([r1.counter, r2.counter], [1, 2]);
      expect(jsonDecode(r2.payload)['counter'], 2);

      final raw = prefs.getString('palmpay.offline.v1')!;
      expect(raw.contains('3210'), isFalse, reason: 'short ids and templates are not stored in plaintext');

      final again = await OfflineStore.open(prefs, secrets);
      expect(again.queue.length, 2);
      expect(again.counter, 2);
      expect(again.slices.single.spentPaise, 3000);
      expect(again.queuedPaise, 3000);
    });

    test('tampered ciphertext is refused', () async {
      final prefs = await SharedPreferences.getInstance();
      final secrets = MemSecrets();
      final store = await OfflineStore.open(prefs, secrets);
      store.slices = [slice()];
      await store.purge(0); // no-op
      await store.recordPayment(terminalId: 'T', slice: store.slices.first, amountPaise: 1, probeB64: 'p', handSide: 'right', txnId: 'a', now: now, signer: TerminalSigner(secrets));
      final bytes = base64Decode(prefs.getString('palmpay.offline.v1')!);
      bytes[20] ^= 0xff;
      await prefs.setString('palmpay.offline.v1', base64Encode(bytes));
      expect(() => OfflineStore.open(prefs, secrets), throwsA(anything));
    });

    test('sync drops sent records, replaces slices, takes server threshold; purge removes stale templates', () async {
      final prefs = await SharedPreferences.getInstance();
      final secrets = MemSecrets();
      final store = await OfflineStore.open(prefs, secrets);
      store.slices = [slice()];
      final r = await store.recordPayment(terminalId: 'T', slice: store.slices.first, amountPaise: 1, probeB64: 'p', handSide: 'right', txnId: 'a', now: now, signer: TerminalSigner(secrets));
      await expectLater(store.wipe(), throwsStateError);
      await store.applySync([r], {
        'slices': [slice(id: 'fresh').toJson()],
        'model': {'threshold': 0.6},
      }, now);
      expect(store.queue, isEmpty);
      expect(store.slices.single.sliceId, 'fresh');
      expect(store.threshold, 0.6);
      await store.purge(store.slices.single.purgeAt);
      expect(store.slices, isEmpty);
    });
  });
}
