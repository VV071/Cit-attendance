import '../palm/embedding.dart';

/// One customer's offline allowance on THIS terminal, as issued by the server
/// at the last sync. The server caps Σ(slices) ≤ escrow, so a customer can never
/// spend more offline across all terminals than the money held for them.
class Slice {
  final String sliceId, uid, shortId4, shortId6, handSide;
  final List<List<double>> templates;
  final int amountPaise, perTxnMaxPaise, issuedAt, expiresAt, purgeAt;
  int spentPaise;

  Slice({
    required this.sliceId,
    required this.uid,
    required this.shortId4,
    required this.shortId6,
    required this.handSide,
    required this.templates,
    required this.amountPaise,
    required this.perTxnMaxPaise,
    required this.issuedAt,
    required this.expiresAt,
    required this.purgeAt,
    this.spentPaise = 0,
  });

  int get remainingPaise => amountPaise - spentPaise;

  factory Slice.fromJson(Map j) => Slice(
        sliceId: j['slice_id'] as String,
        uid: j['uid'] as String,
        shortId4: j['short_id4'] as String,
        shortId6: j['short_id6'] as String,
        handSide: j['hand_side'] as String,
        templates: [
          for (final t in j['templates'] as List)
            [for (final v in (t is Map ? t['vec'] : t) as List) (v as num).toDouble()]
        ],
        amountPaise: j['amount_paise'] as int,
        perTxnMaxPaise: j['per_txn_max_paise'] as int,
        issuedAt: j['issued_at'] as int,
        expiresAt: j['expires_at'] as int,
        purgeAt: j['purge_at'] as int,
        spentPaise: (j['spent_paise'] as int?) ?? 0,
      );

  Map<String, dynamic> toJson() => {
        'slice_id': sliceId,
        'uid': uid,
        'short_id4': shortId4,
        'short_id6': shortId6,
        'hand_side': handSide,
        'templates': templates,
        'amount_paise': amountPaise,
        'per_txn_max_paise': perTxnMaxPaise,
        'issued_at': issuedAt,
        'expires_at': expiresAt,
        'purge_at': purgeAt,
        'spent_paise': spentPaise,
      };
}

class OfflineDecision {
  final bool approved;
  final String reason;
  final Slice? slice;
  final double? score;
  const OfflineDecision(this.approved, this.reason, {this.slice, this.score});
}

/// Offline authorisation on the terminal: short ID -> exactly one slice ->
/// 1:1 palm match. Never searches every stored palm (1:N).
class OfflineEngine {
  static OfflineDecision authorize({
    required List<Slice> slices,
    required String shortId,
    required List<double> probe,
    String? handSide,
    required int amountPaise,
    required double threshold,
    required int now,
  }) {
    final field = RegExp(r'^\d{4}$').hasMatch(shortId)
        ? 4
        : RegExp(r'^\d{6}$').hasMatch(shortId)
            ? 6
            : 0;
    if (field == 0) return const OfflineDecision(false, 'bad-short-id');
    final live = slices.where((s) => s.expiresAt > now && s.purgeAt > now);
    final hits = live.where((s) => (field == 4 ? s.shortId4 : s.shortId6) == shortId).toList();
    if (hits.isEmpty) return const OfflineDecision(false, 'not-available-offline');
    if (hits.length > 1) return OfflineDecision(false, field == 4 ? 'need-more-digits' : 'ambiguous-id');
    final s = hits.single;
    if (amountPaise <= 0 || amountPaise > s.perTxnMaxPaise) return OfflineDecision(false, 'over-offline-limit', slice: s);
    if (amountPaise > s.remainingPaise) return OfflineDecision(false, 'offline-balance-low', slice: s);
    if (handSide != null && s.handSide != handSide) return OfflineDecision(false, 'palm-not-matched', slice: s);
    double? best;
    for (final t in s.templates) {
      if (t.length != probe.length) continue;
      final c = EmbeddingMath.cosine(probe, t);
      if (best == null || c > best) best = c;
    }
    if (best == null || best < threshold) return OfflineDecision(false, 'palm-not-matched', slice: s, score: best);
    return OfflineDecision(true, 'ok', slice: s, score: best);
  }
}
