# PalmPay test report — 2026-11-26

All suites were run on Windows 11 with Flutter 3.44.7, Node 22 and the Firebase Emulator Suite (`demo-palmpay`).

| Suite | Command | Result |
|---|---|---|
| Backend: ledger, online payments, Razorpay, offline engine, Firestore rules, pure units | `cd functions && npm test` | **49 / 49 pass** |
| End-to-end through the Functions emulator (real callables, auth tokens, claims) | `npm run test:e2e` | **6 / 6 pass** |
| Flutter: copied palm pipeline (ROI, luma stride, preprocessing equivalence, hand detector, lighting spread, wire codec) | `cd app && flutter test` | **69 / 69 pass** |
| Flutter: offline core (engine, encrypted store, Ed25519 signer incl. RFC 8032 vector) and terminal (controller, keypad, widgets) | same run | **19 / 19 pass** |
| Static analysis | `flutter analyze` | 0 errors, 0 warnings (info lints only, mostly in the copied palm code) |

## What the backend tests prove
- **Money:**
  - Every transfer balances and the books sum to 0 after every test.
  - No overdraft, even with 50 concurrent spends.
  - Transfers are idempotent by id.
- **Online:**
  - ≤ ₹500 is approved on palm alone; > ₹500 needs palm + PIN.
  - Five wrong PINs lock the account, and the lock also holds under 12 parallel guesses.
  - Impostor palms and the wrong hand are declined, and an impostor never touches the PIN counter.
  - A replayed probe is declined.
  - Retries with the same key debit once, including concurrent retries.
  - Short-ID collisions force 6 digits.
- **Razorpay (mocked API):**
  - Checkout and webhook HMACs are verified.
  - Only captured payments are credited; authorized payments are captured first.
  - Forged signatures, someone else's order, and amount mismatches are rejected.
  - Checkout and webhook together credit only once.
  - A malformed webhook body is acknowledged without crediting.
- **Offline:**
  - Consent is required and escrow is capped at ₹2,000.
  - Slices go only to shops the customer has already paid at.
  - Signed records settle and an alert is sent.
  - Five terminals spending in parallel settle no more than escrow, with zero shortfall.
  - Forged, replayed, rolled-back, over-limit, out-of-window, wrong-palm and path-injection records are rejected or quarantined.
  - An online success whose response was lost is not charged again offline.
  - Records in flight when consent is withdrawn still settle, then escrow is released.
  - Escrow is also released after expiry + grace.
  - Overcommit applies only after the merchant accepts the risk, and the shortfall is bounded by Σ slices − escrow.
  - `has_more` keeps slices active while records are still queued.
- **Rules:**
  - Users read only their own data.
  - Secrets are unreadable even to their owner.
  - Clients can write nothing.

## Code review
A correctness review of `functions/src` found 10 issues.
- **Fixed with regression tests (9):**
  - a cached cold-start failure
  - concurrent same-key charges
  - the non-atomic PIN lockout
  - slice reissue with a queue over 500
  - re-onboarding after deletion
  - the deleteMyData race
  - a malformed webhook body
  - claim overwrite on merchant approval
  - sync timeout
- **Documented as a policy boundary (1):** records synced more than 72 h late (see SECURITY.md).

## Not verified here (needs your action)
1. **Android APK build and on-device run.** The build fails on this machine because **drive C: is full (≈0 GB free)**. Gradle and its daemon need several GB there. Free 10+ GB on C:, then run `cd app && flutter build apk --debug` (or `flutter run` with a phone attached). The Gradle setup uses the same AGP 8.11.1 / Gradle 8.14 as `palm_app-att`, which builds.
2. **Real palm capture.** It needs a physical Android phone; the camera does not work on emulators. Checklist:
   - enrol (4 passes, vary the light)
   - pay ₹100 online
   - pay ₹600 with PIN
   - turn on offline, sync the terminal, switch the terminal to flight mode, pay ₹200, reconnect, sync → the customer gets the "Offline payment settled" alert
3. **Razorpay test checkout UI.** It needs your Razorpay **test** keys (README → "Going to a real Firebase project").
4. **iOS build.** It needs a Mac with Xcode.
5. **Leftover build cache.** `F:\palmpay-build-cache` holds a partial Gradle download from the failed build attempt. Delete it to recover about 2.5 GB on F:.
