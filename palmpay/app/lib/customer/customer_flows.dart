import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:razorpay_flutter/razorpay_flutter.dart';

import '../palm/hand_detector.dart';
import '../shared/api.dart';
import '../shared/app_theme.dart';
import '../shared/capture_screen.dart';
import '../shared/money.dart';
import '../shared/providers.dart';
import '../shared/widgets.dart';
import 'customer_data.dart';

// Must match functions/src/users.js and offline.js.
const biometricConsentVersion = '2026-11-v1';
const offlineConsentVersion = '2026-11-offline-v1';

// ── Palm enrolment ──────────────────────────────────────────────────────────

class EnrollScreen extends ConsumerStatefulWidget {
  final String uid;
  const EnrollScreen({super.key, required this.uid});
  @override
  ConsumerState<EnrollScreen> createState() => _EnrollScreenState();
}

class _EnrollScreenState extends ConsumerState<EnrollScreen> {
  bool _consent = false, _busy = false;
  HandSide _hand = HandSide.right;

  Future<void> _start() async {
    final nav = Navigator.of(context);
    final res = await nav.pushNamed('/capture', arguments: {'mode': 'enroll', 'handSide': _hand}) as CaptureResult?;
    if (res == null || !mounted) return;
    setState(() => _busy = true);
    try {
      final model = (await ref.read(deployConfigProvider.future)).modelVersion;
      await ref.read(apiProvider).call('enrollPalmFn', {
        'hand_side': _hand.label,
        'consent_version': biometricConsentVersion,
        'templates': [
          for (final p in res.passTemplates)
            {'vec': p.vec.toList(), 'model_version': model, 'enroll_luma_mean': p.lumaMean},
        ],
      });
      if (!mounted) return;
      toast(context, 'Palm enrolled');
      nav.pop();
    } catch (e) {
      if (mounted) toast(context, errorText(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PageShell(
        title: 'Enrol your palm',
        child: ListView(padding: const EdgeInsets.all(AppTheme.spacingLg), children: [
          Glass(
            child: Text(
              'How PalmPay uses your palm\n\n'
              '• We turn 4 scans of your palm into 4 numeric templates. No photo is stored.\n'
              '• Templates are kept on our servers in India and used only to confirm it is you when you pay.\n'
              '• If you turn on offline payments, encrypted templates are also copied to the terminals of shops '
              'where you have paid before, and are deleted from them within 7 days or when you turn offline off.\n'
              '• You can delete your palm data at any time from the menu (Digital Personal Data Protection Act, 2023).',
              style: AppTheme.bodyMedium,
            ),
          ),
          CheckboxListTile(
            key: const ValueKey('bio_consent'),
            value: _consent,
            onChanged: (v) => setState(() => _consent = v ?? false),
            title: Text('I agree to the biometric processing described above', style: AppTheme.bodyMedium),
          ),
          SegmentedButton<HandSide>(
            segments: const [
              ButtonSegment(value: HandSide.left, label: Text('Left hand')),
              ButtonSegment(value: HandSide.right, label: Text('Right hand')),
            ],
            selected: {_hand},
            onSelectionChanged: (s) => setState(() => _hand = s.first),
          ),
          const SizedBox(height: AppTheme.spacingLg),
          Text('You will scan 4 times. Move to slightly different light or angle between scans.', style: AppTheme.bodySmall),
          const SizedBox(height: AppTheme.spacingMd),
          BusyButton(label: 'Start scan', busy: _busy, onPressed: _consent ? _start : null),
        ]),
      );
}

// ── PIN ─────────────────────────────────────────────────────────────────────

class PinScreen extends ConsumerStatefulWidget {
  final String uid;
  final bool hasPin;
  const PinScreen({super.key, required this.uid, required this.hasPin});
  @override
  ConsumerState<PinScreen> createState() => _PinScreenState();
}

class _PinScreenState extends ConsumerState<PinScreen> {
  final _old = TextEditingController(), _pin = TextEditingController(), _again = TextEditingController();
  bool _busy = false;

  Future<void> _save() async {
    if (_pin.text != _again.text) return toast(context, 'PINs do not match');
    setState(() => _busy = true);
    try {
      await ref.read(apiProvider).call('setPinFn', {'pin': _pin.text, if (widget.hasPin) 'old_pin': _old.text});
      if (!mounted) return;
      toast(context, 'PIN saved');
      Navigator.of(context).pop();
    } catch (e) {
      if (mounted) toast(context, errorText(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _field(TextEditingController c, String label, String key) => Padding(
        padding: const EdgeInsets.only(bottom: AppTheme.spacingMd),
        child: TextField(
          key: ValueKey(key),
          controller: c,
          obscureText: true,
          keyboardType: TextInputType.number,
          maxLength: 6,
          decoration: InputDecoration(labelText: label, counterText: ''),
        ),
      );

  @override
  Widget build(BuildContext context) => PageShell(
        title: widget.hasPin ? 'Change PIN' : 'Set PIN',
        child: ListView(padding: const EdgeInsets.all(AppTheme.spacingLg), children: [
          Text('4–6 digits. Shops ask for it on palm payments above ₹500. Never share it.', style: AppTheme.bodyMedium),
          const SizedBox(height: AppTheme.spacingLg),
          if (widget.hasPin) _field(_old, 'Current PIN', 'old_pin'),
          _field(_pin, 'New PIN', 'new_pin'),
          _field(_again, 'Repeat new PIN', 'new_pin2'),
          BusyButton(label: 'Save PIN', busy: _busy, onPressed: _save),
        ]),
      );
}

// ── Top-up via Razorpay (test mode) ─────────────────────────────────────────

class TopupScreen extends ConsumerStatefulWidget {
  final String uid;
  final String? phone;
  const TopupScreen({super.key, required this.uid, this.phone});
  @override
  ConsumerState<TopupScreen> createState() => _TopupScreenState();
}

class _TopupScreenState extends ConsumerState<TopupScreen> {
  final _amount = TextEditingController(text: '500');
  final _rzp = Razorpay();
  String? _orderId;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _rzp.on(Razorpay.EVENT_PAYMENT_SUCCESS, _onSuccess);
    _rzp.on(Razorpay.EVENT_PAYMENT_ERROR, (PaymentFailureResponse r) {
      if (!mounted) return;
      setState(() => _busy = false);
      toast(context, 'Payment not completed${r.message == null ? '' : ': ${r.message}'}');
    });
  }

  @override
  void dispose() {
    _rzp.clear();
    super.dispose();
  }

  Future<void> _pay() async {
    final paise = parseRupees(_amount.text);
    if (paise == null) return toast(context, 'Enter an amount like 500 or 250.50');
    setState(() => _busy = true);
    try {
      final o = await ref.read(apiProvider).call('createTopupOrderFn', {'amount_paise': paise});
      _orderId = o['order_id'] as String;
      _rzp.open({
        'key': o['key_id'],
        'amount': o['amount_paise'],
        'currency': 'INR',
        'order_id': _orderId,
        'name': 'PalmPay',
        'description': 'Wallet top-up',
        if (widget.phone != null) 'prefill': {'contact': widget.phone},
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      toast(context, errorText(e));
    }
  }

  Future<void> _onSuccess(PaymentSuccessResponse r) async {
    try {
      await ref.read(apiProvider).call('verifyTopupFn', {
        'order_id': r.orderId ?? _orderId,
        'payment_id': r.paymentId,
        'signature': r.signature,
      });
      if (!mounted) return;
      toast(context, 'Money added');
      Navigator.of(context).pop();
    } catch (e) {
      // The webhook will still credit a captured payment; tell the user so.
      if (mounted) toast(context, 'Payment received; your balance will update shortly. (${errorText(e)})');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PageShell(
        title: 'Add money',
        child: ListView(padding: const EdgeInsets.all(AppTheme.spacingLg), children: [
          TextField(
            key: const ValueKey('topup_amount'),
            controller: _amount,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(prefixText: '₹ ', labelText: 'Amount'),
          ),
          const SizedBox(height: AppTheme.spacingSm),
          Wrap(spacing: 8, children: [
            for (final v in ['200', '500', '1000', '2000'])
              ActionChip(label: Text('₹$v'), onPressed: () => _amount.text = v),
          ]),
          const SizedBox(height: AppTheme.spacingLg),
          BusyButton(label: 'Pay with Razorpay', busy: _busy, onPressed: _pay),
          const SizedBox(height: AppTheme.spacingMd),
          Text('Test mode: no real money moves. Use Razorpay test cards or test UPI.', style: AppTheme.bodySmall),
        ]),
      );
}

// ── Offline mode ────────────────────────────────────────────────────────────

class OfflineScreen extends ConsumerStatefulWidget {
  final String uid;
  const OfflineScreen({super.key, required this.uid});
  @override
  ConsumerState<OfflineScreen> createState() => _OfflineScreenState();
}

class _OfflineScreenState extends ConsumerState<OfflineScreen> {
  bool _consent = false, _busy = false;
  double _target = 1000;

  Future<void> _run(String fn, [Map<String, dynamic>? data]) async {
    setState(() => _busy = true);
    try {
      final r = await ref.read(apiProvider).call(fn, data);
      if (!mounted) return;
      toast(context, fn == 'disableOfflineFn' && r['reason'] == 'slices-outstanding'
          ? 'Offline turned off. The held money returns to your wallet once shop terminals sync (within 3 days).'
          : 'Saved');
      Navigator.of(context).pop();
    } catch (e) {
      if (mounted) toast(context, errorText(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final user = ref.watch(userDocProvider(widget.uid)).value ?? const {};
    final enabled = (user['offline'] as Map?)?['enabled'] == true;
    final escrow = ref.watch(balanceProvider('escrow_${widget.uid}')).value ?? 0;
    final wallet = ref.watch(balanceProvider('wallet_${widget.uid}')).value ?? 0;
    return PageShell(
      title: 'Offline payments',
      child: ListView(padding: const EdgeInsets.all(AppTheme.spacingLg), children: [
        Glass(
          child: Text(
            'Offline payments let you pay by palm when the shop has no internet.\n\n'
            '• Up to ₹500 per payment and ₹2,000 in total, until you top up offline again here (RBI offline framework).\n'
            '• Face to face at a PalmPay terminal only; no PIN or OTP is asked offline.\n'
            '• The amount you choose is moved from your wallet and held for offline use.\n'
            '• Your encrypted palm templates are copied to terminals of shops where you have paid online before, and deleted within 7 days.\n'
            '• Payment alerts may arrive later, when the terminal reconnects.\n'
            '• Turning this off returns the held money to your wallet after terminals sync.',
            style: AppTheme.bodyMedium,
          ),
        ),
        const SizedBox(height: AppTheme.spacingMd),
        if (enabled) Text('Held for offline: ${rupees(escrow)}', style: AppTheme.headlineMedium),
        Text('Wallet: ${rupees(wallet)}', style: AppTheme.bodySmall),
        const SizedBox(height: AppTheme.spacingMd),
        Text('Offline balance: ${rupees((_target * 100).round())}', style: AppTheme.bodyLarge),
        Slider(min: 100, max: 2000, divisions: 19, value: _target, onChanged: (v) => setState(() => _target = v)),
        CheckboxListTile(
          key: const ValueKey('offline_consent'),
          value: _consent,
          onChanged: (v) => setState(() => _consent = v ?? false),
          title: Text('I turn on offline payments and agree to the terms above', style: AppTheme.bodyMedium),
        ),
        BusyButton(
          label: enabled ? 'Refill offline balance' : 'Turn on offline payments',
          busy: _busy,
          onPressed: _consent
              ? () => _run('enableOfflineFn', {'target_paise': (_target * 100).round(), 'consent_version': offlineConsentVersion})
              : null,
        ),
        if (enabled) ...[
          const SizedBox(height: AppTheme.spacingMd),
          OutlinedButton(onPressed: _busy ? null : () => _run('disableOfflineFn'), child: const Text('Turn off offline payments')),
        ],
      ]),
    );
  }
}

// ── Erasure ─────────────────────────────────────────────────────────────────

class DeleteDataScreen extends ConsumerStatefulWidget {
  final String uid;
  const DeleteDataScreen({super.key, required this.uid});
  @override
  ConsumerState<DeleteDataScreen> createState() => _DeleteDataScreenState();
}

class _DeleteDataScreenState extends ConsumerState<DeleteDataScreen> {
  bool _busy = false;
  @override
  Widget build(BuildContext context) => PageShell(
        title: 'Delete my data',
        child: Padding(
          padding: const EdgeInsets.all(AppTheme.spacingLg),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(
              'This permanently deletes your palm templates, PIN and PalmPay ID, and removes your templates from shop terminals at their next sync. '
              'Your wallet and offline balance must be ₹0 first. Transaction records are kept as required by law.',
              style: AppTheme.bodyMedium,
            ),
            const SizedBox(height: AppTheme.spacingLg),
            BusyButton(
              label: 'Delete permanently',
              busy: _busy,
              onPressed: () async {
                setState(() => _busy = true);
                try {
                  await ref.read(apiProvider).call('deleteMyDataFn');
                  if (!context.mounted) return;
                  toast(context, 'Your data was deleted');
                  Navigator.of(context).pop();
                } catch (e) {
                  if (context.mounted) toast(context, errorText(e));
                } finally {
                  if (mounted) setState(() => _busy = false);
                }
              },
            ),
          ]),
        ),
      );
}
