MODEL ASSETS
============

The mobile app loads exactly one model, named by deploy_config.json:

    palm_256_l2_fp32_v5.onnx     <-- SHIPPED. model_version "palm_256_l2_fp32_v5"

Nothing else belongs in this directory. Earlier revisions listed web fp16 and
int8 builds here; they are not present and not referenced by pubspec.yaml.

Why fp32 only
-------------
deploy_config.json sets "int8_viable": false. Post-training INT8 quantization
corrupts this backbone (~0.70 self-cosine against fp32 -- "everything matches
everyone"). A usable quantized model needs quantization-aware training, not PTQ,
and must pass identity-disjoint validation before it goes anywhere near a phone.

What v5 changed, and why it matters here
----------------------------------------
v5 is trained on a ROTATION-ALIGNED palm ROI crop. The app must reproduce
deploy_config.json -> roi_crop_spec exactly: rotate the frame so wrist(0) ->
middle_mcp(9) points straight up, THEN cut the 1.1 x span square around the palm
centre. Skipping the rotation reintroduces the angle-dependent false rejects v5
exists to fix -- silently, with nothing failing loudly.

  Implemented: MediaPipeHandDetector.palmRoiFrom  (geometry, test/palm_roi_test.dart)
               PalmPreprocessor._cropPalmRoi      (test/preprocessing_equivalence_test.dart)

v5 also changed the embedding space. EVERY template enrolled under v4 or earlier
is invalid; submitAttendance rejects cross-version comparisons rather than
scoring them.

Threshold
---------
0.5508, FAR-0.1% derived on 98 held-out identities (AUC 0.9915, EER 4.27%).
It SUPERSEDES the v4 interim 0.70, which was fitted to two people and belongs to
a different embedding space. Do not carry 0.70 forward.

The SERVER decides. Firestore config/model overrides functions/deploy_config.json,
which in turn is the server's own copy of the value here. Check config/model
first when the numbers look wrong.

Swapping in a retrained model
-----------------------------
If a new .onnx has different weights, bump `model_version` (e.g. _v5 -> _v6) in
BOTH assets/models/deploy_config.json and functions/deploy_config.json, and
update the `model_file` / pubspec asset path. Enrollments are tagged with the
model_version active at capture time -- a silent swap without a version bump
makes old and new embeddings look compatible when they are not.

All preprocessing constants are read from deploy_config.json at runtime.
Nothing about the pipeline is hardcoded in Dart -- change the JSON, not the code.

Reminder from deploy_config.json's own notes
--------------------------------------------
  - CLAHE is TRAIN-TIME augmentation only; do NOT apply it at inference.
  - Enroll = mean of 5-8 L2-normalized embeddings per pass, then re-normalize
    once. NEVER compare single-shot embeddings.
  - Store hand_side explicitly; gate left/right before comparing.
