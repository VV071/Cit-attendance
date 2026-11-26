# PalmPay — iOS Port Guide

Handoff doc for building out iOS support. Written for someone who has not seen
this codebase before. Read this before touching `ios/` — most of what looks
like it needs porting actually already works cross-platform; the real gaps are
narrower and listed in §4.

---

## 1. What this app is, right now

A single, live palm-biometric attendance app: students enroll their palm once,
then scan it daily to mark attendance. Verification is server-side, 1:1 (not a
gallery search) — the phone sends evidence (palm embedding, Wi-Fi scan, GPS,
device id) to a Cloud Function, which loads *that one student's* stored
templates, takes the best cosine among them, and returns a verdict. The phone
never decides.

Enrolment stores several templates per student (four capture passes under
deliberately varied lighting and pose), and the model is `palm_256_l2_fp32_v5`
with a rotation-aligned ROI crop — none of which is platform-specific, but see
`README.md` §3 before touching `preprocessing.dart` or `hand_detector.dart`:
the crop must reproduce the training spec exactly on every platform.

There is no on/off gate anymore and no separate data-collector module — both
existed at an earlier point in this project's history but have since been
removed. The scoped rollout is now year-based instead: new timetable/venue
work is gated on `sections/{id}.year == 3` (see `README.md` and
`STEP0_AUDIT.md` for the blast-radius details), and the palm-verified,
staff-opened, time-boxed session is the real presence anchor — Wi-Fi is a
supporting signal, not proof of room-level presence (see `README.md` §"What
Wi-Fi verification actually proves").

Manual marking by the session opener remains the backstop. Device binding
(`DeviceService`) **is enforced** — one registered handset per student, bound
on the first accepted mark, released only by staff. On iOS the id comes from
`identifierForVendor`, which **changes when the last app from that vendor is
uninstalled**; a reinstall therefore looks like a new handset and needs a staff
`releaseStudentDevice`. Worth deciding deliberately before an iOS pilot.

---

## 2. Tech stack

| Layer | Choice | iOS status |
|---|---|---|
| Framework | Flutter (Dart) | n/a |
| State | Riverpod | fine everywhere |
| On-device model | `onnxruntime` (loads `.onnx`) | ✅ has iOS FFI plugin |
| Camera | `camera` | ✅ `camera_avfoundation` backend |
| Hand/palm detection | `hand_detection` (MediaPipe-based) | ✅ declares iOS support, bundles its own `.tflite` models as package assets — no manual asset wiring needed |
| Image decode/crop | `image` (pure Dart) | ✅ platform-agnostic |
| Auth/DB/Functions | Firebase (`firebase_core`, `firebase_auth`, `cloud_firestore`, `cloud_functions`) | ✅ all have iOS SDKs — needs an iOS app **registered** in the Firebase project (see §4.1). No `firebase_storage` dependency — nothing uploads raw images. |
| Local persistence | `shared_preferences`, `connectivity_plus` | ✅ fine |
| Wi-Fi fingerprint | `wifi_scan` | ⚠️ **iOS returns "unsupported" — see §4.2, this is the one real architectural gap** |
| GPS | `geolocator` | ✅ fine, but Info.plist needs a usage string (missing, see §4.3) |
| Device id | `device_info_plus` (used directly in `DeviceService`) | ✅ already has an iOS branch (`identifierForVendor`) |
| Permissions | `permission_handler` | ✅ has iOS plugin |
| Haptics | `vibration` | ✅ has iOS plugin |
| 3D hand model | `model_viewer_plus` | ✅ WebView-backed, works both platforms |
| Fonts/animation | `google_fonts`, `flutter_animate` | ✅ pure Dart |

**Bottom line: the vast majority of this app is already cross-platform Flutter
code with no `Platform.isAndroid` branches.** This is not a rewrite. It's:
register an iOS app in Firebase, fill in the iOS `FirebaseOptions`, add an
Info.plist key, and deal with one real platform gap (Wi-Fi scanning).

---

## 3. Where platform-specific code actually exists

Grep for `Platform.isAndroid` / `Platform.isIOS` / `TargetPlatform` across
`lib/` — there are only two call sites in the whole app:

1. **[`lib/firebase_options.dart`](lib/firebase_options.dart)** — Firebase
   config, branches on platform to pick Android vs iOS credentials. The iOS
   branch currently exists but is a **placeholder**: it reuses the Android
   app's `appId`/`apiKey` as a fallback, which is wrong for a real build (see
   §4.1).

