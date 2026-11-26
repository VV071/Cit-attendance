// Pure-logic tests, no emulator needed (npm run test:unit).
import { test } from "node:test";
import assert from "node:assert/strict";
import crypto from "node:crypto";
import { cosine, encodeEmbeddingInt8, decodeEmbeddingInt8, matchProbe, validTemplates } from "../../src/match.js";
import { hashPin, checkPin, assertPinFormat } from "../../src/pin.js";
import { verifyCheckoutSignature, verifyWebhookSignature } from "../../src/razorpay.js";
import { verifyRecordSignature } from "../../src/offline.js";
import { shortIds } from "../../src/users.js";
import { DEFAULT_LIMITS, MODEL } from "../../src/config.js";

const unit = (v) => { const n = Math.hypot(...v); return v.map((x) => x / n); };
const rand = (seed) => { let s = seed; return () => ((s = (s * 1103515245 + 12345) % 2 ** 31) / 2 ** 31) * 2 - 1; };
const vec = (seed) => { const r = rand(seed); return unit(Array.from({ length: 256 }, r)); };

test("model config carries the v5 FAR-0.1% threshold", () => {
  assert.equal(MODEL.threshold, 0.5508);
  assert.equal(MODEL.modelVersion, "palm_256_l2_fp32_v5");
});

test("int8 embedding round-trip stays above 0.999 cosine", () => {
  const v = vec(7);
  assert.ok(cosine(v, decodeEmbeddingInt8(encodeEmbeddingInt8(v))) > 0.999);
});

test("decode rejects wrong length", () => {
  assert.throws(() => decodeEmbeddingInt8(Buffer.alloc(10).toString("base64")), /bad packed/);
});

test("match filters model version and hand side, scores best template", () => {
  const g = vec(1);
  const t = [
    { vec: vec(99), hand_side: "right", model_version: MODEL.modelVersion },
    { vec: g, hand_side: "right", model_version: MODEL.modelVersion },
    { vec: g, hand_side: "left", model_version: MODEL.modelVersion },
    { vec: g, hand_side: "right", model_version: "old" },
  ];
  assert.equal(validTemplates(t, { handSide: "right" }).length, 2);
  const m = matchProbe(g, t, { handSide: "right" });
  assert.equal(m.accepted, true);
  assert.ok(m.score > 0.99);
  assert.equal(matchProbe(vec(5), t, { handSide: "right" }).accepted, false);
  assert.equal(matchProbe(g, t, { handSide: "left" }).accepted, true);
  assert.equal(matchProbe(g, [], { handSide: "right" }).reason, "no-templates");
});

test("PIN format rejects weak PINs", () => {
  for (const bad of ["123", "1111", "1234", "987654", "12a4", 1234]) assert.throws(() => assertPinFormat(bad));
  assert.doesNotThrow(() => assertPinFormat("4826"));
});

test("PIN check: correct, wrong, lockout after max attempts", async () => {
  const limits = { ...DEFAULT_LIMITS, pin_max_attempts: 3 };
  let secret = await hashPin("4826");
  assert.equal((await checkPin("4826", secret, limits)).ok, true);
  for (let i = 1; i <= 2; i++) {
    const r = await checkPin("0000", secret, limits);
    assert.equal(r.reason, "pin-wrong");
    secret = { ...secret, ...r.updates };
  }
  const locked = await checkPin("0000", secret, limits, 1000);
  assert.equal(locked.reason, "pin-locked");
  secret = { ...secret, ...locked.updates };
  assert.equal((await checkPin("4826", secret, limits, 2000)).reason, "pin-locked", "correct PIN still refused while locked");
  assert.equal((await checkPin("4826", secret, limits, 1000 + 31 * 60_000)).ok, true, "unlocks after lockout window");
});

test("Razorpay checkout and webhook signatures (HMAC-SHA256)", () => {
  const secret = "test_secret";
  const sig = crypto.createHmac("sha256", secret).update("order_A|pay_B").digest("hex");
  assert.equal(verifyCheckoutSignature("order_A", "pay_B", sig, secret), true);
  assert.equal(verifyCheckoutSignature("order_A", "pay_C", sig, secret), false);
  assert.equal(verifyCheckoutSignature("order_A", "pay_B", "short", secret), false);
  const body = Buffer.from('{"event":"payment.captured"}');
  const wsig = crypto.createHmac("sha256", "wh").update(body).digest("hex");
  assert.equal(verifyWebhookSignature(body, wsig, "wh"), true);
  assert.equal(verifyWebhookSignature(Buffer.from("{}"), wsig, "wh"), false);
  assert.equal(verifyWebhookSignature(body, undefined, "wh"), false);
});

test("Ed25519 record signature verification", () => {
  const { publicKey, privateKey } = crypto.generateKeyPairSync("ed25519");
  const raw = Buffer.from(publicKey.export({ format: "jwk" }).x, "base64url").toString("base64");
  const payload = JSON.stringify({ a: 1 });
  const sig = crypto.sign(null, Buffer.from(payload), privateKey).toString("base64");
  assert.equal(verifyRecordSignature(raw, payload, sig), true);
  assert.equal(verifyRecordSignature(raw, payload + " ", sig), false);
  assert.equal(verifyRecordSignature(raw, payload, "AAAA"), false);
  assert.equal(verifyRecordSignature("garbage", payload, sig), false);
});

test("short ids come from the last digits of the phone", () => {
  assert.deepEqual(shortIds("+919876543210"), { short_id4: "3210", short_id6: "543210" });
  assert.throws(() => shortIds("+91 123"));
});
