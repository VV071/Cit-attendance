# PalmPay

Palm-biometric, face-to-face payments for India. One Flutter app runs in two modes:

- **Customer**: phone sign-in, palm enrolment (4 passes), PIN, wallet top-up via Razorpay (test mode), offline mode, alerts, data deletion.
- **Shop terminal**: merchant sign-in, device registration (Ed25519 key), charge by short ID plus palm (plus PIN above ₹500), offline payments with a signed queue, sync, settlement view.

The palm pipeline (MediaPipe ROI, quality and liveness gates, ONNX v5 256-d model, threshold 0.5508 @ FAR 0.1%) is copied unchanged from `../palm_app-att`.

```
palmpay/
  app/         Flutter app (Android + iOS)
    lib/palm/      capture + model pipeline (from palm_app-att, unchanged logic)
    lib/customer/  customer screens
    lib/terminal/  terminal screens, offline engine, encrypted store, signer
    lib/shared/    theme, capture screen, API, money helpers
  functions/   Cloud Functions (Node 20): ledger, match, PIN, Razorpay, offline settlement
  firestore.rules  firestore.indexes.json  firebase.json
```

## How the RBI offline rules are met

| Rule / problem | Implementation |
|---|---|
| ₹500 per offline transaction, ₹2,000 total until topped up online | `config/limits`. The terminal enforces the limits and the server re-checks them. The offline balance (escrow) is capped at ₹2,000 and only refilled by the customer online. |
| Explicit consent to enable offline | `enableOffline` requires the current `OFFLINE_CONSENT_VERSION`, and consent is recorded on the user. |
| Face to face only | Payments run only on registered merchant terminals. The customer app has no pay path. |
| Delayed alerts allowed | On settlement the server writes a `notifications` doc and sends an FCM push. |
| Where is the balance? | `enableOffline` moves real money wallet → `escrow_<uid>`. |
| Spending twice across terminals | The server issues per-terminal **slices** with Σ slices ≤ escrow (worst-case loss ₹0). `overcommit > 1` applies only to merchants with a recorded `risk_acceptance`. |
| Templates on terminals | Templates go only to shops the customer has already paid online, with offline consent. They're stored AES-256-GCM encrypted (key in Keystore/Keychain), purged after 7 days, and dropped at the next sync after consent is withdrawn or data is deleted. |
| 1:N impostor risk | The customer types the last 4 digits of their phone, giving a 1:1 match. If 4 digits are shared, the terminal asks for 6. |
| Above ₹500 | Online only, palm **plus** PIN (scrypt, 5 tries then a 30-minute lockout). |

## Run locally (emulators, no cloud account needed)

Prerequisites: Flutter 3.38+, Node 20+, Java 17+, Firebase CLI.

```powershell
cd palmpay\functions
npm install
npm test              # 49 ledger / payment / razorpay / offline / rules tests
npm run test:e2e      # 6 end-to-end tests through the Functions emulator
npm run serve         # emulators: auth 9199, firestore 8085, functions 5011, UI 4010
```

```powershell
cd palmpay\app
flutter test          # 88 tests (palm pipeline + offline core + terminal)
flutter run           # Android emulator reaches the PC at 10.0.2.2
flutter run --dart-define=EMULATOR_HOST=192.168.1.20   # physical phone: your PC's LAN IP
```

Dev helpers, run while the emulators are up:

```powershell
node seed/dev.js approve shop@example.com      # verify a shop's email and approve it
node seed/dev.js fund +919876543210 1000       # credit ₹1,000 without Razorpay
node seed/dev.js limits '{"overcommit":1.5}'
```

In the Auth emulator, phone OTP codes appear in the emulator UI at http://localhost:4010/auth.

## Going to a real Firebase project

`lib/firebase_options.dart` points at the attendance app's project, `attcit-52e7d`. Emulator builds swap in `demo-palmpay`, and `.firebaserc` stays on `demo-palmpay` so a bare deploy cannot reach the live project.

**Before deploying into the shared project:**
- `firebase deploy --only firestore` replaces the rules of the database it targets. PalmPay uses the `(default)` database and the attendance app uses the one named `default`. Check in the console that these are two different databases; never publish `palmpay/firestore.rules` over the attendance rules.
- Functions deploy under the `palmpay` codebase, so attendance functions are left alone. Check that no function names collide.
- Auth users are shared between the two apps.

1. Run commands with `--project attcit-52e7d` explicitly (region `asia-south1`, Blaze plan).
2. Register real Android and iOS apps in the console and update the `appId`s.
3. Razorpay test keys:
   - `firebase functions:secrets:set RAZORPAY_KEY_SECRET`
   - `firebase functions:secrets:set RAZORPAY_WEBHOOK_SECRET`
   - Put `RAZORPAY_KEY_ID=rzp_test_...` in `functions/.env.<id>`.
4. In the Razorpay dashboard, add the webhook `https://asia-south1-<id>.cloudfunctions.net/razorpayWebhook` for `payment.captured`.
5. `firebase deploy --only functions,firestore`
6. Build: `flutter build apk --release --dart-define=USE_EMULATOR=false`
7. Give your own account the admin claim (`seed/dev.js admin` against production with care), then approve shops with `approveMerchantFn`.

## iOS

The project includes the iOS runner: bundle id `com.palmpay.palmpay`, deployment target 13, and the camera usage string is set. iOS can't be built on Windows. On a Mac:

```bash
cd app && flutter pub get && cd ios && pod install && cd .. && flutter run
```

For FCM, add the APNs key in the Firebase console. The Razorpay iOS SDK needs no extra setup. Keychain stores the terminal key and the store key.

See [SECURITY.md](SECURITY.md) for the threat model and the go-live gaps, and [TEST_REPORT.md](TEST_REPORT.md) for results.