2. **[`lib/services/device_service.dart`](lib/services/device_service.dart)**
   — stable per-install device id for device binding. Already has a working
   iOS branch (`identifierForVendor`). No work needed here.

Everything else — screens, capture controllers, session/roster/timetable
services, Firestore rules, Cloud Functions — is platform-agnostic Dart/JS and
needs zero changes to run on iOS.

---

## 4. What actually needs doing

### 4.1 Firebase project — register a real iOS app

`lib/firebase_options.dart` currently has this comment on the iOS section:

> NOTE: The Android and iOS app IDs below use the web app ID as a fallback.
> For production, register dedicated Android/iOS apps in Firebase Console and
> update the appId values with the platform-specific ones.

That's still true. In the Firebase console for project **`attcit-52e7d`**
(Firestore region `asia-south1` — must not change, README §6):

1. Add an iOS app, bundle id matching whatever `ios/Runner.xcodeproj` is set
   to (check `PRODUCT_BUNDLE_IDENTIFIER`; the Android side uses
   `com.palmpay.palmPayEnroll`, so probably match that — the placeholder
   `iosBundleId` in `firebase_options.dart` already assumes this value).
2. Download the generated `GoogleService-Info.plist`, drop it into
   `ios/Runner/`, and add it to the Xcode project (Runner target → Build
   Phases, or just drag it into Xcode — CocoaPods/Flutter picks it up
   automatically once it's a Runner resource).
3. Update the `ios` `FirebaseOptions` block in `firebase_options.dart` with
   the real `apiKey`/`appId` from that new registration (or regenerate the
   whole file via `flutterfire configure` — see §6).

### 4.2 Wi-Fi fingerprint — the one real architectural gap

`WifiScanService` wraps the `wifi_scan` package, which is how attendance
confirms a student is physically near a fingerprinted classroom AP (a
supporting signal, not proof of room-level presence — see README §"What
Wi-Fi verification actually proves"). **On iOS this package returns
`unsupported` outright** — Apple does not allow apps to enumerate nearby
Wi-Fi access points/BSSIDs without a special entitlement Apple grants only to
specific enterprise use cases (MDM, network config apps). There is no
drop-in replacement package that gets around this; it's an OS-level
restriction, not a library gap.

The app's code already anticipates this — `WifiScanFailure.unsupported` is a
defined case, and the flow degrades rather than crashing. But
architecturally, **the Wi-Fi presence layer will simply never work on iOS**,
only GPS (coarse campus check), the staff-opened session window, and (once
enforced) device binding will apply. Decide (with whoever owns the attendance
spec) whether that's acceptable for an iOS pilot, or whether the server-side
verdict logic (`submitAttendance` in `functions/index.js`) needs a policy
change for iOS clients (e.g., weight GPS + device binding more heavily when
`wifi_scan: []` arrives from an iOS device). This is a product decision, not
just an engineering one — flag it before writing iOS-specific server logic.

### 4.3 `Info.plist` — missing permission string

Currently only has `NSCameraUsageDescription`. Missing, and required or the
app will silently fail/crash the moment the corresponding API is called:

- **`NSLocationWhenInUseUsageDescription`** — required by `geolocator`
  (`LocationService`, used for the GPS presence check). Without this key,
  calling `Geolocator.getCurrentPosition()` throws instead of showing the OS
  permission dialog.
- Nothing else is currently needed — no photo library, no microphone (camera
  is opened with `enableAudio: false`), no local network usage string is
  needed by `wifi_scan` since iOS returns unsupported before touching the
  network layer.

Add the key to `ios/Runner/Info.plist` alongside the existing camera key.

### 4.4 The project has never been built for iOS, at all

There's no `Podfile` / `Podfile.lock` under `ios/` — this repo was developed
on Windows, which cannot build or run iOS targets at all (Xcode is
macOS-only). The `ios/` folder is the stock Flutter-generated scaffold and
has never been through `flutter build ios` or `pod install`. Expect
first-build friction: CocoaPods will need to resolve and vendor all the
plugin pods for the first time, and native build issues (deployment target
conflicts between pods, codesigning setup, etc.) are likely on the first
attempt. This is normal for a first iOS build, not a sign anything above is
wrong.

Current `IPHONEOS_DEPLOYMENT_TARGET` in the Xcode project is **13.0** — check
whether `onnxruntime`/`hand_detection`/`camera`'s current iOS pod versions
still support that or need it bumped (14.0+ is a safer bet for 2025/2026-era
plugin releases).

---

## 5. Suggested order of work

1. **Get a bare `flutter run` iOS build green first**, before touching any
   Firebase config — comment out/stub Firebase init if needed just to prove
   the Dart/native build pipeline works and CocoaPods resolves. This isolates
   "iOS build problems" from "Firebase config problems."
2. Add the `NSLocationWhenInUseUsageDescription` Info.plist key (§4.3).
3. Register the iOS app in Firebase and fill in the real `ios`
   `FirebaseOptions` (§4.1).
4. Run enrollment + attendance end-to-end on a real iPhone: sign in → enroll
   palm → wait for/open a session → mark attendance → confirm the advisor
   sees it. This exercises camera, MediaPipe hand detection, ONNX inference,
   Firestore/Cloud Functions — i.e., almost the entire native surface of the
   app — while confirming GPS and session-window presence work even with
   `wifi_scan: []` coming back on iOS.
5. Only then tackle the Wi-Fi presence-signal product decision (§4.2) with
   whoever owns the attendance spec.

Consider using `flutterfire configure` (the FlutterFire CLI) once the
Firebase project has an iOS app registered — it regenerates
`firebase_options.dart` automatically for all configured platforms in one
shot, instead of hand-editing the `FirebaseOptions` block.

---

## 6. Reference: key files to know

```
lib/
  firebase_options.dart             Firebase config (needs iOS fix, §4.1)
  services/
    wifi_scan_service.dart          Wi-Fi presence signal (iOS: unsupported, §4.2)
    location_service.dart           GPS presence signal (needs Info.plist key, §4.3)
    device_service.dart             per-device id (iOS already works)
    hand_detector.dart              MediaPipe wrapper (cross-platform)
    preprocessing.dart              camera frame → model tensor (cross-platform)
    palm_model_service.dart         ONNX inference (cross-platform)
    session_service.dart            staff-opened, time-boxed attendance window
    attendance_service.dart         submits evidence to submitAttendance()
    timetable_service.dart          year-gated venue/timetable resolution
    capture_controller.dart         the capture loop (quality → hand → liveness → embed)
    quality_gate.dart               per-frame gates; reads the luma plane
    liveness_detector.dart          motion / texture / moiré / embedding variance
    luma_view.dart                  stride-aware luma access — the reason the
                                    above work on padded-row devices

ios/
  Runner/Info.plist                 needs NSLocationWhenInUseUsageDescription (§4.3)
  Runner.xcodeproj/...               deployment target 13.0, may need bumping (§4.4)
```

Also worth reading before starting: [`README.md`](README.md) (architecture,
scope, and what Wi-Fi verification actually proves) and
[`STEP0_AUDIT.md`](STEP0_AUDIT.md) (live-project audit behind the year-gated
rollout — useful context for why some code paths are conditional on
`section.year == 3`, though it isn't iOS-specific).
