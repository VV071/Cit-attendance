# PalmPay Attendance — Mobile App

> ## ⚠️ SCOPED ROLLOUT — THIRD YEAR ONLY, and not production-grade security
>
> **Scope.** The timetable / venue-resolution / role work is gated on
> `sections/{id}.year == 3`. Years 1, 2 and 4 keep the pre-existing behaviour
> and never enter the new code paths — the gate is opt-in, so an unknown
> section or a missing year falls back to the old logic rather than the new.
> See [`STEP0_AUDIT.md`](STEP0_AUDIT.md) for the blast-radius analysis.
>
> **The section allowlist is gone.** Attendance used to be gated on
> `config/pilot.sections`. It is not any more: which sections are live is
> decided entirely by what a coordinator/advisor has assigned. A student with
> no section is rejected `section_not_assigned`. `config/pilot` is dead data.
>
> **What Wi-Fi verification actually proves — read this before trusting it.**
> Routers on this campus are roof-mounted and rooms are roughly 7 m × 6 m × 3 m,
> so adjacent rooms on the same floor see nearly the same access points at
> nearly the same strength. Matching is on RSSI-ranked profile / dominant-AP
> delta, not bare BSSID presence, which is a real improvement — but it gives
> **room-level confidence only where a venue has its own AP overhead, and
> building/floor-level confidence everywhere else**. A student in the corridor
> immediately outside may still pass. Nothing here should be read as claiming
> room-level proof.
>
> **The real presence anchor is the staff-opened, palm-verified, time-boxed
> session.** An authorised member of staff palm-verifies on the spot, which
> opens a short window for that section. Wi-Fi is a supporting check inside
> that window, not the primary one.
>
> **The palm layer is not a standalone gate either.** [`issue.md`](issue.md)
> records a **42% false-reject rate** (15/26) across ordinary in-room
> variation for one subject on their own palm, against an operating margin of
> 0.077. Multi-template enrolment (§3b) is the mitigation; it is not a fix.
>
> **Manual marking by the session opener (Absent / OD / Other + reason) remains
> the backstop** and is deliberately not removed. Device binding **is
> enforced** — one registered handset per student (§6a).

Single mobile app for **both** palm enrollment and daily attendance marking, on
the student's own phone. Verification is **server-side and 1:1**.

---

## 1. Architecture

```
Student's own phone                  Firebase                  Staff phone
-------------------                  --------                  -----------
ENROLL (once, 4 passes)
 palm → templates[] ──write──>  students/{id}                OPEN PERIOD
                                                             staff palm +
                              attendance_sessions  <──────── own wifi scan
MARK ATTENDANCE (daily)              │                       (= anchor scan)
 session open? <─────────────────────┘
 palm scan → embedding
 wifi scan + gps
      ──────send──────>  submitAttendance()  (Cloud Function)
                          · loads THIS student's templates
                          · max(cosine(probe, template_i))
                          · checks wifi / gps / session / device
                          · decides, writes record
                                     │
                              attendance/{id}  ──> staff see live list
```

**Identity model.** The student is signed in on their own device, so
`student_id` comes from the auth token — never the request payload.
Verification is **1:1**: load that one student's stored templates and take the
best cosine among them. No gallery search, no 1:N. The palm answers a single
question: *"is the person holding this phone the owner of this account?"*

**The phone never decides.** A patched APK can enable any button and assert any
boolean, so the client sends *evidence* (embedding, Wi-Fi scan, GPS, device id)
and the server returns a *verdict*. There is no `palm_verified` field in the
request, and clients cannot write the `attendance` collection at all.

---

## 2. Tech stack

| Layer | Choice |
|---|---|
| App | Flutter (Android first; see [`IOS_PORT_GUIDE.md`](IOS_PORT_GUIDE.md)) |
| Model runtime | `onnxruntime` — loads `palm_256_l2_fp32_v5.onnx` on-device |
| Camera | `camera`, YUV420 (Android) / BGRA8888 (iOS) frame streaming |
| Palm detection | MediaPipe Hands (`hand_detection`) — 21 landmarks, ROI + handedness |
| Auth | Firebase Auth, `@citchennai.net` only, email-verified |
| Database | Cloud Firestore — **`asia-south1`**, database named **`default`** (§10) |
| Server logic | Cloud Functions gen2 (`functions/`), region `asia-south1` |
| Presence | `wifi_scan` (primary), `geolocator` (coarse), `device_info_plus` |
| State | Riverpod |

---

## 3. The model — v5

- **`palm_256_l2_fp32_v5.onnx`**, `model_version` = **`palm_256_l2_fp32_v5`**.
  Never any `palm_int8_*` build — `int8_viable: false`; post-training INT8
  quantization corrupts this backbone (~0.70 self-cosine vs fp32).
- Output is **already L2-normalized** — never normalize a single output again.
- Similarity = **cosine**. Threshold **0.5508**, FAR-0.1% derived on 98
  held-out identities. Read from `deploy_config.json` / Firestore
  `config/model`; **never hardcoded**.

  v5's held-out eval (`assets/models/deploy_config.json` → `training_provenance`):

  | quantity | value |
  |---|---|
  | train / held-out identities | 419 / 98 |
  | AUC | 0.9915 |
  | EER | 4.27 % |
  | genuine mean cosine | 0.6279 |
  | impostor mean cosine | 0.0475 |
  | deployed threshold | 0.5508 |

  **The operating margin is 0.6279 − 0.5508 = 0.077.** That is the entire
  budget for pose, distance, skin state, camera *and* illumination combined.
  `issue.md` measures cross-illumination costing ~0.22 and out-of-plane tilt
  ~0.19 — each roughly 2.5× the whole margin.

