# PalmPay security notes

## Trust model
- **The server decides.** Clients never write Firestore: every rule denies writes, and all money moves go through `postTransfer()` in a Firestore transaction. That transaction checks the entries balance, uses integer paise, allows no overdraft except the Razorpay clearing account, and is idempotent on the transfer id.
- **Server-only data:** templates and PIN hashes live in `user_secrets` (unreadable even by the owner), along with slices, probe hashes, orders and payment receipts.
- **Identity:**
  - Customers use Firebase phone auth, and their uid and phone are taken from the token.
  - Merchants use email/password, must have a verified email, and need the `merchant` claim, which is set only by `approveMerchant`.
  - Terminals are identified by an Ed25519 public key registered by an approved merchant.

## Attacks considered (and tested in `functions/test`)

| Attack | Defence |
|---|---|
| Replay a captured probe online | SHA-256 of the packed probe stored in `probe_hashes` → `replayed-probe` |
| Retry or double-submit a charge | Idempotency key → same result, one debit |
| Guess a stranger's PIN | PIN is checked only **after** a palm match; 5 tries → 30-minute lockout |
| Lock a stranger's PIN by short-ID spam | Palm-first ordering: wrong palms never touch the PIN counter |
| Forge or edit an offline record | Ed25519 signature over the exact payload string |
| Replay an offline record | `offline_txns/{txn_id}` exists → `duplicate` (not charged) |
| Roll back the terminal counter | Strictly increasing `last_counter` per terminal |
| Overspend offline across terminals | Σ slices ≤ escrow; per-slice spend tracked server-side. A terminal with >500 queued records sends `has_more`, so its slices are not reissued until the queue drains |
| Terminal offline past slice expiry + 48 h grace | **Policy boundary.** Escrow is returned to the customer, and later records still settle from the wallet. If the wallet can't cover a record it is marked `settled_shortfall` and the merchant is not paid that part. "Zero loss" therefore holds only for terminals that sync within 72 h; the terminal UI shows last-sync time and unsynced totals |
| Parallel PIN guessing | PIN check and lockout counter run in one Firestore transaction |
| Online success with lost response, then offline retry | Offline record carries `online_key`; settled online → `already-paid-online` |
| Terminal fabricates an offline payment without the customer | Server re-runs the 1:1 match on the probe inside the record, and probe-hash uniqueness blocks exact reuse. **Residual risk:** a malicious terminal that recorded a genuine probe earlier could replay a slightly perturbed copy. This is bounded by the slice (≤ ₹1,000 per customer per terminal per day), and the customer gets an alert and can dispute. |
| Path injection via ids | All client-supplied ids are validated against `[A-Za-z0-9_-]` before they reach a doc path |
| Fake Razorpay credit | Checkout HMAC verified, payment fetched from Razorpay and must be `captured` for our order and amount; webhook HMAC over the raw body; credit idempotent per payment id; amount always from our own order doc |
| Read another user's balance or ledger | Rules: owner-only reads; ledger readable only by listed parties |
| Tamper with the terminal's offline store | AES-256-GCM; the key is in Keystore/Keychain, and a failed tag means the store refuses to load |

## Known limitations: what must be done before real money

1. **Regulatory.** Real funds need an RBI-authorised partner, either a PPI issuer or bank for the wallet or a Payment Aggregator for merchants, plus their KYC and AML obligations. Merchant approval here is a manual admin step standing in for KYC.
2. **Biometrics.**
   - Liveness is heuristic (motion, texture, moiré), **not** certified presentation-attack detection (ISO 30107-3). A printed or replayed palm image has not been tested against it.
   - The measured false-reject rate on a single subject was 42% (`palm_app-att/README.md`) with a thin 0.077 margin. Expect retries; the terminal allows 3 attempts.
3. **Withdrawals and refunds.** There is no payout path. Money can enter (Razorpay) and move to merchants, but merchant settlement to a bank and customer withdrawal need Razorpay Route/Payouts or the partner bank.
4. **Hardening switches to enable at deploy:**
   - Firebase **App Check** (`enforceAppCheck: true` in `src/index.js`, plus Play Integrity / App Attest).
   - Per-merchant rate limits on `chargeOnlineFn`.
   - Cloud Armor in front of the webhook if needed.
5. **Key attestation.** Terminal keys are software Ed25519 seeds kept in secure storage. Hardware-backed key attestation (Android Key Attestation, iOS App Attest) would prove the key never left the device.
6. **Independent security audit and penetration test.**
