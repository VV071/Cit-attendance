import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../shared/api.dart';
import '../shared/app_theme.dart';
import '../shared/money.dart';
import '../shared/providers.dart';
import '../shared/widgets.dart';
import 'customer_data.dart';
import 'customer_flows.dart';

class CustomerHome extends ConsumerWidget {
  final String uid;
  const CustomerHome({super.key, required this.uid});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final user = ref.watch(userDocProvider(uid)).value ?? const {};
    final wallet = ref.watch(balanceProvider('wallet_$uid')).value ?? 0;
    final escrow = ref.watch(balanceProvider('escrow_$uid')).value ?? 0;
    final ledger = ref.watch(ledgerProvider(uid)).value ?? const [];
    final enrolled = user['palm_enrolled'] == true;
    final pinSet = user['pin_set'] == true;
    final offline = (user['offline'] as Map?)?['enabled'] == true;
    void go(Widget w) => Navigator.of(context).push(MaterialPageRoute(builder: (_) => w));

    return PageShell(
      title: 'PalmPay',
      actions: [
        IconButton(icon: const Icon(Icons.notifications_none), onPressed: () => go(InboxScreen(uid: uid))),
        PopupMenuButton<String>(
          onSelected: (v) async {
            if (v == 'delete') go(DeleteDataScreen(uid: uid));
            if (v == 'signout') await FirebaseAuth.instance.signOut();
            if (v == 'mode') await ref.read(modeProvider.notifier).set(null);
          },
          itemBuilder: (_) => const [
            PopupMenuItem(value: 'delete', child: Text('Delete my data')),
            PopupMenuItem(value: 'signout', child: Text('Sign out')),
            PopupMenuItem(value: 'mode', child: Text('Switch device mode')),
          ],
        ),
      ],
      child: ListView(padding: const EdgeInsets.all(AppTheme.spacingMd), children: [
        Glass(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Wallet balance', style: AppTheme.bodySmall),
            Text(rupees(wallet), key: const ValueKey('wallet_balance'), style: AppTheme.displayMedium),
            if (offline || escrow > 0)
              Text('+ ${rupees(escrow)} held for offline payments', style: AppTheme.bodySmall.copyWith(color: AppTheme.accentTeal)),
            const SizedBox(height: AppTheme.spacingMd),
            Row(children: [
              Expanded(
                child: ElevatedButton.icon(
                  key: const ValueKey('add_money'),
                  onPressed: () => go(TopupScreen(uid: uid, phone: user['phone'] as String?)),
                  icon: const Icon(Icons.add),
                  label: const Text('Add money'),
                ),
              ),
            ]),
          ]),
        ),
        const SizedBox(height: AppTheme.spacingMd),
        if (user['short_id4'] != null)
          Glass(
            child: Row(children: [
              const Icon(Icons.badge_outlined, color: AppTheme.accentCyan),
              const SizedBox(width: AppTheme.spacingMd),
              Expanded(
                child: Text('At the counter, give your PalmPay ID ${user['short_id4']} (last 4 digits of your phone), then show your palm.',
                    style: AppTheme.bodyMedium),
              ),
            ]),
          ),
        const SizedBox(height: AppTheme.spacingMd),
        _Step(done: enrolled, title: enrolled ? 'Palm enrolled (${user['hand_side']} hand)' : 'Enrol your palm',
            subtitle: 'Needed for every palm payment', onTap: () => go(EnrollScreen(uid: uid))),
        _Step(done: pinSet, title: pinSet ? 'PIN set' : 'Set a PIN', subtitle: 'Asked for payments above ₹500',
            onTap: () => go(PinScreen(uid: uid, hasPin: pinSet))),
        _Step(done: offline, title: offline ? 'Offline payments on' : 'Offline payments off',
            subtitle: 'Pay up to ₹500 even when the shop has no internet', onTap: enrolled ? () => go(OfflineScreen(uid: uid)) : null),
        const SizedBox(height: AppTheme.spacingLg),
        Text('Activity', style: AppTheme.headlineMedium),
        const SizedBox(height: AppTheme.spacingSm),
        if (ledger.isEmpty) Text('No transactions yet.', style: AppTheme.bodySmall),
        for (final t in ledger) _LedgerTile(t: t, uid: uid),
      ]),
    );
  }
}

class _Step extends StatelessWidget {
  final bool done;
  final String title, subtitle;
  final VoidCallback? onTap;
  const _Step({required this.done, required this.title, required this.subtitle, this.onTap});
  @override
  Widget build(BuildContext context) => ListTile(
        onTap: onTap,
        leading: Icon(done ? Icons.check_circle : Icons.radio_button_unchecked, color: done ? AppTheme.successGreen : AppTheme.textHint),
        title: Text(title, style: AppTheme.bodyLarge),
        subtitle: Text(subtitle, style: AppTheme.bodySmall),
        trailing: onTap == null ? null : const Icon(Icons.chevron_right),
      );
}

const _kindLabel = {
  'topup': 'Added money',
  'palm_online': 'Paid',
  'palm_offline': 'Paid (offline)',
  'offline_fund': 'Moved to offline balance',
  'offline_release': 'Offline balance returned',
};

class _LedgerTile extends StatelessWidget {
  final Map<String, dynamic> t;
  final String uid;
  const _LedgerTile({required this.t, required this.uid});
  @override
  Widget build(BuildContext context) {
    final kind = t['kind'] as String? ?? '';
    final meta = (t['meta'] as Map?) ?? const {};
    final wallet = deltaFor(t, 'wallet_$uid');
    final escrow = deltaFor(t, 'escrow_$uid');
    // Wallet<->escrow moves net to zero; show the wallet side for those.
    final amount = (kind == 'offline_fund' || kind == 'offline_release') ? wallet : wallet + escrow;
    final when = (t['created_at'] as dynamic)?.toDate() as DateTime?;
    return ListTile(
      dense: true,
      title: Text('${_kindLabel[kind] ?? kind}${meta['merchant_name'] != null ? ' · ${meta['merchant_name']}' : ''}', style: AppTheme.bodyMedium),
      subtitle: Text(when == null ? '' : '${when.toLocal()}'.substring(0, 16), style: AppTheme.bodySmall),
      trailing: Text(
        '${amount >= 0 ? '+' : '−'}${rupees(amount.abs())}',
        style: AppTheme.labelLarge.copyWith(color: amount >= 0 ? AppTheme.successGreen : AppTheme.textPrimary),
      ),
    );
  }
}

class InboxScreen extends ConsumerWidget {
  final String uid;
  const InboxScreen({super.key, required this.uid});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final items = ref.watch(notificationsProvider(uid));
    return PageShell(
      title: 'Alerts',
      child: items.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(child: Text(errorText(e))),
        data: (list) => list.isEmpty
            ? Center(child: Text('No alerts yet.', style: AppTheme.bodyMedium))
            : ListView(children: [
                for (final n in list)
                  ListTile(title: Text(n['title'] ?? '', style: AppTheme.bodyLarge), subtitle: Text(n['body'] ?? '', style: AppTheme.bodySmall)),
              ]),
      ),
    );
  }
}