- **0.5508 supersedes the v4 interim 0.70.** Do not carry 0.70 forward: it was
  fitted to two people and belongs to a different embedding space.
- **Every pre-v5 template is invalid.** v5 changed the embedding space;
  `submitAttendance` refuses cross-version comparisons (`model_version_mismatch`)
  rather than producing a meaningless number.
- **CLAHE is train-time augmentation only** — do NOT apply it at inference.

### 3a. v5: the rotation-aligned crop is load-bearing

v4 fixed a train/deploy domain gap by training on MediaPipe-cropped palm ROIs.
v5 goes further and makes the crop **rotation-aligned**, cancelling in-plane
rotation, which v5's own diagnostic (3,210 real comparisons) ranked as the
largest geometric nuisance factor (r = −0.322; out-of-plane tilt r = −0.169).

Inference must reproduce the training crop exactly or the gap comes back
silently, with nothing failing loudly. From `deploy_config.json` →
`roi_crop_spec`:

| step | |
|---|---|
| 1 | 21 landmarks on the **original, unrotated** frame |
| 2–4 | `angle = atan2(y₉−y₀, x₉−x₀)`; rotate so wrist(0) → middle_mcp(9) points straight up |
| 5–6 | rotate the whole frame about its centre (`BORDER_REPLICATE`, `INTER_LINEAR`); transform all 21 landmarks by the same matrix |
| 7 | from **rotated** landmarks: centre = mean of `0, 1, 2, 5, 9, 13, 17`; span = `dist(9, 0)`; half-size = `1.1 × span` |
| 8 | square crop `[centre ± half]`, clipped to bounds — **not re-squared** after clipping |
| 9 | resize to 224×224, bilinear |
| 10 | **no hand detected** → centre square, **no rotation** |

Implemented in `MediaPipeHandDetector.palmRoiFrom` (pure geometry, unit-tested
in `test/palm_roi_test.dart`) and applied in `PalmPreprocessor._cropPalmRoi`.
`CaptureController` passes the ROI through on every frame.

**One deliberate deviation from the spec.** `roi_crop_spec.detect_max_px` says
800; the app detects at `maxDim = 480`. Detection resolution does not change
the crop, which is scale-invariant — a 2 px landmark error over a ~120 px palm
span is ~1° of crop rotation, ~2 px out of 224 — while 800 disables downscaling
entirely on a `ResolutionPreset.medium` stream and hands MediaPipe 2.25× the
pixels inside the awaited call that gates the whole capture loop.

**Performance.** The naive path (decode frame → rotate frame → crop → resize)
walks every pixel three times to keep a square that is under a tenth of the
frame: ~44 ms to decode + ~21 ms to rotate a 1280×720 frame, on the UI isolate,
per accepted frame. `_cropRoiFromCameraImage` instead inverse-maps each output
pixel straight from the camera planes, folding the sensor rotation and the v5
palm rotation into one transform — same pixels, ~1/10th the work.
`test/preprocessing_equivalence_test.dart` asserts the two agree on random
frames at every rotation.

### 3b. Multi-template enrolment

A student holds **several** templates captured under different lighting, and
verification takes `max(cosine(probe, templateᵢ))`.

Measured offline on 144 real crops / 18 participants at threshold 0.5508:

| templates | genuine | FRR | impostor | FAR |
|---|---|---|---|---|
| 1 | 0.614 | 28.7 % | 0.032 | 0.00 % |
| 2 | 0.680 | 23.6 % | 0.061 | 0.00 % |
| 3 | 0.724 | 11.1 % | 0.077 | 0.00 % |

~61 % fewer false rejects with no measurable rise in false accepts.

**The catch is the whole design: the templates must span the person's lighting
range.** In the simulation they did so by construction (crops sorted by luma,
then split). Four passes captured back-to-back in one spot are four
near-identical vectors and buy nothing — the schema change alone does nothing.
So enrolment *induces and verifies* a lighting spread (§5).

Both schema shapes are supported simultaneously: `embeddings[]` (new) and the
legacy single `embedding`. `loadTemplates` in `functions/index.js` filters
per template on `model_version` and `hand_side` before any comparison, so a
right-hand probe is never scored against a left-hand template.
`scoreAgainstTemplates` returns the best score plus the per-template
breakdown — if one index wins essentially always, the lighting spread is not
happening in the field, which the final score alone cannot tell you.

**Staff get the identical path.** `staff/{uid}.palm` goes through the same
`loadTemplates` / max() code as students. An advisor who cannot open a period
blocks the whole class, so they are the last people who should be on a weaker
single-vector comparison.

### 3c. Adaptive template addition — OFF by default

`functions/adaptive.js`. After a verification that scores *very* high, the
probe can be kept as an extra template, so already-enrolled students accumulate
lighting coverage without re-enrolling. It is also a template-poisoning risk,
so every gate must hold:

