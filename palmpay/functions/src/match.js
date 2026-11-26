// Ported from palm_app-att/functions/index.js (cosine, loadTemplates,
// scoreAgainstTemplates) and wire_codec.js. Same rules: skip other model
// versions and other hand sides, score = best cosine over the user's templates.
import crypto from "node:crypto";
import { MODEL } from "./config.js";
import { fail } from "./errors.js";

export function cosine(a, b) {
  if (!Array.isArray(a) || !Array.isArray(b) || a.length !== b.length) return null;
  let dot = 0, na = 0, nb = 0;
  for (let i = 0; i < a.length; i++) {
    dot += a[i] * b[i];
    na += a[i] * a[i];
    nb += b[i] * b[i];
  }
  const d = Math.sqrt(na) * Math.sqrt(nb);
  return d === 0 ? 0 : dot / d;
}

export function decodeEmbeddingInt8(b64) {
  const buf = Buffer.from(String(b64), "base64");
  if (buf.length !== 4 + MODEL.dim) fail("invalid-argument", "bad packed embedding");
  const scale = buf.readFloatLE(0);
  if (!Number.isFinite(scale) || scale <= 0) fail("invalid-argument", "bad embedding scale");
  return Array.from({ length: MODEL.dim }, (_, i) => buf.readInt8(4 + i) * scale);
}

export function encodeEmbeddingInt8(vec) {
  const scale = Math.max(...vec.map(Math.abs), 1e-9) / 127;
  const buf = Buffer.alloc(4 + MODEL.dim);
  buf.writeFloatLE(scale, 0);
  vec.forEach((v, i) => buf.writeInt8(Math.max(-127, Math.min(127, Math.round(v / scale))), 4 + i));
  return buf.toString("base64");
}

export function validTemplates(templates, { handSide, modelVersion = MODEL.modelVersion }) {
  return (templates ?? []).filter(
    (t) =>
      Array.isArray(t?.vec) &&
      t.vec.length === MODEL.dim &&
      t.model_version === modelVersion &&
      (!handSide || !t.hand_side || t.hand_side === handSide),
  );
}

export function scoreAgainstTemplates(probe, templates) {
  let best = null, index = null;
  templates.forEach((t, i) => {
    const s = cosine(probe, t.vec);
    if (typeof s === "number" && Number.isFinite(s) && (best === null || s > best)) {
      best = s;
      index = i;
    }
  });
  return { best, index };
}

export function matchProbe(probe, templates, { handSide, threshold = MODEL.threshold }) {
  const usable = validTemplates(templates, { handSide });
  if (!usable.length) return { accepted: false, score: null, reason: "no-templates" };
  const { best } = scoreAgainstTemplates(probe, usable);
  return { accepted: best !== null && best >= threshold, score: best, reason: best >= threshold ? "ok" : "below-threshold" };
}

// Exact-replay detector: a re-submitted captured payload has a bit-identical probe.
export const probeHash = (packedB64) => crypto.createHash("sha256").update(String(packedB64)).digest("hex");
