import 'dart:async';

import 'package:flutter/foundation.dart';

import '../palm/wire_codec.dart';
import '../shared/api.dart';
import 'offline_engine.dart';
import 'offline_store.dart';
import 'terminal_signer.dart';

class ChargeOutcome {
  final bool approved, offline;
  final String? reason, factor;
  const ChargeOutcome({required this.approved, this.offline = false, this.reason, this.factor});
}

/// Everything a shop terminal does: online charge, offline fallback with a
/// signed record, and sync (upload queue, receive fresh slices).
class TerminalController extends ChangeNotifier {
  final Api api;
  final OfflineStore store;
  final TerminalSigner signer;
  final String terminalId;
  final int Function() clock;
  bool syncing = false;
  String? lastSyncError;
  Timer? _timer;

  TerminalController({required this.api, required this.store, required this.signer, required this.terminalId, int Function()? clock})
      : clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  void startAutoSync() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(minutes: 2), (_) => sync());
    sync();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  /// Online first. If the server cannot be reached and the amount is within the
  /// offline limit, authorise locally against the customer's slice and queue a
  /// signed record that carries the same idempotency key (so a lost-response
  /// online success is never charged twice at settlement).
  Future<ChargeOutcome> charge({
    required int amountPaise,
    required String shortId,
    required List<double> probe,
    String? pin,
  }) async {
    final packed = WireCodec.packEmbeddingInt8(probe);
    final key = WireCodec.newIdempotencyKey();
    try {
      final r = await api.call('chargeOnlineFn', {
        'terminal_id': terminalId,
        'amount_paise': amountPaise,
        'short_id': shortId,
        'probe': packed,
        'idempotency_key': key,
        if (pin != null) 'pin': pin,
      });
      return ChargeOutcome(approved: r['status'] == 'approved', reason: r['reason'] as String?, factor: r['factor'] as String?);
    } catch (e) {
      if (!isNetworkFailure(e)) rethrow;
      return _chargeOffline(amountPaise: amountPaise, shortId: shortId, probe: probe, packed: packed, onlineKey: key);
    }
  }

  Future<ChargeOutcome> _chargeOffline({
    required int amountPaise,
    required String shortId,
    required List<double> probe,
    required String packed,
    required String onlineKey,
  }) async {
    final now = clock();
    await store.purge(now);
    final d = OfflineEngine.authorize(
      slices: store.slices,
      shortId: shortId,
      probe: probe,
      amountPaise: amountPaise,
      threshold: store.threshold,
      now: now,
    );
    if (!d.approved) return ChargeOutcome(approved: false, offline: true, reason: d.reason);
    await store.recordPayment(
      terminalId: terminalId,
      slice: d.slice!,
      amountPaise: amountPaise,
      probeB64: packed,
      handSide: d.slice!.handSide,
      txnId: WireCodec.newIdempotencyKey(),
      now: now,
      signer: signer,
      onlineKey: onlineKey,
    );
    notifyListeners();
    return const ChargeOutcome(approved: true, offline: true, factor: 'palm (offline)');
  }

  Future<List<Map>> sync() async {
    if (syncing) return const [];
    syncing = true;
    notifyListeners();
    try {
      final results = <Map>[];
      // Drain in batches of 500; the final call (has_more=false) gets fresh slices.
      for (var round = 0; round < 50; round++) {
        final batch = List<QueuedRecord>.of(store.queue.take(500));
        final hasMore = store.queue.length > batch.length;
        final r = await api.call('syncOfflineFn', {
          'terminal_id': terminalId,
          'records': [for (final q in batch) q.toWire()],
          'has_more': hasMore,
        });
        await store.applySync(batch, r, clock());
        results.addAll([for (final x in (r['results'] as List? ?? const [])) x as Map]);
        if (!hasMore) break;
      }
      lastSyncError = null;
      return results;
    } catch (e) {
      lastSyncError = errorText(e);
      return const [];
    } finally {
      syncing = false;
      notifyListeners();
    }
  }
}