- `score ≥ max(0.75, verify_threshold + 0.15)` — **the important one.** If the
  bar were the verification threshold, a false accept could promote an
  impostor's palm into the victim's template set and verify legitimately from
  then on. That gap must never be closed.
- probe luma differs by ≥ 15 from **every** stored template (unknown luma does
  not qualify — silence is not evidence)
- fewer than 5 templates stored

Stored with `source: "adaptive"` so they can be analysed separately and purged
wholesale. Controlled by `config/model.adaptive_templates_enabled`, default
**false**. Leave it off until field measurement supports turning it on.

### 3d. Preprocessing tensor

All constants come from `assets/models/deploy_config.json` via `DeployConfig` —
nothing about the pipeline is hardcoded in Dart.

`input_size` 224 · RGB · NCHW float32 · `divide_by_255` · ImageNet mean
`[0.485, 0.456, 0.406]` / std `[0.229, 0.224, 0.225]`. Camera frames decode
YUV420 → RGB with **BT.601 full-range**; iOS BGRA8888 is read directly.
Resampling is bilinear with edge clamping (OpenCV `BORDER_REPLICATE`).

**Keep the server copy in sync.** `functions/deploy_config.json` holds its own
threshold and `model_version`, and a Firestore `config/model` doc overrides it
(so the threshold can change without redeploying). Update all of them on every
retrain — a mismatch means app and server disagree about which embeddings are
valid.

---

## 4. Capture pipeline (shared by enrollment and attendance)

Both flows use the same routine — `CaptureController` + the shared
`PalmPreprocessor`. Only what happens to the resulting vectors differs.
Divergence here would silently corrupt every comparison.

```
camera frame
  → quality gate            (luma plane, stride-aware)
  → hand detection          (MediaPipe: present? open palm? plausible? in frame?)
  → pose / lighting gate    (enrollment only)
  → preprocess              (rotation-aligned ROI → 224² tensor)
  → model.embed()
  → liveness: embedding variance
  → accept
```

**Throttling.** Inference and MediaPipe are synchronous native work on the UI
isolate. At most one frame is in flight; the analysis pipeline is capped at
~8 fps (`_minProcessGap` 120 ms) so the preview keeps rendering, and accepted
frames are spaced ≥ 220 ms apart (`_minFrameGap`) so a pass samples real
micro-variation instead of near-duplicate consecutive frames.

### 4a. Quality gate (`QualityGate`) — an actual gate

Failing frames are never embedded and never counted. All measurements run on
the luminance plane through `LumaView`, which honours the plane's **row
stride** — indexing as `y * width + x` shears the image on any device whose HAL
pads rows (720-wide frames are commonly delivered at stride 768) and made this
gate reject good frames on that phone only.

| check | threshold | note |
|---|---|---|
| Underexposure | mean luma ≥ **40** | lenient — the model handles darkening (~0.935 same-palm cosine at −40 %) |
| Overexposure | **≤ 2.5 %** of pixels ≥ **250** | strict — *localized blowout*, not mean brightness: real glare is patchy specular highlight, and the model degrades badly under brightening (~0.704 at +40 %) |
| Focus | variance-of-Laplacian ≥ **8.0** | 8-px stride grid |
| Centering | centre/overall luma ratio, mapped `(r − 0.7)/0.7` ≥ **0.25** | 0.25, not 0.55: against a white wall the ratio sits near 1.0, and a perfectly centred palm was being told "center your palm" forever |

Rejections give specific guidance ("Too bright — step out of direct light"),
never a generic retry.

**The app deliberately does not drive the camera.** No torch, no exposure
compensation. Both were tried and reverted: the torch is a specular hotspot a
hand's width from the palm and made the same palm stop matching itself; the
exposure controller deadlocked capture against the blowout gate (frame-wide
mean is the only signal available here, and chasing it saturates the palm long
before the mean arrives). Low light is a model/enrolment-protocol problem, not
a capture-tuning one — see `issue.md`.

### 4b. Hand gates (`MediaPipeHandDetector`)

`maxDetections: 1`, `detectorConf 0.6`, `minLandmarkScore 0.5`, `maxDim 480`,
tracking off.

| gate | rule | why |
|---|---|---|
| Open palm | ≥ **3 of 4** non-thumb fingers extended, tip-to-wrist > 1.08 × pip-to-wrist | 4-of-4 at 1.15 rejected normally-open hands; a fist still scores 0–1 |
| Plausible hand | mean finger length ÷ palm length ≥ **0.55** | MediaPipe fires on **feet** — five digits, broad pad, and spread toes pass the extended-finger test. Hands measure 0.75–1.2, feet 0.2–0.45; 0.55 is the empty gap. Scale- and rotation-invariant, no extra model |
| Containment | `insideFraction ≥ 0.75` **and** ≥ **6 of 7** palm landmarks measured inside the frame | MediaPipe returns 21 landmarks for a partial hand — it *extrapolates* the wrist and knuckles past the frame edge. The phantom points stay correctly proportioned, so every structural check passes, and the crop then centres outside the frame and a clipped sliver gets stretched to 224² and embedded as a palm. This is what let "only fingers in shot" through, and why one person's scans scattered 0.21–0.86 against their own template |

