import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../shared/api.dart';
import '../shared/app_theme.dart';
import '../shared/providers.dart';
import '../shared/widgets.dart';
import 'offline_store.dart';
import 'terminal_controller.dart';
import 'terminal_home.dart';
import 'terminal_signer.dart';

const _terminalIdKey = 'palmpay.terminal.id';

final merchantDocProvider = StreamProvider.family<Map<String, dynamic>?, String>(
    (ref, uid) => FirebaseFirestore.instance.doc('merchants/$uid').snapshots().map((s) => s.data()));

final terminalControllerProvider = FutureProvider<TerminalController?>((ref) async {
  final prefs = ref.watch(prefsProvider);
  final id = prefs.getString(_terminalIdKey);
  if (id == null) return null;
  try {
    await FirebaseAuth.instance.currentUser?.getIdToken(true); // pick up the merchant claim
  } catch (_) {/* offline start: the cached token still works for local payments */}
  final secrets = DeviceSecretStore();
  final c = TerminalController(
    api: ref.read(apiProvider),
    store: await OfflineStore.open(prefs, secrets),
    signer: TerminalSigner(secrets),
    terminalId: id,
  )..startAutoSync();
  ref.onDispose(c.dispose);
  return c;
});

/// Merchant sign-in -> verified email -> shop approved -> device registered -> terminal.
class MerchantGate extends ConsumerWidget {
  const MerchantGate({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final user = ref.watch(authProvider).value;
    if (user == null || user.email == null) return const MerchantSignInScreen();
    if (!user.emailVerified) return const _VerifyEmail();
    final m = ref.watch(merchantDocProvider(user.uid));
    return m.when(
      loading: () => const Scaffold(body: Center(child: CircularProgressIndicator())),
      error: (e, _) => PageShell(title: 'PalmPay Terminal', child: Center(child: Text(errorText(e)))),
      data: (doc) {
        if (doc == null) return const _RegisterShop();
        if (doc['status'] != 'active') return const _AwaitingApproval();
        final term = ref.watch(terminalControllerProvider);
        return term.when(
          loading: () => const Scaffold(body: Center(child: CircularProgressIndicator())),
          error: (e, _) => PageShell(title: 'PalmPay Terminal', child: Center(child: Text(errorText(e)))),
          data: (c) => c == null ? const _RegisterDevice() : TerminalHome(controller: c, merchantUid: user.uid, merchant: doc),
        );
      },
    );
  }
}

class MerchantSignInScreen extends ConsumerStatefulWidget {
  const MerchantSignInScreen({super.key});
  @override
  ConsumerState<MerchantSignInScreen> createState() => _MerchantSignInState();
}

class _MerchantSignInState extends ConsumerState<MerchantSignInScreen> {
  final _email = TextEditingController(), _pass = TextEditingController();
  bool _busy = false, _create = false;

