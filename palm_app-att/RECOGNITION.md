# Palm Recognition — Implementation Spec

Everything needed to implement the recognition pipeline standalone: model,
crop algorithm, preprocessing, capture protocol, matching. No app/Firebase/UI
content — see `README.md` for that.

---

## 1. Model

| | |
|---|---|
| File | `palm_256_l2_fp32_v5.onnx` |
| Input | `input`, `[1, 3, 224, 224]` float32, NCHW |
| Output | `embedding`, `[1, 256]` float32, **already L2-normalized** |
| Similarity | cosine (= dot product, since inputs are unit vectors) |
| Threshold | **0.5508** (FAR-0.1%, 98 held-out identities, AUC 0.9915, EER 4.27%) |
| Quantization | **fp32 only.** INT8 (PTQ) corrupts this backbone (~0.70 self-cosine, "everything matches everyone") |

Never re-normalize the model's output — it's already unit length. Never
hardcode the threshold; read it from config (§6).

---

## 2. Preprocessing tensor

```
pixel → RGB → resize 224×224 (bilinear) → /255 → (x - mean) / std → NCHW float32
```

- `mean = [0.485, 0.456, 0.406]`, `std = [0.229, 0.224, 0.225]` (ImageNet)
- Channel order RGB, layout NCHW, dtype float32
- Camera YUV420 → RGB: **BT.601 full-range**
  ```
  r = Y + 1.370705 * (V - 128)
  g = Y - 0.337633 * (U - 128) - 0.698001 * (V - 128)
  b = Y + 1.732446 * (U - 128)
  ```
  (BGRA8888 sources are read directly, no conversion needed.)
- Resize interpolation: bilinear with edge-clamped sampling
  (OpenCV `BORDER_REPLICATE`) — matches the training pipeline's `warpAffine`.

**CLAHE is train-time only. Do not apply any contrast/exposure normalization
at inference.** Two attempts to normalize exposure dynamically (a torch, an
auto-exposure controller) were tried in production and both made matching
worse — see §7.

---

## 3. The ROI crop — the part that must be bit-exact

The model was **trained on this exact crop**. Any deviation reintroduces a
train/deploy domain gap silently — nothing fails loudly, scores just degrade.
An earlier model version (not rotation-aligned) measured impostor scores
averaging 0.514 (should be ~0) with the wrong crop.

### 3.1 Landmarks

Run a 21-point hand-landmark detector (e.g. MediaPipe Hands) on the
**original, unrotated** frame. Needed indices:

```
0  = wrist
1,2,5,9,13,17 = thumb_cmc, thumb_mcp, index_mcp, middle_mcp, ring_mcp, pinky_mcp
```
(`9` = middle_mcp is also called "middle knuckle" below.)

### 3.2 Algorithm

```
1. angle_deg      = atan2(y9 - y0, x9 - x0)              # wrist -> middle_mcp
2. theta_deg      = 90 + angle_deg                        # rotation needed
3. rotate the WHOLE frame about its centre by theta_deg
     (getRotationMatrix2D(center, theta_deg, 1.0) + warpAffine,
      same canvas size, BORDER_REPLICATE, INTER_LINEAR)
4. transform all 21 landmarks through the SAME rotation matrix
5. from the ROTATED landmarks:
     center  = mean of points [0, 1, 2, 5, 9, 13, 17]
     span    = distance(rotated[9], rotated[0])   # wrist -> middle_mcp
     half    = 1.1 * span
6. square crop [center - half, center + half] on the ROTATED frame,
   CLIPPED to canvas bounds — do NOT re-square after clipping
7. resize crop to 224x224 (bilinear)
8. NO HAND DETECTED -> fall back to a centre-square crop of the raw frame,
   NO rotation
```

Rotation convention (OpenCV `getRotationMatrix2D`, about the image centre):

```
x' =  cos(θ)·(x−ox) + sin(θ)·(y−oy) + ox
y' = −sin(θ)·(x−ox) + cos(θ)·(y−oy) + oy
```

