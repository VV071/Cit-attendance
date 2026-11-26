// Same Firebase project as the attendance app (palm_app-att): attcit-52e7d.
// Emulator runs swap in the offline "demo-palmpay" project (see main.dart).
// The appIds are the web app ID used as a fallback, as in the attendance app;
// register real Android/iOS apps in the console before production.
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';

class DefaultFirebaseOptions {
  static FirebaseOptions get currentPlatform => FirebaseOptions(
        apiKey: 'AIzaSyDy62WRnWC4DvKH9fZtiQQDpBQBDxyIq5g',
        appId: '1:9708266649:web:12155f5a4436433e81c408',
        messagingSenderId: '9708266649',
        projectId: 'attcit-52e7d',
        storageBucket: 'attcit-52e7d.firebasestorage.app',
        authDomain: 'attcit-52e7d.firebaseapp.com',
        databaseURL: 'https://attcit-52e7d.firebaseio.com',
        iosBundleId: defaultTargetPlatform == TargetPlatform.iOS ? 'com.palmpay.palmpay' : null,
      );
}
