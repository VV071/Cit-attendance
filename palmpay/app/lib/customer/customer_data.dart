import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

final _db = FirebaseFirestore.instance;

final userDocProvider = StreamProvider.family<Map<String, dynamic>?, String>(
    (ref, uid) => _db.doc('users/$uid').snapshots().map((s) => s.data()));

final balanceProvider = StreamProvider.family<int, String>(
    (ref, accountId) => _db.doc('accounts/$accountId').snapshots().map((s) => (s.data()?['balance_paise'] as int?) ?? 0));

final ledgerProvider = StreamProvider.family<List<Map<String, dynamic>>, String>((ref, party) => _db
    .collection('ledger')
    .where('parties', arrayContains: party)
    .orderBy('created_at', descending: true)
    .limit(30)
    .snapshots()
    .map((q) => [for (final d in q.docs) {'id': d.id, ...d.data()}]));

final notificationsProvider = StreamProvider.family<List<Map<String, dynamic>>, String>((ref, uid) => _db
    .collection('notifications')
    .where('uid', isEqualTo: uid)
    .orderBy('created_at', descending: true)
    .limit(30)
    .snapshots()
    .map((q) => [for (final d in q.docs) d.data()]));

final limitsProvider = FutureProvider<Map<String, dynamic>>((ref) async {
  final s = await _db.doc('config/limits').get();
  return {
    'offline_per_txn_paise': 50000,
    'offline_total_paise': 200000,
    'online_palm_only_max_paise': 50000,
    ...?s.data(),
  };
});

/// Signed amount of a ledger entry for one account (negative = money out).
int deltaFor(Map<String, dynamic> ledger, String accountId) {
  for (final e in (ledger['entries'] as List? ?? const [])) {
    if ((e as Map)['account'] == accountId) return e['delta'] as int;
  }
  return 0;
}
