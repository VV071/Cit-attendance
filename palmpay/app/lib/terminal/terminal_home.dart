import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../customer/customer_data.dart';
import '../shared/api.dart';
import '../shared/app_theme.dart';
import '../shared/capture_screen.dart';
import '../shared/messages.dart';
import '../shared/money.dart';
import '../shared/providers.dart';
import '../shared/widgets.dart';
import 'terminal_controller.dart';

const riskTermsVersion = 'risk-2026-11-v1';

class TerminalHome extends ConsumerStatefulWidget {
  final TerminalController controller;
  final String merchantUid;
  final Map<String, dynamic> merchant;
  const TerminalHome({super.key, required this.controller, required this.merchantUid, required this.merchant});
  @override
  ConsumerState<TerminalHome> createState() => _TerminalHomeState();
}

class _TerminalHomeState extends ConsumerState<TerminalHome> {
  String _amount = '';

  TerminalController get c => widget.controller;

  Future<void> _charge() async {
    final paise = parseRupees(_amount);
    if (paise == null) return toast(context, 'Enter an amount');
    final limits = await ref.read(limitsProvider.future).catchError((_) => <String, dynamic>{});
    final pinAbove = (limits['online_palm_only_max_paise'] as int?) ?? 50000;
    if (!mounted) return;
    final out = await Navigator.of(context).push<ChargeOutcome>(MaterialPageRoute(
      builder: (_) => ChargeFlow(controller: c, amountPaise: paise, pinAbovePaise: pinAbove),
    ));
    if (out != null && mounted) {
      if (out.approved) setState(() => _amount = '');
      await Navigator.of(context).push(MaterialPageRoute(builder: (_) => ResultScreen(outcome: out, amountPaise: paise)));
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: c,
        builder: (context, _) => PageShell(
          title: widget.merchant['name'] as String? ?? 'Terminal',
          actions: [
            IconButton(
              key: const ValueKey('sync'),
              tooltip: 'Sync now',
              onPressed: c.syncing ? null : () => c.sync(),
              icon: c.syncing ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.sync),
            ),
            PopupMenuButton<String>(
              onSelected: (v) {
                if (v == 'settle') Navigator.of(context).push(MaterialPageRoute(builder: (_) => SettlementScreen(merchantUid: widget.merchantUid, controller: c)));
                if (v == 'risk') Navigator.of(context).push(MaterialPageRoute(builder: (_) => RiskScreen(merchant: widget.merchant)));
                if (v == 'signout') FirebaseAuth.instance.signOut();
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'settle', child: Text('Settlement & offline queue')),
                PopupMenuItem(value: 'risk', child: Text('Offline risk settings')),
                PopupMenuItem(value: 'signout', child: Text('Sign out')),
              ],
            ),
          ],
          child: Padding(
            padding: const EdgeInsets.all(AppTheme.spacingMd),
            child: Column(children: [
              _SyncBanner(c: c),
              const Spacer(),
              Text(_amount.isEmpty ? '₹0' : '₹$_amount', key: const ValueKey('amount'), style: AppTheme.displayLarge),
              const SizedBox(height: AppTheme.spacingLg),
              Keypad(decimal: true, onKey: (k) => setState(() => _amount = applyKey(_amount, k, maxLength: 8, decimal: true))),
              const SizedBox(height: AppTheme.spacingMd),
              BusyButton(label: 'Charge by palm', onPressed: _amount.isEmpty ? null : _charge),
            ]),
          ),
        ),
      );
}

class _SyncBanner extends StatelessWidget {
  final TerminalController c;
  const _SyncBanner({required this.c});
  @override
  Widget build(BuildContext context) {
    final q = c.store.queue.length;
    final last = c.store.lastSyncAt == 0 ? 'never' : '${DateTime.fromMillisecondsSinceEpoch(c.store.lastSyncAt)}'.substring(11, 16);
    final color = c.lastSyncError != null ? AppTheme.warningAmber : AppTheme.successGreen;
    return Glass(
      padding: const EdgeInsets.all(AppTheme.spacingMd),
      child: Row(children: [
        Icon(c.lastSyncError != null ? Icons.cloud_off : Icons.cloud_done, color: color),
        const SizedBox(width: AppTheme.spacingMd),
        Expanded(
          child: Text(
            '${c.lastSyncError != null ? 'Offline — ' : ''}last sync $last · ${c.store.slices.length} customers ready offline'
            '${q > 0 ? ' · $q unsynced (${rupees(c.store.queuedPaise)})' : ''}',
            style: AppTheme.bodySmall,
          ),
        ),
      ]),
    );
  }
}