**Do not re-square after clipping at frame edges.** The training pipeline
clips the square to bounds and resizes whatever remains (possibly
non-square); forcing it back to square here crops tighter than the model ever
saw during training.

### 3.3 Why rotation-alignment matters

A diagnostic over 3,210 real comparisons ranked geometric nuisance factors:

| factor | correlation with score |
|---|---|
| in-plane rotation (uncorrected) | r = −0.322 |
| out-of-plane tilt | r = −0.169 |

The rotation-aligned crop **cancels in-plane rotation** — that's its entire
purpose. **Out-of-plane tilt is NOT correctable** by any crop; foreshortening
cannot be undone in 2D. Expect real score variation from it (measured: same
palm, same lighting, phone angled up vs down: 0.607 vs 0.800).

### 3.4 Performance note (optional but recommended)

The naive approach — decode full frame → rotate full frame → crop → resize —
walks every pixel of the frame 3× to keep a square that's usually <10% of it.
On a 1280×720 frame that's ~44ms decode + ~21ms rotate before cropping even
starts — enough to make live capture stutter.

Faster: for each **output** pixel of the final crop, inverse-map directly back
through (rotation → sensor orientation → source pixel) and bilinear-sample
once. This produces bit-identical output to the naive method (it's the same
math `warpAffine` does internally) while only touching pixels that end up in
the crop. Verify equivalence with a randomized test across rotations before
trusting it.

### 3.5 Geometric gates — run before accepting a frame

Reject a frame (don't embed it) if:

| gate | rule | why |
|---|---|---|
| **Open palm** | ≥ 3 of 4 non-thumb fingers "extended": `dist(wrist, tip) > 1.08 × dist(wrist, pip)` | 4-of-4 at a stricter ratio rejects normal open hands; a fist still scores 0–1 extended |
| **Plausible hand, not a foot** | `mean(finger_length) / palm_length ≥ 0.55`, where palm_length = `dist(wrist, middle_mcp)` and finger_length = `dist(mcp, tip)` averaged over index/middle/ring/pinky | Landmark detectors fire on feet (5 digits, spread "toes" pass the open-palm test too). Hands measure 0.75–1.2 on this ratio, feet 0.2–0.45. Scale- and rotation-invariant |
| **Containment** | ≥ 6 of the 7 ROI landmarks (`0,1,2,5,9,13,17`) have real (non-extrapolated) pixel coordinates inside the frame, **and** ≥ 75% of the ROI square's area falls on real pixels | Landmark detectors extrapolate points past the frame edge when only part of the hand is visible. The extrapolated points stay proportioned like a hand, so the two checks above still pass — the ROI then centres outside the frame and a clipped sliver gets stretched to 224×224 and embedded as if it were a full palm |

Tune detector confidence conservatively (production values: detector conf 0.6,
landmark score 0.5). Lowering these to find hands in dim light reintroduces
exactly the containment failure above — a same-palm same-session score scatter
of 0.21–0.86 was traced to this.

---

## 4. Quality gate — run before the geometric gates, on raw luma

Cheap per-frame checks on the luminance plane, before spending a landmark-
detector call on a frame that's unusable anyway.

| check | threshold | rationale |
|---|---|---|
| Underexposure | mean luma ≥ **40** (0–255 scale) | lenient — the model tolerates darkening (~0.935 same-palm cosine at −40% brightness) |
| Overexposure | fraction of pixels ≥ 250 must be **≤ 2.5%** | strict, and **localized** (not mean brightness) — real overexposure on skin is patchy specular glare, and the model degrades badly under brightening (~0.704 cosine at +40%) |
| Focus | variance-of-Laplacian (4-neighbor kernel, 8px-stride sampling grid) ≥ **8.0** | |
| Centering | `(center_region_mean_luma / overall_mean_luma − 0.7) / 0.7 ≥ 0.25` | central 50%×50% region vs whole frame |

**Do not drive the camera** (no torch, no exposure compensation) to compensate
for lighting — see §7 for why both were tried and reverted. Low light is
handled by refusing the frame and telling the user, not by the app changing
what the sensor captures.

**If reading the camera plane, always respect the row stride** (`bytesPerRow`
may exceed `width` due to platform padding — commonly 720px frames delivered
at stride 768). Indexing as `y * width + x` instead of `y * stride + x` shears
the image and silently corrupts every measurement above on affected devices.

---

## 5. Liveness — three cheap layers, no extra model

Run on the luma plane and on consecutive embeddings. No network, no extra ML
model.

| layer | measure | accept range | rejects |
|---|---|---|---|
| Motion | mean absolute pixel difference vs previous frame, central 50% region | **1.0 – 45.0** | < 1.0 = held-still photo (real hand tremor is 3–15); > 45 = scene change |
| Texture | 3×3 Laplacian variance, central region | **≥ 4.0** | flat/smooth = printed photo (skin has pore/line micro-texture) |
| Moiré | fine-scale ÷ coarse-scale Laplacian energy ratio | **≤ 0.45** | a screen's pixel grid produces abnormal fine-scale energy |
| Embedding variance | cosine(embedding_t, embedding_t−1) | **0.80 – 0.998** | > 0.998 = near-identical frames (a static photo); < 0.80 = different palm or garbage frame |

Store the previous frame's luma **packed** (row padding stripped, indexed
`y*width+x`) so the motion check compares real neighboring pixels, not an
artifact of stride.