**Do not lower `detectorConf`/`minLandmarkScore` to chase dim rooms.** They
were briefly at 0.45/0.40 and that is exactly what produced the scatter above.

### 4c. Liveness — three layers, no extra model

`LivenessDetector` runs on the luma plane and the per-frame embeddings — no
extra ML model, no network, no added UX friction.

| layer | measure | accept range |
|---|---|---|
| Motion | mean absolute pixel difference vs previous frame, central 50 % | **1.0 – 45.0** (real micro-tremor 3–15; a held photo scores < 2; the ceiling rejects scene changes) |
| Texture | 3×3 Laplacian variance, central region | **≥ 4.0** (prints are unnaturally flat vs real skin micro-texture) |
| Moiré | fine-scale ÷ coarse-scale Laplacian energy | **≤ 0.45** (a screen's pixel grid produces abnormal fine-scale energy) |
| Embedding variance | cosine between consecutive frames' embeddings | **0.80 – 0.998** (a photo produces near-identical embeddings; a real palm varies naturally) |

The previous frame's luma is stored **packed** to `width × height` with row
padding stripped; copying the raw plane compared each pixel against one
progressively further away and read a sheared image's own offset as movement.

This is a real barrier to casual spoofing, not a certified PAD module — see §9.

---

## 5. Enrollment — 4 passes, verified variation

Sign in → **consent** (standalone, blocking, timestamped) → hand side
(explicit) → capture → save to `students/{student_id}`, binding this device.

Each pass independently gathers **8 gated-good frames**, embeds each, and
averages + L2-renormalizes **once** into **one template**. Four passes → four
templates, stored as `embeddings[]`. The legacy `embedding` field carries the
average of the pass templates so an older reader still works.

> **Never compare single-shot embeddings.** Same-palm single-image scores
> ranged 0.75–0.93; averaging turns that noise into a stable ~0.86.

`CaptureScreen` runs four modes through the **same** controller — a second
capture path would be a second thing to keep correct:

| mode | passes | varies pose/light? |
|---|---|---|
| `enroll` (student template) | 4 | **yes** |
| `staff-enroll` (staff template) | 4 | **yes** |
| `attendance` (student probe) | 2 | no |
| `staff-open` (staff probe) | 2 | no |

A probe is still a multi-frame average — 2 passes × 8 frames — never a single
shot, just without asking a student to hold still four times at a classroom
door. A probe should *match* its template, not diversify it, so pose and
lighting variation are enrolment-only. `staff-enroll` was briefly excluded from
that, which built an advisor's template from four passes in one place and then
expected it to match anywhere.

### 5a. The prompts are verified, not taken on trust

Passes 2+ ask the student to change the light and the pose, and the app checks
the measured result before accepting frames. Without this a student who ignores
the prompt gets four templates under one condition — worth no more than one.
Measured in the field: four templates spanning **6.96 luma**, and the same palm
then scored 0.82 in the enrolment spot and **0.32** twenty-one luma away.

| variant (cycles by pass) | asked | verified against pass-1 baseline |
|---|---|---|
| **Light**: baseline / brighter / dimmer | "move toward the window", "step into shade" | mean accepted-frame luma moved ≥ **12** in either direction |
| **Pose**: baseline / further / closer / tilted | distance and palm angle | apparent size ± **10 %**, or `poseRatio` (index_mcp→pinky_mcp ÷ wrist→middle_mcp) ± **7 %** |

The lighting instruction leads, because it is the one that decides whether
multi-template enrolment does anything at all.

**Unachievable spread is flagged, never refused.** After a **25 s** grace period
per pass the requirement is waived and the pass proceeds. If the total spread
across templates falls under `kMinLumaSpread = 18`, the document carries
`template_spread_ok: false` rather than blocking a student whose room has
uniform light.

### 5b. The enrolment must reach the server

Verification is a **server-side** cosine against the Firestore document. A
template that only exists on the handset cannot match anything, so the student
is refused at the classroom door with a good scan and no explanation — or,
worse, scored against an *older* template that did land (a genuine palm at
0.459 against an impostor's 0.08 is exactly the shape of "right person, wrong
template").

`StudentService.saveProfile` therefore **awaits** the Firestore write and
**reads the document back from the server**, confirming the stored
`embeddings` count matches what was captured, and throws `ProfileSyncException`
if not. It used to fire-and-forget into a `debugPrint` that release builds
strip. Local-first is still honoured — the local write happens first and
survives a failed push, and `syncPending()` retries through the same
write-and-verify path.

The UI follows: enrollment shows the sync failure instead of a confetti tick,
Home shows "**Not on server**" (not "Pending", which sounds self-resolving)
with a banner, and Attendance forces the pending upload through before letting
anyone reach the camera. Covered by `test/enrollment_payload_test.dart`.

**Deletion erases both shapes.** One-tap delete removes `embedding`,
`embeddings`, `embedding_count`, `template_spread_ok`, `enroll_illumination`
and `enroll_pose`. Deleting only the legacy field left the array the server
actually scores against in place — a DPDP problem in its own right, and
`firestore.rules`' `isBiometricErasure` requires *neither* field to remain, so
the partial erasure was itself rejected and retried forever by the pending
queue.

Re-enrollment **updates** the doc (preserves `created_at`, bumps `updated_at`)
— never creates a duplicate.

---

## 6. Server checks (in order) — `functions/index.js`

1. **Replay / idempotency** — `idempotency_key` valid; legacy `nonce` path
   still accepted (§6c).
2. **Session** exists, `status == "open"`, server time inside the window,
   section matches the student, not `during_break`.
   - 2b. **Model version** — the template's `model_version` must equal the
     deployed one, else `model_version_mismatch` (§6b).
   - 2c. **Section assigned** — a student with no `section` is rejected
     `section_not_assigned`. This is load-bearing now that the allowlist is
     gone: without it, a sectionless profile would short-circuit the mismatch
     test and be accepted into *any* open session.
3. **Device binding** — one registered handset per student, **enforced** (§6a).
4. **Duplicate** — only a prior `present` record blocks a resubmission.
5. **Palm** — hand-side gate per template, then `max(cosine)` over that
   student's own templates versus the config threshold.
6. **Wi-Fi** — the session's `anchor_scan` when present (§6d), otherwise
   ≥ `min_bssid_matches` of the venue's registered BSSIDs.
7. **GPS coarse check** — inside the campus radius, accuracy ≤ 100 m.
8. **Risk signals logged, not gated alone** — mock location, poor accuracy.
9. **Write** the record with the full evidence trail and `decision_reason`.

Server timestamps decide; `client_timestamp` is audit-only. A hash of the probe
embedding is stored so a replayed capture is detectable. Steps 1–4 run inside a
transaction so key consumption and the duplicate check cannot race a concurrent
submission.

**Every submission writes an `attendance` record — accepted _or_ rejected**,
including early bails. Rejections previously wrote nothing, which left review
blind to exactly the false-reject complaints it exists to catch.

`decision_reason` values: `ok`, `outside_session`, `during_break`,
`wifi_mismatch`, `wifi_dominant_ap_missing`, `palm_below_threshold`,
`hand_side_mismatch`, `device_not_bound`, `duplicate`, `replayed_capture`,
`gps_out_of_campus`, `classroom_not_configured`, `venue_not_resolved`,
`schedule_not_configured`, `not_enrolled`, `invalid_nonce`, `bad_embedding`,
`model_version_mismatch`, `section_not_assigned`. Manual marks use
`manual_absent` / `manual_od` / `manual_other`.

### 6a. Device binding — one registered handset per student (ENFORCED)

`bound_device_id` is set **trust-on-first-use** — by `claimStudentDevice` at
sign-in, or by the first attendance that is actually *accepted* — and from then
on a submission from any other handset is rejected `device_not_bound`. A
submission carrying **no** `device_id` is rejected too: treating "didn't tell
us" as "allowed" would make the control opt-out from the client side.

Two places enforce it, on purpose:

| where | what it does | why both |
|---|---|---|
| `claimStudentDevice` (sign-in) | Refuses the *new* handset and explains | The student learns at sign-in, not from an unexplained rejection with a window running |
| `submitAttendance` | Refuses the *submission* | A modified client can skip the claim; it cannot skip the server |

Binding only on an **accepted** mark is deliberate — otherwise a failed try
from a borrowed handset would permanently claim the binding and lock the owner
out.

**Recovery is a staff action.** `releaseStudentDevice` clears the binding for a
student in the caller's own section, surfaced on the roster row in *Assign
students*, and stamped with who did it. Without a recovery path a lost phone is
a permanent lockout, and a control with no recovery gets switched off in week
one.

Deliberately NOT auto-stealing: a new sign-in does not take the binding, or
anyone holding a student's credentials could take it and the real student would
be locked out with no idea why. `bound_device_id` is not student-writable.

### 6b. Model-version gate

v5 changed the embedding space, so a template enrolled under v4 or earlier is
**not comparable** to a v5 probe — scoring it yields a meaningless number that
could land either side of the threshold. The server refuses the comparison
(`model_version_mismatch`), and the app mirrors the check
(`StudentProfile.isUsableWith`) so Home/Attendance show "Re-enrollment needed"
instead of letting the student fail at the door. **Every pre-v5 template must
be re-enrolled.**

### 6c. Wire protocol — packed transport, no nonce round trip

`submitAttendance` and `openSession` accept a packed request alongside the
original plain-JSON fields, which keep working for any client still on the old
protocol (`functions/wire_codec.js`, `lib/services/wire_codec.dart`):

| field | encoding |
|---|---|
| `embedding_packed` | `[4 B float32 LE scale][256 × int8]` |
| `wifi_packed` | top-8 APs, `6 raw BSSID bytes + 1 signed RSSI byte` each |

~0.5 KB versus ~2.5 KB as plain JSON. int8 was adopted only after measuring
round-trip cosine against every embedding actually stored in the project
(min **0.999961**, bar was `> 0.999`); fp16 was the fallback had it not cleared.
Transport only — decoding produces a plain float array that feeds the same
scoring code.

Replay protection no longer needs a pre-flight `requestNonce` call. The client
generates an `idempotency_key` (UUIDv4) locally; the server treats the same key
+ same payload as a safe retry (returns the original verdict, does not rescore)
and the same key + a different payload as a refusal. A captured probe
resubmitted under a **different** session is caught separately —
`probe_embedding_hash` reappearing on an already-`present` record for another
`session_id` is `replayed_capture`. (Scoped to exclude the current session
deliberately: a record already `present` in *this* session is the ordinary
`duplicate` case.) `requestNonce` and the `nonce` field still work unchanged.

### 6d. Self-calibrating Wi-Fi boundary

`functions/wifi_anchor.js`. For a year-3 session, if the advisor's client sent
its own Wi-Fi scan when opening, that scan is stored on the session as
`anchor_scan` and students are matched against **it** rather than the venue's
stored fingerprint. The advisor is palm-verified and physically in the room
moments before students scan, so their reading self-corrects for AP
replacement, channel changes, time-of-day interference and crowd absorption —
none of which a fingerprint captured weeks earlier tracks. No anchor → fall
back to the stored fingerprint exactly as before.

The match is on the **dominant AP's signal-strength delta**, not BSSID-set
overlap:

- the anchor's strongest AP must appear in the student's scan
  (`wifi_dominant_ap_missing` if not), within `boundary_db` of its anchor
  strength
- corroborated by ≥ **2** of the anchor's other top-5 APs within a looser
  **20 dB**

`boundary_db` starts at **12** and is **learned per venue** from the Wi-Fi
deltas of attempts already accepted on palm — i.e. attempts already trusted to
be in the room. Recomputed as the **95th percentile of the last 200** such
samples once **100** have accumulated (every 20 thereafter), clamped to
**[8, 18]**. A venue whose learned p95 reaches 18 is flagged
`wifi_indiscriminate` and surfaced in the fingerprint screen: its own in-room
spread is as large as the gap to its neighbours, so Wi-Fi genuinely cannot
separate that room from the next one. It is not silently rejected — attendance
runs on the default boundary with the flag as a visible caveat rather than a
false claim of room-level proof.

---

## 7. Flows

### Student
`AttendanceScreen`: confirm enrolled **and synced** (§5b) → find an open
session for my section → **Wi-Fi scan** + **GPS** → two-pass palm capture →
`submitAttendance` → render the server's verdict. Buttons may be disabled
before pre-checks pass, but that is **UX convenience only** — the real gate is
server-side. The verdict shows the score *next to the template count*: "0.459
vs 1 template" means the enrolment never uploaded; "0.459 vs 4" is a real
condition gap. Same number, opposite fix.

### Staff — opening a period (year 3)
`OpenPeriodScreen` → `openSession`, which checks, in order:

1. **Authorisation** — timetabled staff for that period, the section's advisor,
   or a recorded substitute. Anyone else is refused before their palm is
   compared.
2. **Staff palm** — 1:1 against `staff/{uid}.palm`, server-side, `max()` over
   templates, same threshold and model-version gate as students.
3. **Resolved venue** — the same resolution students are checked against, so
   the fingerprint compared is automatically the room the class is in.
4. The advisor's own Wi-Fi scan becomes the session's `anchor_scan` (§6d).

### Staff — the rest
`AdvisorHomeScreen`: live marked list, close early, **manually mark** absent /
OD / other with a reason. `TimetableEditScreen`, `ManageAdvisorsScreen`,
`WifiFingerprintScreen` (capture/flag a venue), `AssignStudentScreen` (roster).

Role comes from a `staff/{uid}` document provisioned out-of-band; students have
none.

`AssignStudentScreen`: an advisor adds a student by email. `assignStudent`
creates the Auth account if needed, writes `section`/`assigned_classroom` onto
`students/{id}` (fields students can't self-write), and queues a
setup/verification email via the `mail/` collection. The roster shows each
student's live status (Invited → Pending verification → Verified → enrolled)
through `listSectionRoster`, which cross-references Auth's `emailVerified`
since the client cannot.

> **Email delivery needs the Firebase "Trigger Email from Firestore"
> extension** + SMTP/SendGrid config. `assignStudent` writes the mail doc; the
> extension sends it. **Until it is installed, students are still created and
> rostered and the mail simply queues in `mail/` unsent.**

---

## 8. Firestore schema

```
students/{student_id}        student_id, department, year, section,
                             assigned_classroom, hand_side,
                             embeddings: [{vec[256], hand_side, model_version,
                                           enroll_luma_mean, enroll_luma_std,
                                           captured_at, source}],
                             embedding_count, template_spread_ok,
                             embedding[256]  (legacy average),
                             model_version, consent, consent_at,
                             enroll_illumination, enroll_pose,
                             bound_device_id, device_bound_at,
                             roster_email, roster_assigned_by/at,
                             created_at, updated_at

staff/{uid}                  role: advisor|coordinator|hod|admin, sections[],
                             section, classroom_id, name, staff_id, department,
                             palm: { embeddings[], embedding[], hand_side,
                                     model_version }

classrooms/{id}              building, room, floor, latitude, longitude,
                             campus_radius_m, min_bssid_matches,
                             wifi_fingerprint: [{bssid, ssid, typical_rssi}],
                             boundary_db, boundary_deltas[],
                             boundary_samples (count), boundary_raw_p95,
                             wifi_indiscriminate, updated_at

sections/{id}                year, department, advisor_uid, …   (year==3 gate)
schedule_templates/{year}    periods[], breaks[]
timetable/{sectionId}/entries/{entryId}
venue_overrides/{id}         staff_substitutions/{id}    od_assignments/{id}
day_plans/{planId}

attendance_sessions/{id}     classroom_id, section, advisor_id, period_no, date,
                             opened_at, closes_at (server ts),
                             status: open|closed,
                             anchor_scan[], anchor_taken_at

attendance/{id}              session_id, student_id, classroom_id, status,
                             decision_reason, palm_score, palm_threshold_used,
                             template_count, matched_template_index,
                             model_version, probe_embedding_hash,
                             wifi_matched_bssids, wifi_match_count,
                             wifi_source, wifi_dominant_delta_db,
                             wifi_corroborating_aps,
                             gps_*, is_mock_location, device_id,
                             probe_luma_mean/std, probe_blowout_mean,
                             enroll_luma_mean, probe_vs_enroll_luma_delta,
                             probe_pose_ratio, probe_tilt_deg, probe_size,
                             probe_vs_enroll_{pose_ratio,tilt,size}_delta,
                             capture_frames_analysed/accepted,
                             capture_accept_rate, capture_dominant_blocker,
                             capture_gate_exits,
                             server_timestamp, client_timestamp

nonces/{nonce}               student_id, expires_at, used   (function-only)
mail/{id}                    outbound queue for the Trigger Email extension
```

**Timestamps on `students/*` and `classrooms/*` are ISO8601 strings, not
Firestore `Timestamp`s.** This is load-bearing: `firestore.rules` checks
`created_at is string` on every student write, so writing a `Timestamp`
permanently blocks all further writes to that document. This was a real
production bug. `attendance_sessions.opened_at`/`closes_at` and
`server_timestamp` **are** real Timestamps — the exception.

### Diagnostics on the record

`palm_threshold_used` + `model_version` are recorded on every decision, because
both change on retrain and you must be able to explain an old decision months
later. Everything after them is diagnostic only and never influences a verdict:

- **`template_count` / `matched_template_index`** — a genuine palm scoring
  ~0.45 against **one** template means the multi-template enrolment never
  reached the server; the same score against four is a real condition gap.
  Nothing else visible to the student separates those.
- **illumination / pose deltas** — turn "do low scores track a lighting or
  angle difference?" into a query over real attendance data instead of a manual
  reproduction one attempt at a time. `probe_vs_enroll_tilt_delta` is a
  **control**: v5's crop should have cancelled in-plane rotation, so a
  correlation there is a bug, not a nuisance factor.
- **capture gate tally** — `capture_frames_analysed` over
  `capture_frames_accepted` is the yield, and `capture_dominant_blocker` names
  the gate that ate the rest. This is the whole content of "it doesn't detect
  clearly on my phone", a complaint that was previously unanswerable because
  the app knew exactly why every frame was refused and kept no count. A cluster
  of records from one device model sharing a blocker is a device bug; the same
  blocker across many devices in one room is the room.

### Security rules (`firestore.rules`)
- Clients **cannot write `attendance`** — only the Cloud Function (Admin SDK,
  which bypasses rules). Staff may `update` for manual marking.
- **Field-level writes on `students/{id}`.** A student may only change the
  biometric and consent fields. `section`, `assigned_classroom`, `department`,
  `year`, `student_id` and `bound_device_id` are admin/Function-only — a
  student who could edit `assigned_classroom` would pick which room's Wi-Fi
  validates them, defeating the whole presence layer.
- `isBiometricErasure` requires that **neither** `embedding` nor `embeddings`
  survives a deletion write.
- A student reads only their own `students/{id}` and their own `attendance`.
  No student can list all students' embeddings.
- `classrooms` readable by any signed-in user, writable by admins only.
- `attendance_sessions` writable only by the owning advisor.
- `nonces`, `mail`, `config` are function-only (denied to all clients).
- Everything requires a **verified `@citchennai.net`** account.
- **Written-but-undeployed rules protect nothing:**
  `firebase deploy --only firestore:rules,firestore:indexes`

---

## 9. Known limitations

- **False rejects are the dominant failure mode.** 42 % (15/26) on one
  subject's own palm across ordinary in-room variation; the operating margin is
  0.077 while cross-illumination costs ~0.22 and out-of-plane tilt ~0.19.
  Multi-template enrolment cuts this substantially but does not close it. See
  [`issue.md`](issue.md) — this is the top open engineering problem.
- **Out-of-plane tilt is uncorrected.** The v5 crop cancels in-plane rotation;
  a crop cannot undo foreshortening. Same palm, same lighting, phone angled up
  vs down: 0.607 against 0.800.
- **Mean luma is a weak instrument.** The single worst measured failure
  (0.8931 → 0.3838) came from turning to face the light with a luma difference
  of 0.3 out of 99. Every numeric illumination field called those two captures
  identical.
- **Wi-Fi is room/floor-level, not seat-level.** A student in the corridor may
  see the same APs. Staff visual confirmation is the backstop.
- **BSSID cloning is possible** for a technically capable student with a
  router. A multi-AP dominant-delta match raises the bar a lot but does not
  eliminate it.
- **Mock-location detection is bypassable** on rooted Android; iOS has no
  equivalent API.
- **Liveness is heuristic, not certified PAD.** The three layers in §4c are a
  real barrier to a printed palm or a screen, not a tested anti-spoofing
  module, and none of them has been evaluated against a determined attacker.
- **Lighting sensitivity.** Overexposure is the model's weak axis; the quality
  gate mitigates but does not eliminate it.
- **iOS**: BSSID reads need the paid-account **Access WiFi Information**
  entitlement. **Ship Android first.** Without it, iOS must fall back to
  GPS + a weaker path flagged on the record — **not implemented yet**. See
  [`IOS_PORT_GUIDE.md`](IOS_PORT_GUIDE.md).

---

## 10. Compliance

- Firestore in **`asia-south1`** (confirmed in the Firebase Console).
- Explicit standalone consent before capture, stored with timestamp.
- Only embeddings are stored — never the raw palm image.
- One-tap delete, propagated to Firestore, erasing **both** template shapes.
- Pilot scoped to **18+** (the consent screen requires age confirmation);
  under-18 enrollment needs verifiable parental consent first.
- The college is effectively a joint data fiduciary — get formal department
  approval before deployment.

> Engineering checklist, not legal advice.

---

## 11. Setup / deploy

```bash
flutter pub get
flutter run -d <device>            # Android
flutter test                       # 9 suites: ROI geometry, preprocessing
                                   # equivalence, luma stride, wire codec,
                                   # lighting spread, period phase, payload

cd functions && npm install
firebase deploy --only firestore   # rules + indexes — do NOT scope further
firebase deploy --only functions   # gen2, needs Blaze
```

### ⚠️ This project's Firestore database is named `default`, not `(default)`

Every SDK targets `(default)` unless told otherwise, so a bare
`FirebaseFirestore.instance` / `getFirestore()` fails with
`NOT_FOUND: The database (default) does not exist` — the real cause of the
early "embeddings aren't saving" bug. It is pinned in three places; **keep them
consistent**:

| Where | How |
|---|---|
| Flutter | `lib/services/firestore_ref.dart` → `appFirestore` (never call `FirebaseFirestore.instance` directly) |
| Functions | `getFirestore("default")` in `functions/index.js` |
| CLI | `"database": "default"` in `firebase.json` |

### ⚠️ `firebase deploy --only firestore:rules` can silently no-op

On this project, scoping the deploy to `--only firestore:rules` sometimes skips
the actual upload — the CLI prints "Deploy complete!" but the *checking /
compiling / uploading / releasing* lines are missing and the live ruleset does
not change (confirmed by reading it back via the Rules REST API). **Always
deploy with `firebase deploy --only firestore`** and, if it matters, verify the
release's `updateTime` moved. This is how a rules bug stayed live through two
"successful" deploys.

### Seeding staff and classrooms

`staff/*` is client-unwritable and `classrooms/*` is admin-only, so these are
provisioned with the Admin SDK:

```bash
cd functions && npm install
cp seed/seed-data.example.json seed/seed-data.json    # edit this file
export GOOGLE_APPLICATION_CREDENTIALS=/abs/path/key.json
node seed/seed.js --dry-run     # preview, writes nothing
node seed/seed.js               # apply
```

Idempotent: re-running updates rather than duplicating, and never clobbers a
`wifi_fingerprint` already captured in-app. `seed-data.json` and any service
account key are gitignored.

**No `classrooms/{id}` needs creating by hand** — an admin creates them in-app:
the Wi-Fi fingerprint screen writes with merge, so typing a room id and
capturing creates the classroom. Until a room has a fingerprint every
submission there returns `classroom_not_configured`.

### Current status

- [x] Firestore **rules + indexes deployed** to the `default` database.
- [x] **Cloud Functions deployed** to `asia-south1`, gen2.
- [x] Flutter deps resolved; `flutter analyze` reports **0 errors**.
- [x] **Roster flow verified end-to-end** — `assignStudent` /
      `listSectionRoster` create the account, write the roster fields and queue
      the setup email.
- [x] **Section allowlist removed** — `config/pilot` is dead data; assignment
      by a coordinator/advisor is the gate.
- [x] **Device binding enforced**, with staff-side release for recovery.
- [x] **v5 shipped** — rotation-aligned crop, threshold 0.5508, multi-template
      enrolment, `max()` scoring for students *and* staff.
- [x] **Enrolment sync is now verified** — write, read back from the server,
      confirm the template count, and surface the failure (§5b).
- [ ] **Trigger Email extension not installed** — roster emails queue in
      `mail/` but will not send until it is installed and SMTP configured.
      Everything else about the roster works without it.
- [ ] **Adaptive templates off** — leave `config/model.adaptive_templates_enabled`
      false until field measurement supports it (§3c).
- [ ] **False-reject rate is the open problem** — see [`issue.md`](issue.md).
- [ ] `@students.citchennai.net` is deliberately **not** allowed. Only
      `@citchennai.net` may sign in.

### Removed since earlier revisions

`lib/config/app_mode.dart` (the demo on/off gate), `lib/collector/` (the data
collector), and the `/palm-lab` in-app bench are all gone. Docs that still
reference them are stale, not describing a hidden module.