/// Customer-facing steps: PalmPay ID -> palm scan -> PIN (only above ₹500).
class ChargeFlow extends StatefulWidget {
  final TerminalController controller;
  final int amountPaise, pinAbovePaise;
  const ChargeFlow({super.key, required this.controller, required this.amountPaise, required this.pinAbovePaise});
  @override
  State<ChargeFlow> createState() => _ChargeFlowState();
}

class _ChargeFlowState extends State<ChargeFlow> {
  String _id = '', _pin = '';
  int _digits = 4;
  bool _askPin = false, _busy = false;
  List<double>? _probe;
  int _palmTries = 0;

  bool get _needsPin => widget.amountPaise > widget.pinAbovePaise;

  Future<void> _scan() async {
    final res = await Navigator.of(context).pushNamed('/capture', arguments: {'mode': 'probe'}) as CaptureResult?;
    if (res == null || !mounted) return;
    _probe = res.template.toList();
    if (_needsPin) {
      setState(() => _askPin = true);
    } else {
      await _submit();
    }
  }

  Future<void> _submit() async {
    setState(() => _busy = true);
    try {
      final out = await widget.controller.charge(
        amountPaise: widget.amountPaise,
        shortId: _id,
        probe: _probe!,
        pin: _needsPin ? _pin : null,
      );
      if (!mounted) return;
      if (out.reason == 'need-more-digits') {
        setState(() {
          _digits = 6;
          _id = '';
          _askPin = false;
          _busy = false;
        });
        return toast(context, reasonText(out.reason));
      }
      if (out.reason == 'palm-not-matched' && ++_palmTries < 3) {
        setState(() {
          _busy = false;
          _askPin = false;
        });
        return toast(context, '${reasonText(out.reason)} (${3 - _palmTries} tries left)');
      }
      Navigator.of(context).pop(out);
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      toast(context, errorText(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final entering = _askPin ? _pin : _id;
    final target = _askPin ? 6 : _digits;
    return PageShell(
      title: 'Pay ${rupees(widget.amountPaise)}',
      child: Padding(
        padding: const EdgeInsets.all(AppTheme.spacingMd),
        child: Column(children: [
          Text(
            _askPin ? 'Customer: enter your PalmPay PIN' : 'Customer: enter the last $_digits digits of your phone',
            style: AppTheme.headlineMedium,
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: AppTheme.spacingLg),
          Text(_askPin ? '•' * _pin.length : _id.padRight(_digits, '–'), key: const ValueKey('entry'), style: AppTheme.displayMedium),
          const Spacer(),
          Keypad(onKey: (k) => setState(() {
                if (_askPin) {
                  _pin = applyKey(_pin, k, maxLength: 6);
                } else {
                  _id = applyKey(_id, k, maxLength: _digits);
                }
              })),
          const SizedBox(height: AppTheme.spacingMd),
          BusyButton(
            label: _askPin ? 'Pay' : 'Scan palm',
            busy: _busy,
            onPressed: _askPin
                ? (_pin.length >= 4 ? _submit : null)
                : (entering.length == target ? _scan : null),
          ),
        ]),
      ),
    );
  }
}

class ResultScreen extends StatelessWidget {
  final ChargeOutcome outcome;
  final int amountPaise;
  const ResultScreen({super.key, required this.outcome, required this.amountPaise});
  @override
  Widget build(BuildContext context) {
    final ok = outcome.approved;
    return PageShell(
      title: ok ? 'Paid' : 'Declined',
      child: Padding(
        padding: const EdgeInsets.all(AppTheme.spacingXl),
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Icon(ok ? Icons.check_circle : Icons.cancel, size: 96, color: ok ? AppTheme.successGreen : AppTheme.errorRed),
          const SizedBox(height: AppTheme.spacingLg),
          Text(ok ? rupees(amountPaise) : reasonText(outcome.reason), style: ok ? AppTheme.displayMedium : AppTheme.bodyLarge, textAlign: TextAlign.center),
          if (ok) Text(outcome.offline ? 'Offline payment — settles when this terminal syncs. The customer is alerted then.' : 'Verified by ${outcome.factor}',
              style: AppTheme.bodySmall, textAlign: TextAlign.center),
          const SizedBox(height: AppTheme.spacingXl),
          BusyButton(label: 'Done', onPressed: () => Navigator.of(context).pop()),
        ]),
      ),
    );
  }
}

class SettlementScreen extends ConsumerWidget {
  final String merchantUid;
  final TerminalController controller;
  const SettlementScreen({super.key, required this.merchantUid, required this.controller});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final bal = ref.watch(balanceProvider('merchant_$merchantUid')).value ?? 0;
    final ledger = ref.watch(ledgerProvider(merchantUid)).value ?? const [];
    final q = controller.store.queue;
    return PageShell(
      title: 'Settlement',
      child: ListView(padding: const EdgeInsets.all(AppTheme.spacingMd), children: [
        Glass(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Settled to your shop', style: AppTheme.bodySmall),
            Text(rupees(bal), style: AppTheme.displayMedium),
            if (q.isNotEmpty) Text('+ ${rupees(controller.store.queuedPaise)} in ${q.length} offline payments waiting to sync', style: AppTheme.bodySmall),
          ]),
        ),
        const SizedBox(height: AppTheme.spacingMd),
        for (final r in q)
          ListTile(
            leading: const Icon(Icons.schedule, color: AppTheme.warningAmber),
            title: Text(rupees(r.amountPaise), style: AppTheme.bodyLarge),
            subtitle: Text('Offline #${r.counter} · ${'${DateTime.fromMillisecondsSinceEpoch(r.createdAt)}'.substring(0, 16)} · not yet synced',
                style: AppTheme.bodySmall),
          ),
        for (final t in ledger)
          ListTile(
            leading: Icon(t['kind'] == 'palm_offline' ? Icons.cloud_off : Icons.check, color: AppTheme.successGreen),
            title: Text(rupees(deltaFor(t, 'merchant_$merchantUid')), style: AppTheme.bodyLarge),
            subtitle: Text('${t['kind'] == 'palm_offline' ? 'Offline' : 'Online'} · ${(t['meta'] as Map?)?['factor'] ?? 'palm'}', style: AppTheme.bodySmall),
          ),
      ]),
    );
  }
}

