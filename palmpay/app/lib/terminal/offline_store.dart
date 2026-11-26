import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'offline_engine.dart';
import 'terminal_signer.dart';

class QueuedRecord {
  final String txnId, payload, signature, uid;
  final int amountPaise, createdAt, counter;
  QueuedRecord(this.txnId, this.payload, this.signature, this.uid, this.amountPaise, this.createdAt, this.counter);

  factory QueuedRecord.fromJson(Map j) => QueuedRecord(j['txn_id'], j['payload'], j['signature'], j['uid'], j['amount_paise'], j['created_at'], j['counter']);
  Map<String, dynamic> toJson() => {
        'txn_id': txnId, 'payload': payload, 'signature': signature, 'uid': uid,
        'amount_paise': amountPaise, 'created_at': createdAt, 'counter': counter,
      };
  Map<String, String> toWire() => {'payload': payload, 'signature': signature};
}

/// Terminal-local offline state (slices with palm templates, the signed queue,
/// the monotonic counter), AES-256-GCM encrypted at rest. The key lives in
/// Keystore/Keychain; the ciphertext in SharedPreferences. Tampering fails the
/// GCM tag and the store refuses to load.
class OfflineStore {
  static const _prefsKey = 'palmpay.offline.v1';
  static const _keyKey = 'palmpay.offline.aes';
  final SharedPreferences _prefs;
  final SecretKey _key;
  final _aes = AesGcm.with256bits();

  int counter = 0;
  double threshold = 0.5508;
  int lastSyncAt = 0;
  List<Slice> slices = [];
  List<QueuedRecord> queue = [];

  OfflineStore._(this._prefs, this._key);

  static Future<OfflineStore> open(SharedPreferences prefs, SecretStore secrets) async {
    var k = await secrets.read(_keyKey);
    if (k == null) {
      final r = Random.secure();
      k = base64Encode(List<int>.generate(32, (_) => r.nextInt(256)));
      await secrets.write(_keyKey, k);
    }
    final s = OfflineStore._(prefs, SecretKey(base64Decode(k)));
    await s._load();
    return s;
  }

  Future<void> _load() async {
    final blob = _prefs.getString(_prefsKey);
    if (blob == null) return;
    final box = SecretBox.fromConcatenation(base64Decode(blob), nonceLength: 12, macLength: 16);
    final j = jsonDecode(utf8.decode(await _aes.decrypt(box, secretKey: _key))) as Map;
    counter = j['counter'] as int;
    threshold = (j['threshold'] as num).toDouble();
    lastSyncAt = j['last_sync_at'] as int;
    slices = [for (final s in j['slices'] as List) Slice.fromJson(s as Map)];
    queue = [for (final q in j['queue'] as List) QueuedRecord.fromJson(q as Map)];
  }

  Future<void> _save() async {
    final plain = utf8.encode(jsonEncode({
      'counter': counter,
      'threshold': threshold,
      'last_sync_at': lastSyncAt,
      'slices': [for (final s in slices) s.toJson()],
      'queue': [for (final q in queue) q.toJson()],
    }));
    final box = await _aes.encrypt(plain, secretKey: _key);
    await _prefs.setString(_prefsKey, base64Encode(box.concatenation()));
  }

  /// Drop templates past their retention date (DPDP minimisation).
  Future<void> purge(int now) async {
    final before = slices.length;
    slices.removeWhere((s) => s.purgeAt <= now);
    if (slices.length != before) await _save();
  }

  int get queuedPaise => queue.fold(0, (s, q) => s + q.amountPaise);

  /// Signs and queues an approved offline payment. Counter, queue and slice
  /// spend are persisted in ONE write so a crash cannot reuse a counter.
  Future<QueuedRecord> recordPayment({
    required String terminalId,
    required Slice slice,
    required int amountPaise,
    required String probeB64,
    required String handSide,
    required String txnId,
    required int now,
    required TerminalSigner signer,
    String? onlineKey,
  }) async {
    final c = counter + 1;
    final payload = jsonEncode({
      'v': 1,
      'terminal_id': terminalId,
      'counter': c,
      'txn_id': txnId,
      'created_at': now,
      'slice_id': slice.sliceId,
      'uid': slice.uid,
      'amount_paise': amountPaise,
      'hand_side': handSide,
      'probe': probeB64,
      if (onlineKey != null) 'online_key': onlineKey,
    });
    final rec = QueuedRecord(txnId, payload, await signer.sign(payload), slice.uid, amountPaise, now, c);
    counter = c;
    slice.spentPaise += amountPaise;
    queue.add(rec);
    await _save();
    return rec;
  }

  /// After a successful sync call: every record we sent was processed by the
  /// server (settled, duplicate, quarantined or rejected), so drop them; the
  /// server's slice set REPLACES ours (anything missing must be purged).
  Future<void> applySync(List<QueuedRecord> sent, Map response, int now) async {
    final ids = sent.map((r) => r.txnId).toSet();
    queue.removeWhere((q) => ids.contains(q.txnId));
    // null = server kept our slices because more records are still queued.
    if (response['slices'] != null) {
      slices = [for (final s in response['slices'] as List) Slice.fromJson(s as Map)];
    }
    final model = response['model'] as Map?;
    if (model?['threshold'] is num) threshold = (model!['threshold'] as num).toDouble();
    lastSyncAt = now;
    await _save();
  }

  /// Only for unregistering the device (a new terminal id starts at counter 0
  /// server-side). Refuses while signed payments are still unsynced.
  Future<void> wipe() async {
    if (queue.isNotEmpty) throw StateError('sync the ${queue.length} queued offline payments first');
    slices = [];
    queue = [];
    counter = 0;
    await _prefs.remove(_prefsKey);
  }
}
