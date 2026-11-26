# PalmPay — Web App Sync Reference

> **⚠️ Scoped build.** Model `palm_256_l2_fp32_v5`, threshold **`0.5508`**
> (FAR-0.1% on 98 held-out identities). The palm layer is **not** a standalone
> gate — it is one layer alongside the Wi-Fi check and the staff-opened,
> palm-verified session window, with manual marking as the backstop. False
> REJECTS are the dominant failure mode (see `issue.md`). Device binding **is
> enforced** — one registered handset per student, bound on first accepted
> mark, released only by staff — so a client MUST send a stable `device_id` or
> every submission is rejected `device_not_bound`. Don't present this as
> production-grade security.
>
> **Changed since the v4 revision of this doc — action required if you read
> these fields:**
> - `model_version` is now **`palm_256_l2_fp32_v5`**; pre-v5 templates are
>   incomparable and rejected with `model_version_mismatch`.
> - `palm_threshold_used` is now **`0.5508`** (was `0.70`, `0.5084`).
> - **`students/*` now stores an `embeddings[]` ARRAY** (multi-template
>   enrolment). The legacy single `embedding` still exists as the average and
>   still verifies, but "is this student enrolled?" must check both — see §3.
> - **The `config/pilot.sections` allowlist is GONE.** `section_not_in_pilot`
>   no longer exists; a student with no assigned section is rejected
>   `section_not_assigned`. `config/pilot` is dead data.
> - **`requestNonce` is no longer required.** The client generates an
>   `idempotency_key` locally. The nonce path still works, unchanged.
> - New packed wire format (`embedding_packed`, `wifi_packed`) alongside the
>   plain-JSON fields, which keep working.
> - Rejected submissions write `attendance` rows too. Filtering on
>   `status == "present"` is essential — see §3.

What your web app needs to read the same Firebase project as the mobile app
and stay consistent with it. Everything here reflects what is **actually
deployed right now**, not just the design intent — several items below were
real bugs found and fixed in the mobile app; if your web app writes any of
these same fields, it can hit the identical bugs.

---

## 1. Project basics

| | |
|---|---|
| Firebase project | `attcit-52e7d` |
| Firestore database ID | **`default`** — not the usual `(default)`. See §5. |
| Region (Firestore + Functions) | `asia-south1` |
| Auth | Firebase Auth, email/password, **`@citchennai.net` only**, **must be email-verified** |

If you use the Firebase JS SDK, be explicit about both of these — most
snippets you'll find assume the defaults, which are wrong for this project:

```js
import { initializeApp } from "firebase/app";
import { getFirestore } from "firebase/firestore";
import { getFunctions } from "firebase/functions";

const app = initializeApp({ /* config from Firebase Console */ });
const db = getFirestore(app, "default");           // <-- name it explicitly
const functions = getFunctions(app, "asia-south1"); // <-- region matters for callables
```

---

## 2. Auth requirements

- Only `@citchennai.net` addresses can sign in or read/write anything — enforced
  in `firestore.rules` (`isAllowedDomain()`), not just client-side, so this
  applies to your web app too regardless of what it does client-side.