class RiskScreen extends ConsumerStatefulWidget {
  final Map<String, dynamic> merchant;
  const RiskScreen({super.key, required this.merchant});
  @override
  ConsumerState<RiskScreen> createState() => _RiskScreenState();
}

class _RiskScreenState extends ConsumerState<RiskScreen> {
  final _name = TextEditingController();
  bool _busy = false;
  @override
  Widget build(BuildContext context) {
    final accepted = widget.merchant['risk_acceptance'] != null;
    return PageShell(
      title: 'Offline risk',
      child: ListView(padding: const EdgeInsets.all(AppTheme.spacingLg), children: [
        Text(
          'By default every customer\'s offline allowance is fully backed by money held aside, so offline payments cannot fail to settle.\n\n'
          'If PalmPay enables overcommit, your terminals may receive larger allowances than the money held. '
          'A customer could then overspend across several offline terminals before any of them syncs. '
          'The worst-case loss is the total allowance on all terminals minus the money held, and it is yours: '
          'any shortfall the customer\'s wallet cannot cover is not paid to you.',
          style: AppTheme.bodyMedium,
        ),
        const SizedBox(height: AppTheme.spacingLg),
        if (accepted)
          Text('Accepted by ${(widget.merchant['risk_acceptance'] as Map)['accepted_by']}.', style: AppTheme.bodyLarge)
        else ...[
          TextField(controller: _name, decoration: const InputDecoration(labelText: 'Your full name (as signature)')),
          const SizedBox(height: AppTheme.spacingLg),
          BusyButton(
            label: 'I accept the offline overspend risk',
            busy: _busy,
            onPressed: () async {
              if (_name.text.trim().length < 3) return toast(context, 'Type your full name');
              setState(() => _busy = true);
              try {
                await ref.read(apiProvider).call('acceptOfflineRiskFn', {'accepted_by': _name.text.trim(), 'terms_version': riskTermsVersion});
                if (context.mounted) Navigator.of(context).pop();
              } catch (e) {
                if (context.mounted) toast(context, errorText(e));
              } finally {
                if (mounted) setState(() => _busy = false);
              }
            },
          ),
        ],
      ]),
    );
  }
}