  Future<void> _go() async {
    setState(() => _busy = true);
    try {
      final a = FirebaseAuth.instance;
      if (_create) {
        final c = await a.createUserWithEmailAndPassword(email: _email.text.trim(), password: _pass.text);
        await c.user!.sendEmailVerification();
      } else {
        await a.signInWithEmailAndPassword(email: _email.text.trim(), password: _pass.text);
      }
    } on FirebaseAuthException catch (e) {
      if (mounted) toast(context, e.message ?? e.code);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PageShell(
        title: 'Shop sign-in',
        actions: [IconButton(onPressed: () => ref.read(modeProvider.notifier).set(null), icon: const Icon(Icons.swap_horiz))],
        child: ListView(padding: const EdgeInsets.all(AppTheme.spacingLg), children: [
          TextField(key: const ValueKey('m_email'), controller: _email, keyboardType: TextInputType.emailAddress, decoration: const InputDecoration(labelText: 'Email')),
          const SizedBox(height: AppTheme.spacingMd),
          TextField(key: const ValueKey('m_pass'), controller: _pass, obscureText: true, decoration: const InputDecoration(labelText: 'Password (8+ characters)')),
          const SizedBox(height: AppTheme.spacingLg),
          BusyButton(label: _create ? 'Create shop account' : 'Sign in', busy: _busy, onPressed: _go),
          TextButton(onPressed: () => setState(() => _create = !_create), child: Text(_create ? 'I already have an account' : 'New shop? Create an account')),
        ]),
      );
}

class _VerifyEmail extends StatelessWidget {
  const _VerifyEmail();
  @override
  Widget build(BuildContext context) => PageShell(
        title: 'Verify email',
        child: Padding(
          padding: const EdgeInsets.all(AppTheme.spacingLg),
          child: Column(children: [
            Text('We sent a verification link to ${FirebaseAuth.instance.currentUser?.email}. Open it, then tap below.', style: AppTheme.bodyMedium),
            const SizedBox(height: AppTheme.spacingLg),
            BusyButton(label: 'I have verified', onPressed: () => FirebaseAuth.instance.currentUser?.reload()),
            TextButton(onPressed: () => FirebaseAuth.instance.currentUser?.sendEmailVerification(), child: const Text('Resend link')),
            TextButton(onPressed: FirebaseAuth.instance.signOut, child: const Text('Sign out')),
          ]),
        ),
      );
}

class _RegisterShop extends ConsumerStatefulWidget {
  const _RegisterShop();
  @override
  ConsumerState<_RegisterShop> createState() => _RegisterShopState();
}

class _RegisterShopState extends ConsumerState<_RegisterShop> {
  final _name = TextEditingController();
  bool _busy = false;
  @override
  Widget build(BuildContext context) => PageShell(
        title: 'Register your shop',
        child: ListView(padding: const EdgeInsets.all(AppTheme.spacingLg), children: [
          TextField(key: const ValueKey('shop_name'), controller: _name, decoration: const InputDecoration(labelText: 'Shop name')),
          const SizedBox(height: AppTheme.spacingLg),
          BusyButton(
            label: 'Submit for approval',
            busy: _busy,
            onPressed: () async {
              setState(() => _busy = true);
              try {
                await ref.read(apiProvider).call('registerMerchantFn', {'name': _name.text});
              } catch (e) {
                if (context.mounted) toast(context, errorText(e));
              } finally {
                if (mounted) setState(() => _busy = false);
              }
            },
          ),
        ]),
      );
}

class _AwaitingApproval extends StatelessWidget {
  const _AwaitingApproval();
  @override
  Widget build(BuildContext context) => PageShell(
        title: 'Awaiting approval',
        child: Padding(
          padding: const EdgeInsets.all(AppTheme.spacingLg),
          child: Column(children: [
            Text('Your shop is waiting for PalmPay approval (KYC). This page updates by itself once approved.', style: AppTheme.bodyMedium),
            TextButton(onPressed: FirebaseAuth.instance.signOut, child: const Text('Sign out')),
          ]),
        ),
      );
}

class _RegisterDevice extends ConsumerStatefulWidget {
  const _RegisterDevice();
  @override
  ConsumerState<_RegisterDevice> createState() => _RegisterDeviceState();
}

class _RegisterDeviceState extends ConsumerState<_RegisterDevice> {
  final _label = TextEditingController(text: 'Counter 1');
  bool _busy = false;

  Future<void> _register() async {
    setState(() => _busy = true);
    try {
      // The merchant claim is set at approval; refresh so the token carries it.
      await FirebaseAuth.instance.currentUser?.getIdToken(true);
      final signer = TerminalSigner(DeviceSecretStore());
      await signer.reset(); // fresh key per registration: a new terminal id starts its counter at 0
      final r = await ref.read(apiProvider).call('registerTerminalFn', {'public_key': await signer.publicKeyB64(), 'label': _label.text});
      await ref.read(prefsProvider).setString(_terminalIdKey, r['terminal_id'] as String);
      ref.invalidate(terminalControllerProvider);
    } catch (e) {
      if (mounted) toast(context, errorText(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PageShell(
        title: 'Register this device',
        child: ListView(padding: const EdgeInsets.all(AppTheme.spacingLg), children: [
          Text('This device gets its own signing key, kept in the phone\'s secure hardware. Offline payments are signed with it.', style: AppTheme.bodyMedium),
          const SizedBox(height: AppTheme.spacingLg),
          TextField(controller: _label, decoration: const InputDecoration(labelText: 'Terminal name')),
          const SizedBox(height: AppTheme.spacingLg),
          BusyButton(label: 'Register terminal', busy: _busy, onPressed: _register),
        ]),
      );
}