This is a real barrier to casual spoofing (printed photo, phone/tablet
screen), not a certified presentation-attack-detection module — don't
represent it as one.

---

## 6. Capture protocol

**One template = one averaged, re-normalized embedding.** Never compare or
store a single-shot embedding — same-palm single-frame scores range 0.75–0.93;
averaging several frames stabilizes this to ~0.86.

```
per pass:
  loop camera frames:
    quality gate  → reject silently, don't embed
    hand detect + geometric gates → reject silently, don't embed
    crop (§3) → preprocess (§2) → model.embed()
    liveness checks (§5) → reject silently, don't embed
    accept: add embedding to this pass's buffer
  until 8 accepted frames
  pass_template = L2_normalize(mean(8 embeddings))
```

**Enrollment: 4 passes → 4 templates**, stored as a list (`embeddings[]`).
Passes 2–4 should deliberately vary lighting and/or pose from pass 1 — see
§6.1, this is what makes storing multiple templates actually useful rather
than four near-duplicates.

**Verification (attendance): 2 passes → 1 probe.** Average the 2 pass
templates into one probe embedding (still never a single-shot comparison), and
score it against every stored enrollment template, taking the best match
(§6.2). A probe should *match* an existing template, not add diversity, so
pose/lighting variation prompts are enrollment-only.

Throttle the capture loop: process at most 1 frame at a time (drop frames that
arrive while busy), cap analysis to ~8fps, and space *accepted* frames ≥220ms
apart so 8 frames aren't near-duplicates from the same instant.

### 6.1 Why multi-template enrollment, and why it needs real variation

Measured offline (144 real crops / 18 participants, threshold 0.5508):

| templates stored | genuine mean score | false-reject rate | false-accept rate |
|---|---|---|---|
| 1 | 0.614 | 28.7% | 0.00% |
| 2 | 0.680 | 23.6% | 0.00% |
| 3 | 0.724 | **11.1%** | 0.00% |

~61% fewer false rejects, no measurable rise in false accepts — **but only if
the templates span the person's actual condition range** (different lighting,
slightly different pose/distance). Four passes captured back-to-back in the
same spot under the same light are four near-identical vectors and buy
nothing; the operating margin is only 0.077 (§6.3), so this is not a minor
effect — one field case: four templates spanning 6.96 luma units still scored
0.82 in the enrollment spot and 0.32 twenty-one luma away.

