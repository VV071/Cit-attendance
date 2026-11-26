// Demo options for the local Firebase Emulator Suite (project "demo-palmpay").
// For the real project run `flutterfire configure --project=<id>` — it
// overwrites this file — and build with --dart-define=USE_EMULATOR=false.
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';

class DefaultFirebaseOptions {
  static FirebaseOptions get currentPlatform => defaultTargetPlatform == TargetPlatform.iOS
      ? const FirebaseOptions(
          apiKey: 'demo-api-key',
          appId: '1:000000000000:ios:0000000000000000',
          messagingSenderId: '000000000000',
          projectId: 'demo-palmpay',
          iosBundleId: 'com.palmpay.palmpay',
        )
      : const FirebaseOptions(
          apiKey: 'demo-api-key',
          appId: '1:000000000000:android:0000000000000000',
          messagingSenderId: '000000000000',
          projectId: 'demo-palmpay',
        );
}
