import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../shared/api.dart';
import '../shared/app_theme.dart';
import '../shared/providers.dart';
import '../shared/widgets.dart';
import 'customer_home.dart';

class CustomerGate extends ConsumerWidget {
  const CustomerGate({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final auth = ref.watch(authProvider);
    return auth.when(
      loading: () => const Scaffold(body: Center(child: CircularProgressIndicator())),
      error: (e, _) => Scaffold(body: Center(child: Text(errorText(e)))),
      data: (user) {
        if (user == null) return const PhoneSignInScreen();
        if (user.phoneNumber == null) {
          return PageShell(
            title: 'PalmPay',
            child: Center(
              child: TextButton(onPressed: FirebaseAuth.instance.signOut, child: const Text('Customers sign in with a phone number. Sign out')),
            ),
          );
        }
        return _Bootstrap(uid: user.uid);
      },
    );
  }
}

/// Creates the user doc + wallet on first sign-in, registers for push alerts.
class _Bootstrap extends ConsumerStatefulWidget {
  final String uid;
  const _Bootstrap({required this.uid});
  @override
  ConsumerState<_Bootstrap> createState() => _BootstrapState();
}

class _BootstrapState extends ConsumerState<_Bootstrap> {
  late Future<void> _ready = _init();

  Future<void> _init() async {
    final api = ref.read(apiProvider);
    await api.call('ensureUserFn');
    try {
      await FirebaseMessaging.instance.requestPermission();
      final token = await FirebaseMessaging.instance.getToken();
      if (token != null) await api.call('registerFcmTokenFn', {'token': token});
    } catch (_) {
      // Push is optional: alerts always land in the in-app inbox too.
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
        future: _ready,
        builder: (context, snap) {
          if (snap.hasError) {
            return PageShell(
              title: 'PalmPay',
              child: Center(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Text(errorText(snap.error!), style: AppTheme.bodyMedium),
                  TextButton(onPressed: () => setState(() => _ready = _init()), child: const Text('Retry')),
                ]),
              ),
            );
          }
          if (snap.connectionState != ConnectionState.done) {
            return const Scaffold(body: Center(child: CircularProgressIndicator()));
          }
          return CustomerHome(uid: widget.uid);
        },
      );
}

class PhoneSignInScreen extends ConsumerStatefulWidget {
  const PhoneSignInScreen({super.key});
  @override
  ConsumerState<PhoneSignInScreen> createState() => _PhoneSignInScreenState();
}

class _PhoneSignInScreenState extends ConsumerState<PhoneSignInScreen> {
  final _phone = TextEditingController();
  final _code = TextEditingController();
  String? _verificationId;
  bool _busy = false;
  String? _error;

  Future<void> _sendCode() async {
    final digits = _phone.text.replaceAll(RegExp(r'\D'), '');
    if (digits.length != 10) return setState(() => _error = 'Enter a 10-digit mobile number');
    setState(() {
      _busy = true;
      _error = null;
    });
    await FirebaseAuth.instance.verifyPhoneNumber(
      phoneNumber: '+91$digits',
      verificationCompleted: (cred) => FirebaseAuth.instance.signInWithCredential(cred),
      verificationFailed: (e) => setState(() {
        _busy = false;
        _error = e.message;
      }),
      codeSent: (id, _) => setState(() {
        _busy = false;
        _verificationId = id;
      }),
      codeAutoRetrievalTimeout: (_) {},
    );
  }

  Future<void> _verify() async {
    setState(() => _busy = true);
    try {
      await FirebaseAuth.instance.signInWithCredential(
          PhoneAuthProvider.credential(verificationId: _verificationId!, smsCode: _code.text.trim()));
    } on FirebaseAuthException catch (e) {
      setState(() {
        _busy = false;
        _error = e.message;
      });
    }
  }

  @override
  Widget build(BuildContext context) => PageShell(
        title: 'Sign in',
        actions: [IconButton(onPressed: () => ref.read(modeProvider.notifier).set(null), icon: const Icon(Icons.swap_horiz))],
        child: Padding(
          padding: const EdgeInsets.all(AppTheme.spacingLg),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text('Your phone number is your PalmPay account. Its last 4 digits become your PalmPay ID at shops.',
                style: AppTheme.bodyMedium),
            const SizedBox(height: AppTheme.spacingLg),
            if (_verificationId == null) ...[
              TextField(
                key: const ValueKey('phone'),
                controller: _phone,
                keyboardType: TextInputType.phone,
                decoration: const InputDecoration(prefixText: '+91 ', labelText: 'Mobile number'),
              ),
              const SizedBox(height: AppTheme.spacingLg),
              BusyButton(label: 'Send code', busy: _busy, onPressed: _sendCode),
            ] else ...[
              TextField(
                key: const ValueKey('otp'),
                controller: _code,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: '6-digit code'),
              ),
              const SizedBox(height: AppTheme.spacingLg),
              BusyButton(label: 'Verify', busy: _busy, onPressed: _verify),
            ],
            if (_error != null) Padding(
              padding: const EdgeInsets.only(top: AppTheme.spacingMd),
              child: Text(_error!, style: AppTheme.bodySmall.copyWith(color: AppTheme.errorRed)),
            ),
          ]),
        ),
      );
}