**If you can enforce it:** verify the requested variation actually happened
before accepting a pass — e.g. require mean captured-frame luma to move ≥12
units from the pass-1 baseline for a "brighter/dimmer" pass, or apparent palm
size / width-height ratio to move ≥10%/7% for a "closer/further/tilted" pass.
Fail open (don't block enrollment indefinitely) if the physical environment
genuinely can't produce the requested change — flag it instead of refusing.

### 6.2 Matching — multi-template scoring

```
score(probe, person) = max over person's templates t of cosine(probe, t)
accept if score >= threshold (0.5508)
```

Filter templates before scoring, not after: skip any template whose
`model_version` doesn't match the deployed model (embedding spaces from
different model versions are not comparable — scoring across them produces a
meaningless number), and skip any template tagged with a hand side that
doesn't match the probe's hand side (left and right palms are different
identities; never rely on the embedding alone to distinguish them — track
hand side as explicit metadata).

Log the per-template score breakdown when useful for diagnostics — if one
template index wins essentially every time, the stored templates are
near-duplicates and multi-template enrollment isn't buying anything in
practice for that person.

### 6.3 The number that governs every tuning decision here

```
operating margin = genuine_mean_cosine − threshold = 0.6279 − 0.5508 = 0.077
```

That's the **entire budget** for every real-world variation combined — pose,
distance, skin state, camera, and illumination. Measured real effects against
that budget:

| nuisance factor | measured score cost |
|---|---|
| cross-illumination (dark enroll / bright verify) | ~0.22 |
| out-of-plane tilt (phone angled toward vs away) | ~0.19 |

Each is **~2.5× the entire margin**. This is why: (a) multi-template
enrollment matters more here than in a typical biometric system, (b) the
overexposure gate is strict while the underexposure gate is lenient
(brightening costs far more than darkening), and (c) false rejects, not false
accepts, are the dominant failure mode to design against.

---

## 7. Things that were tried and reverted — don't redo them

- **Driving camera exposure to compensate for dim rooms** (torch, exposure
  compensation targeting a mean-luma setpoint). The torch is a specular
  hotspot at close range and made the same palm stop matching itself
  (glare is the model's worst-case degradation). The exposure controller
  deadlocked: a palm held against a dark background has a low frame-mean even
  when correctly lit, so chasing the mean saturates the palm long before the
  target is reached, which the overexposure gate then rejects — while the
  still-low mean tells the controller to push harder. Leave auto-exposure to
  the camera's own vendor algorithm.
- **Lowering hand-detector confidence to find hands in dim light** (was tried
  at detector conf 0.45 / landmark score 0.40). This let the detector return
  landmarks for partially-visible hands (extrapolated past the frame edge),
  which the containment gate (§3.5) now catches — but the fix is the gate, not
  loosening confidence further.
- **Applying CLAHE or any contrast normalization at inference.** Train-time
  only. It changes the pixel distribution the model expects and doesn't
  transfer to a live camera pipeline that also has to match a fixed ROI crop.
- **Re-squaring the ROI after edge-clipping.** Breaks bit-parity with what the
  model was trained on (§3.2, step 6).
- **Comparing single-shot embeddings.** Always average ≥1 pass of multiple
  accepted frames before comparing (§6).

---

## 8. Minimal file layout for a standalone implementation

```
palm_256_l2_fp32_v5.onnx      # the model
deploy_config.json            # input_size, mean/std, threshold, roi_crop_spec —
                              # load every constant from here, hardcode nothing
```

`deploy_config.json` shape (values from §1–§3):

```json
{
  "model_file": "palm_256_l2_fp32_v5.onnx",
  "model_version": "palm_256_l2_fp32_v5",
  "input_size": 224,
  "channel_order": "RGB",
  "layout": "NCHW",
  "scale": "divide_by_255",
  "normalize_mean": [0.485, 0.456, 0.406],
  "normalize_std": [0.229, 0.224, 0.225],
  "output_is_l2_normalized": true,
  "embedding_dim": 256,
  "similarity": "cosine",
  "verification_threshold_FAR_0.1pct": 0.5508,
  "roi_crop_spec": { "span_multiplier": 1.1, "landmark_indices": [0,1,2,5,9,13,17] }
}
```

Bump `model_version` on any retrain and tag every stored template with the
version active at capture time — never compare embeddings across versions.
