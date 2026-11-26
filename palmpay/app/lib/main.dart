import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'customer/customer_gate.dart';
import 'firebase_options.dart';
import 'shared/api.dart';
import 'shared/app_theme.dart';
import 'shared/capture_screen.dart';
import 'shared/providers.dart';
import 'terminal/merchant_gate.dart';

// Emulators by default; release builds for the real project pass
// --dart-define=USE_EMULATOR=false. EMULATOR_HOST: 10.0.2.2 = host machine
// from the Android emulator; use the PC's LAN IP for a physical phone.
const useEmulator = bool.fromEnvironment('USE_EMULATOR', defaultValue: true);
const emulatorHost = String.fromEnvironment('EMULATOR_HOST', defaultValue: '10.0.2.2');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final options = DefaultFirebaseOptions.currentPlatform;
  // A "demo-" project id can never reach a live backend, so emulator runs
  // cannot touch the attendance app's data.
  await Firebase.initializeApp(options: useEmulator ? options.copyWith(projectId: 'demo-palmpay') : options);
  final functions = FirebaseFunctions.instanceFor(region: 'asia-south1');
  if (useEmulator) {
    await FirebaseAuth.instance.useAuthEmulator(emulatorHost, 9199);
    FirebaseFirestore.instance.useFirestoreEmulator(emulatorHost, 8085);
    functions.useFunctionsEmulator(emulatorHost, 5011);
  }
  final prefs = await SharedPreferences.getInstance();
  runApp(ProviderScope(
    overrides: [
      prefsProvider.overrideWithValue(prefs),
      apiProvider.overrideWithValue(Api(functions)),
    ],
    child: const PalmPayApp(),
  ));
}

class PalmPayApp extends StatelessWidget {
  const PalmPayApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'PalmPay',
        debugShowCheckedModeBanner: false,
        theme: AppTheme.darkTheme,
        home: const ModeGate(),
        routes: {'/capture': (_) => const CaptureScreen()},
      );
}

/// A device is either a customer's phone or a shop terminal; chosen once.
class ModeGate extends ConsumerWidget {
  const ModeGate({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mode = ref.watch(modeProvider);
    if (mode == 'customer') return const CustomerGate();
    if (mode == 'terminal') return const MerchantGate();
    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(gradient: AppTheme.backgroundGradient),
        padding: const EdgeInsets.all(AppTheme.spacingXl),
        child: SafeArea(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Icon(Icons.back_hand_outlined, size: 72, color: AppTheme.accentCyan),
              const SizedBox(height: AppTheme.spacingMd),
              Text('PalmPay', style: AppTheme.displayLarge, textAlign: TextAlign.center),
              const SizedBox(height: AppTheme.spacingSm),
              Text('Pay with your palm, face to face.', style: AppTheme.bodyMedium, textAlign: TextAlign.center),
              const SizedBox(height: AppTheme.spacingXxl),
              ElevatedButton.icon(
                key: const ValueKey('mode_customer'),
                onPressed: () => ref.read(modeProvider.notifier).set('customer'),
                icon: const Icon(Icons.person_outline),
                label: const Text('I am a customer'),
              ),
              const SizedBox(height: AppTheme.spacingMd),
              OutlinedButton.icon(
                key: const ValueKey('mode_terminal'),
                onPressed: () => ref.read(modeProvider.notifier).set('terminal'),
                icon: const Icon(Icons.point_of_sale),
                label: const Text('Set up as a shop terminal'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