- The account's email must be verified (`request.auth.token.email_verified ==
  true` in the security rules). A freshly-created account is NOT verified —
  see `assignStudent` in §4 for how the mobile app handles that.
- **Role = presence of a `staff/{uid}` document**, not a custom claim. Fields:
  `role` (`"advisor"` | `"admin"`), `sections` (array), `section` (convenience:
  `sections[0]`), `classroom_id`, `name`, `staff_id`, `department`.
  - `advisor`: can open/close sessions and add students **for their own
    `sections`** only.
  - `admin`: same, plus can write `classrooms/*` (Wi-Fi fingerprints) and call
    `assignStudent`/`listSectionRoster` for **any** section.
  - Students have no `staff/{uid}` doc at all.
  - **`staff/*` cannot be created or edited by any client** (mobile or web) —
    only via the Admin SDK (the seed script, or a backend you write). If your
    web app needs to provision staff, do it server-side with a service
    account, the same way `functions/seed/seed.js` does.

---

## 3. Firestore schema — as actually deployed

### `students/{student_id}`

One document per student. `student_id` = **uppercase local-part of the email**
(`23csea001@citchennai.net` → `23CSEA001`) — compute it the same way if you
need to derive the doc ID from an email.

```json
{
  "student_id": "23CSEA001",
  "department": "CSE",                 // optional
  "year": "2",                         // optional, currently unused by the app
  "section": "CSE-A",                  // set by assignStudent / seed script
  "assigned_classroom": "C302",        // optional, set the same way
  "hand_side": "left",                 // "left" | "right"
  "embeddings": [                      // MULTI-TEMPLATE — the primary field
    { "vec": [ /* 256 floats */ ],
      "hand_side": "left",
      "model_version": "palm_256_l2_fp32_v5",
      "enroll_luma_mean": 84.2,        // lighting this template was captured under
      "enroll_luma_std": 3.1,
      "captured_at": "2026-08-28T...",
      "source": "enrollment" }         // "enrollment" | "adaptive"
  ],
  "embedding_count": 4,
  "template_spread_ok": true,          // false = templates share one lighting
  "embedding": [ /* 256 floats */ ],   // LEGACY: average of the above
  "enroll_illumination": { "luma_mean": 84.2, "luma_std": 3.1, ... },
  "enroll_pose": { "pose_ratio_mean": 0.71, "tilt_deg_mean": 4.2, ... },
  "model_version": "palm_256_l2_fp32_v5",
  "consent": true,
  "consent_at": "2026-07-27T11:59:48.278769",
  "bound_device_id": "abc123...",      // ENFORCED: set on first successful
                                       // mark (or by claimStudentDevice at
                                       // sign-in); cleared only by
                                       // releaseStudentDevice (staff).
  "device_bound_at": "2026-07-27T12:00:00.000Z",
  "created_at": "2026-07-27T06:27:44.872Z",
  "updated_at": "2026-07-27T12:00:11.059118",
  "roster_email": "23csea001@citchennai.net",   // set by assignStudent
  "roster_assigned_by": "<staff uid>",
  "roster_assigned_at": <Firestore Timestamp>
}
```

- **A doc can exist with NO palm yet** — an advisor adding a student via the
  roster screen creates a doc with only `student_id`/`section`/roster_*
  fields. **Check `embeddings` for at least one valid entry, OR
  `embedding.length === 256`** to know whether a student is actually enrolled
  — not just "does the doc exist". Checking only the legacy field will report
  new multi-template enrolments as unenrolled.
- **Verification takes `max(cosine(probe, templateᵢ))`** over every template
  that matches the deployed `model_version` *and* the submitted `hand_side`.
  Templates failing either filter are skipped, not scored. The record reports
  `template_count` and `matched_template_index` so a low score is diagnosable:
  ~0.45 against **one** template usually means the enrolment never fully
  reached the server; the same score against four is a real condition gap.
- **Erasure must remove BOTH shapes.** `firestore.rules`
  (`isBiometricErasure`) requires that neither `embedding` nor `embeddings`
  survives a delete write — a partial erasure is rejected outright, and would
  leave a still-verifiable biometric on the server.
- **Field-level write permissions** (mobile client can only touch some
  fields): `embedding`, `embeddings`, `embedding_count`,
  `template_spread_ok`, `enroll_illumination`, `enroll_pose`, `hand_side`,
  `model_version`, `consent`, `consent_at`, `updated_at`, and `created_at`
  (only on create/first-touch) are student-writable. `section`, `assigned_classroom`, `department`, `year`,
  `student_id`, `bound_device_id` are **admin/Cloud-Function only** — a
  student can never change which section or classroom they're validated
  against. If your web app writes to `students/*` as a staff user, you're
  bypassing this restriction legitimately (staff have full write); just don't
  build a *student-facing* web flow that tries to set these fields as the
  student — the rules will reject it.
- **Timestamp fields here are ISO8601 STRINGS, not Firestore Timestamps** —
  `created_at`, `updated_at`, `consent_at`, `device_bound_at` are all plain
  strings (e.g. `"2026-07-27T12:00:11.059118"`). **This is load-bearing, not
  cosmetic**: `firestore.rules` has a hard check (`created_at is string`) on
  every student write, and writing any of these as a Firestore `Timestamp`
  object instead will **permanently block all future writes to that
  document** (this exact bug happened in production — the advisor's roster
  tool created a doc with a `Timestamp`, and the student's own enrollment
  write was rejected forever after). **If your web app ever writes to
  `students/*`, use ISO strings for these four fields, always.**

### `classrooms/{classroom_id}`

Read-only to any signed-in client; write requires `role: "admin"`.

```json
{
  "classroom_id": "C302",
  "building": "C Block", "room": "C302", "floor": 3,
  "latitude": 13.083652, "longitude": 80.270843,   // OPTIONAL — see below
  "campus_radius_m": 300,
  "wifi_fingerprint": [
    { "bssid": "aa:bb:cc:dd:ee:ff", "ssid": "CIT-Wifi", "typical_rssi": -52 }
  ],
  "min_bssid_matches": 2,
  "boundary_db": 12,                   // learned per venue, clamped [8, 18]
  "boundary_deltas": [ 3.1, 4.8 ],     // recent dB deltas, palm-accepted marks only
  "boundary_samples": 137,             // COUNT of deltas folded in, not the array
  "boundary_raw_p95": 11.4,            // unclamped p95 — what the flag is judged on
  "wifi_indiscriminate": false,        // true = Wi-Fi cannot separate this room
  "created_at": "2026-07-27T...", "updated_at": "2026-07-27T..."
}
```

- `latitude`/`longitude` are optional. **If absent, the server skips the GPS
  check entirely** for that room — Wi-Fi fingerprint is the real presence
  gate, GPS is only ever a coarse "on campus" sanity check. Don't invent
  coordinates; a wrong guess rejects every student in that room with
  `gps_out_of_campus`.
- `wifi_fingerprint` starts as `[]` and is populated by an admin physically
  standing in the room using the mobile app's capture screen. Until it has
  **at least `min_bssid_matches` (default 2) entries**, every attendance
  submission for that room returns `classroom_not_configured`.
- `boundary_db` / `boundary_deltas` / `wifi_indiscriminate` are written by
  `submitAttendance` (see §4, self-calibrating boundary). `boundary_db` starts
  at 12 and is recomputed as the 95th percentile of the last 200 deltas from
  attempts already accepted on palm, once 100 have accumulated, clamped to
  [8, 18]. A venue reaching 18 gets `wifi_indiscriminate: true` — its in-room
  spread is as large as the gap to its neighbours. **Don't treat that flag as
  a reason to reject**; the mobile app surfaces it as a caveat and keeps
  running on the default boundary.
- Same timestamp caveat as students: `created_at`/`updated_at` are ISO
  strings, not Timestamps.

### `attendance_sessions/{session_id}`

```json
{
  "classroom_id": "C302",
  "section": "CSE-A",
  "advisor_id": "<staff uid>",
  "opened_at": <Firestore Timestamp>,
  "closes_at": <Firestore Timestamp>,
  "status": "open",                    // "open" | "closed"
  "period_no": 3,                      // year-3 timetable sessions
  "date": "2026-09-08",
  "anchor_scan": [                     // the opener's OWN scan, taken in the room
    { "bssid": "aa:bb:cc:dd:ee:ff", "rssi": -41 }
  ],
  "anchor_taken_at": <Firestore Timestamp>
}
```

- **These ARE real Firestore Timestamps** (`opened_at`, `closes_at`) — unlike
  `students`/`classrooms`. This is an intentional asymmetry in the current
  schema, not an oversight to "fix" — just be aware the convention differs by
  collection. Read them with `.toDate()` in your web SDK, not string parsing.
- **Two creation paths.** Years 1/2/4: created directly by advisor/admin
  clients — rules require `advisor_id == request.auth.uid` on create, and only
  the same advisor can update/close it. Year 3: created by the `openSession`
  Cloud Function after it checks period authorisation, the opener's own palm,
  and venue resolution (§4).
- **`anchor_scan`, when present, REPLACES the venue fingerprint** for that
  session's Wi-Fi check — the opener was standing in the room minutes earlier,
  so their reading self-corrects for AP changes and interference a fingerprint
  captured weeks ago does not track. No anchor → the stored fingerprint is used
  exactly as before.
- Any signed-in user (student or staff) can **read** sessions — the mobile app
  uses this to find "is there an open session for my section right now."

### `attendance/{attendance_id}`

**Written ONLY by the `submitAttendance` Cloud Function** (Admin SDK — bypasses
rules). No client, including your web app, can create/delete these directly;
`firestore.rules` denies it outright. Staff can `update` (manual marking only
— see below).

```json
{
  "session_id": "XZZ6KBSEFtHtEB3Tu05h",
  "student_id": "23CSEA001",
  "classroom_id": "C302",
  "status": "present",
  "decision_reason": "ok",
  "palm_score": 0.847,
  "palm_threshold_used": 0.5508,
  "template_count": 4,                 // templates the probe was scored against
  "matched_template_index": 2,         // which one won
  "model_version": "palm_256_l2_fp32_v5",
  "probe_embedding_hash": "sha256 hex, for replay detection",
  "wifi_matched_bssids": ["aa:bb:cc:dd:ee:ff", "..."],
  "wifi_match_count": 2,
  "wifi_source": "anchor",             // "anchor" | "fingerprint"
  "wifi_dominant_delta_db": 4.1,
  "gps_lat": 13.08, "gps_lng": 80.27, "gps_accuracy_m": 12.4,
  "gps_campus_distance_m": 42.1,
  "is_mock_location": false,
  "device_id": "abc123...",
  "submitted_by_uid": "<student's auth uid>",
  "server_timestamp": <Firestore Timestamp>,
  "client_timestamp": "2026-07-27T12:00:00.000Z",  // ISO string, audit-only, never trust for logic

  // --- DIAGNOSTIC ONLY. Never influences a verdict. ---
  "probe_luma_mean": 84.5, "probe_luma_std": 2.9, "probe_blowout_mean": 0.004,
  "enroll_luma_mean": 84.2, "probe_vs_enroll_luma_delta": 0.3,
  "probe_pose_ratio": 0.71, "probe_tilt_deg": 6.2, "probe_size": 0.19,
  "probe_vs_enroll_pose_ratio_delta": 0.01,
  "probe_vs_enroll_tilt_delta": 2.0,
  "probe_vs_enroll_size_delta": -0.01,
  "capture_frames_analysed": 61, "capture_frames_accepted": 8,
  "capture_accept_rate": 0.131,
  "capture_dominant_blocker": "quality_gate:tooBright",
  "capture_gate_exits": { "accepted": 8, "no_hand": 12, "...": 0 }
}
```

- **`status` values**: `"present"` | `"rejected"` | `"absent"` | `"od"` |
  `"other"`. The last three come from advisor **manual marking** (a separate
  write path, see below), not from `submitAttendance`.
- **`decision_reason` enum**: `ok`, `outside_session`, `during_break`,
  `wifi_mismatch`, `wifi_dominant_ap_missing`, `palm_below_threshold`,
  `hand_side_mismatch`, `device_not_bound`, `duplicate`, `replayed_capture`,
  `gps_out_of_campus`, `classroom_not_configured`, `venue_not_resolved`,
  `schedule_not_configured`, `not_enrolled`, `invalid_nonce`, `bad_embedding`,
  `model_version_mismatch`, `section_not_assigned`. For manual marks it's
  `manual_absent` / `manual_od` / `manual_other`.
  **`section_not_in_pilot` is retired** — the allowlist no longer exists.
- **The diagnostic block is safe to ignore, and worth reading.**
  `template_count` next to `palm_score` distinguishes "the enrolment never
  landed" from "a real condition gap"; the illumination/pose deltas make
  "do low scores track lighting or angle?" a query rather than a manual
  experiment; and `capture_dominant_blocker` names the gate that rejected the
  most frames, which is the entire content of "it doesn't detect on my phone".
  Note `probe_vs_enroll_tilt_delta` is a **control** — the v5 crop cancels
  in-plane rotation, so a correlation there is a bug, not a nuisance factor.
- **⚠️ Multiple documents can exist for the same `(session_id, student_id)`
  pair.** Every submission attempt writes its own record — a student who fails
  once (bad Wi-Fi, palm mismatch, etc.) and retries successfully will have
  **two** attendance docs for that session: one `rejected`, one `present`.
  **Only a `status == "present"` document counts as "this student attended
  this session."** If your web app renders a "who's present" list, filter on
  `status == "present"` — don't just count docs per student, and don't assume
  the newest doc per student is authoritative without checking its status.
  (This was a real bug fixed just now: the duplicate-guard used to block on
  *any* prior record regardless of outcome, which meant one bad Wi-Fi read on
  attempt 1 permanently locked the student out of that session. Now it only
  blocks when a prior `present` record already exists.)
- Manual marking (`absent`/`od`/`other`) is a plain client `update()` by a
  staff user — rules allow any staff `update` on `attendance` (they cannot
  `create`/`delete`). There's nothing stopping a manual mark from being
  applied even after a `present` record exists; if your web app adds manual
  marking, decide deliberately whether that should be allowed to override an
  automated `present`.

### `staff/{uid}`

Doc ID = Firebase Auth UID (not derived from email). Only readable by the
staff member themself (`get` where `uid == request.auth.uid`); no client can
`list` all staff or write to this collection at all. Provision via
`functions/seed/seed.js` or your own Admin-SDK script — see §4.

`role` is one of `advisor` | `coordinator` | `hod` | `admin`. A staff member
who opens year-3 periods also carries a `palm` sub-map holding their own
templates in the **same shape as `students/*`** (`embeddings[]` + legacy
`embedding`, `hand_side`, `model_version`) and is scored through the identical
`max(cosine)` path. Written by the `enrollStaffPalm` callable, never by a
client directly.

### Year-3 timetable collections

`sections/{id}` (carries the `year` that gates the whole feature),
`schedule_templates/{year}` (periods + breaks), `timetable/{sectionId}/entries/{entryId}`,
`venue_overrides/{id}`, `staff_substitutions/{id}`, `od_assignments/{id}`,
`day_plans/{planId}`. All staff-written through callables (§4); read access is
in `firestore.rules`. If your client only deals with years 1/2/4 you can ignore
all of these — nothing outside `sections/{id}.year == 3` enters those paths.

### `nonces/{nonce}`, `mail/{id}`

Both entirely denied to every client (`allow read, write: if false`) — these
are Cloud-Function-internal (replay-protection tokens, and the outbound email
queue for the "Trigger Email from Firestore" extension). Your web app has no
reason to touch either; don't try.

---

## 4. Cloud Functions (callable, region `asia-south1`)

All are `onCall` functions — call them with the Firebase Functions SDK's
`httpsCallable`, not raw HTTP, unless you have a specific reason not to (the
callable protocol handles auth token propagation for you).

| Function | Who can call | Purpose |
|---|---|---|
| `requestNonce()` | any signed-in verified student | **LEGACY, no longer required.** Issues a single-use, 2-minute token. Still works; the live client uses a locally generated `idempotency_key` instead. |
| `submitAttendance(data)` | any signed-in verified student | Runs all server-side checks (§6 in README) and writes the `attendance` record. See request/response shape below. |
| `assignStudent(data)` | staff only | Adds a student to a section: creates their Auth account if needed, writes `section`/`assigned_classroom` to `students/{id}`, queues a setup/verification email. `{ student_email, section, assigned_classroom? }` → `{ student_id, section, assigned_classroom, account_created, email_verified, email_sent }`. Advisors are restricted to their own `sections`; admins can target any section. |
| `listSectionRoster(data)` | staff only | `{ section }` → `{ section, count, roster: [{ student_id, email, section, assigned_classroom, enrolled, account_exists, email_verified }] }`. Cross-references Auth's live `emailVerified` (which a client can't read directly for another user). |
| `claimStudentDevice(data)` | student | Trust-on-first-use device binding at sign-in. Refuses a second handset and explains, rather than letting the student find out at a classroom door. |
| `releaseStudentDevice(data)` | staff (own section) | Clears a student's binding so a replaced/lost phone is not a permanent lockout. Stamped with who did it. |
| `openSession(data)` | authorised staff, **year 3 only** | Period authorisation → staff palm (`max()` over `staff/{uid}.palm` templates) → venue resolution → creates the session, storing the caller's own Wi-Fi scan as `anchor_scan`. `{ section_id, period_no, embedding_packed \| probe_embedding, hand_side, wifi_packed \| wifi_scan, date? }`. |
| `enrollStaffPalm(data)` | staff | Writes the caller's own palm templates to `staff/{uid}.palm`. |
| `getDayPlan(data)` | staff / student | Resolved timetable for a section on a date, including overrides and substitutions. |
| `assignAdvisor` / `listAdvisors` | coordinator / HOD | Section-to-advisor management. |
| `setTimetableEntry`, `setScheduleTemplate`, `setVenueOverride`, `setStaffSubstitution`, `setODAssignment` | staff with section authority | Timetable/venue/substitution/OD writes. Year-3 scoped. |

**`submitAttendance` request** (what the mobile app sends — mirror this shape
if your web app ever needs to simulate/replay a submission, though normally
only the student's own phone would call this):

```json
{
  "session_id": "...",
  "idempotency_key": "<UUIDv4, generated client-side>",
  "embedding_packed": "<base64: 4B float32 LE scale + 256 int8>",
  "hand_side": "left",
  "wifi_packed": "<base64: top-8 APs, 6B BSSID + 1B signed RSSI each>",
  "gps": { "lat": 13.08, "lng": 80.27, "accuracy_m": 12.4 },
  "is_mock_location": false,
  "device_id": "...",
  "client_timestamp": "2026-07-27T12:00:00.000Z",
  "illumination": { "luma_mean": 84.5, "...": 0 },   // optional, diagnostic
  "pose": { "pose_ratio_mean": 0.71, "...": 0 },      // optional, diagnostic
  "capture_gates": { "frames_analysed": 61, "accepted": 8, "exits": {} }
}
```

**The legacy plain-JSON fields still work**, unchanged, so you do not have to
implement the packed codec: send `nonce` (from `requestNonce`),
`probe_embedding` as 256 plain floats, and `wifi_scan` as
`[{ bssid, rssi }]`. Packing is ~0.5 KB versus ~2.5 KB; int8 was adopted only
after measuring round-trip cosine against every stored embedding (min 0.999961
against a `> 0.999` bar). See `functions/wire_codec.js` for the exact layout.

**Replay protection.** `idempotency_key` + the *same* payload is a safe retry
(returns the original verdict, does not rescore); the same key with a
*different* payload is refused. Separately, a captured probe replayed into
another session is caught by `probe_embedding_hash` and rejected
`replayed_capture`.

**Response** (a subset of what gets written to the `attendance` doc, see §3):
`{ status, decision_reason, attendance_id, palm_score, palm_threshold_used,
wifi_match_count, template_count, matched_template_index }`.

Note `student_id` is **never** part of the request — the function derives it
from the caller's own auth token, always. There is no way to submit
attendance on behalf of another student through this API, by design.

---

## 5. The `default`-vs-`(default)` database gotcha

This project's Firestore database is literally named `default`. Almost every
SDK, code sample, and the `firebase` CLI itself assumes the conventional
`(default)` database unless told otherwise. Get this wrong and you'll see:

```
NOT_FOUND: The database (default) does not exist for project attcit-52e7d
```

This exact error caused a real outage earlier. Always pass the database name
explicitly:

- **Firebase JS SDK**: `getFirestore(app, "default")` (see §1).
- **Admin SDK (Node)**: `getFirestore("default")`.
- **Firebase CLI**: `firebase.json` needs `"firestore": [{ "database":
  "default", ... }]`, and — separately important — **`firebase deploy --only
  firestore:rules` can silently no-op** on this project (prints "Deploy
  complete!" without actually uploading anything). Always deploy with
  **`firebase deploy --only firestore`** (unscoped) and, if it matters,
  confirm the ruleset's `updateTime` actually moved via the Firebase Rules
  REST API — don't trust the CLI's success message alone.

---

## 6. Config that changes over time — don't hardcode

`assets/models/deploy_config.json` (mobile) and `functions/deploy_config.json`
(server) are the source of truth for:

- `verification_threshold_FAR_0.1pct` — currently **`0.5508`**, genuinely
  FAR-0.1%-derived this time: 98 held-out identities, AUC 0.9915, EER 4.27%.
  It supersedes the v4 interim `0.70`, which was fitted to two people and
  belongs to a different embedding space. It will change again after the next
  retrain.
- `model_version` — currently **`palm_256_l2_fp32_v5`** (rotation-aligned
  crop). Pre-v5 templates are rejected, not scored.
- `adaptive_templates_enabled` (Firestore `config/model` only) — default
  **false**. When on, a probe scoring above `max(0.75, threshold + 0.15)` whose
  lighting differs by ≥15 luma from every stored template is appended as an
  extra template tagged `source: "adaptive"`, up to 5. Leave it off; the gap
  between the adaptive bar and the verification bar is the only thing stopping
  a false accept from writing itself into a victim's template set.

If your web app ever needs the threshold (e.g. to display a match-confidence
UI), read it from Firestore `config/model` if that doc exists (the function
checks there first) or from the bundled JSON — don't copy the number into your
own code, it will drift.

---

## 7. Quick checklist before you write anything

- [ ] Firestore client points at database `"default"`, not `(default)`.
- [ ] Auth restricted to `@citchennai.net`, verified only.
- [ ] Any timestamp you write to `students/*` or `classrooms/*` is an **ISO
      string**, never a `Timestamp`/`serverTimestamp()`.
- [ ] `attendance_sessions.opened_at`/`closes_at` ARE real Timestamps — the one
      exception to the above.
- [ ] Reading "who's present" filters `attendance` by `status == "present"`,
      not just "does a doc exist for this student in this session."
- [ ] "Is this student enrolled?" checks `embeddings` **and** the legacy
      `embedding`, not just the legacy field.
- [ ] Every submission carries a stable `device_id`, or it is rejected
      `device_not_bound`.
- [ ] You read the threshold and `model_version` from `config/model` /
      `deploy_config.json`, never a copied literal.
- [ ] You are not trying to write `attendance` directly — that collection is
      Cloud-Function-only from every client.
- [ ] You are not trying to write `staff/*` from any client — Admin SDK only.
