// Full-stack check through the Functions emulator: real callables, real auth
// tokens and claims. Run with `npm run test:e2e`.
import { test, before } from "node:test";
import assert from "node:assert/strict";
import crypto from "node:crypto";
import { initializeApp as adminInit } from "firebase-admin/app";
import { getAuth as adminAuth } from "firebase-admin/auth";
import { getFirestore as adminDb } from "firebase-admin/firestore";
import { initializeApp, deleteApp } from "firebase/app";
import { getAuth, connectAuthEmulator, signInWithCustomToken } from "firebase/auth";
import { getFunctions, connectFunctionsEmulator, httpsCallable } from "firebase/functions";
import { getFirestore, connectFirestoreEmulator, doc, getDoc } from "firebase/firestore";
import { encodeEmbeddingInt8 } from "../../src/match.js";
import { acct, openAccount, postTransfer } from "../../src/ledger.js";

const PROJECT = "demo-palmpay";
adminInit({ projectId: PROJECT });
const aAuth = adminAuth(), aDb = adminDb();

const rng = (seed) => { let s = seed >>> 0; return () => ((s = (s * 1664525 + 1013904223) >>> 0) / 2 ** 32) * 2 - 1; };
const unit = (v) => { const n = Math.hypot(...v); return v.map((x) => x / n); };
const palm = unit(Array.from({ length: 256 }, rng(42)));
const capture = (seed) => { const r = rng(seed); return unit(palm.map((x) => x + 0.05 * r())); };

async function client(uid, claims) {
  const app = initializeApp({ apiKey: "demo", projectId: PROJECT, appId: "demo" }, `c_${uid}_${Date.now()}`);
  const auth = getAuth(app);
  connectAuthEmulator(auth, "http://127.0.0.1:9199", { disableWarnings: true });
  const fns = getFunctions(app, "asia-south1");
  connectFunctionsEmulator(fns, "127.0.0.1", 5011);
  const fs = getFirestore(app);
  connectFirestoreEmulator(fs, "127.0.0.1", 8085);
  await signInWithCustomToken(auth, await aAuth.createCustomToken(uid, claims));
  const call = async (name, data) => (await httpsCallable(fns, name)(data)).data;
  return { app, auth, fs, call };
}

const code = async (p) => { try { await p; return "ok"; } catch (e) { return e.code; } };

let cust, shop, terminalId, priv;
before(async () => {
  await aAuth.createUser({ uid: "cust1", phoneNumber: "+919876543210" }).catch(() => {});
  await aAuth.createUser({ uid: "shop1", email: "shop@example.test", emailVerified: true }).catch(() => {});
  cust = await client("cust1");
  shop = await client("shop1");
});

test("customer onboarding: ensureUser, enrol, PIN", async () => {
  const u = await cust.call("ensureUserFn");
  assert.equal(u.short_id4, "3210");
  const templates = [1, 2, 3, 4].map((i) => ({ vec: capture(100 + i), model_version: "palm_256_l2_fp32_v5" }));
  assert.equal((await cust.call("enrollPalmFn", { templates, hand_side: "right", consent_version: "2026-11-v1" })).templates, 4);
  assert.deepEqual(await cust.call("setPinFn", { pin: "4826" }), { ok: true });
  // fund the wallet as if a Razorpay top-up landed
  await openAccount(aDb, acct.razorpay, { type: "system", owner: "system" });
  await aDb.runTransaction((t) => postTransfer(t, aDb, {
    id: `e2e_${Date.now()}`, kind: "topup", parties: ["cust1"],
    entries: [{ account: acct.razorpay, delta: -300_000 }, { account: acct.wallet("cust1"), delta: 300_000 }],
  }));
  const w = await getDoc(doc(cust.fs, "accounts/wallet_cust1"));
  assert.equal(w.data().balance_paise, 300_000, "owner can read own wallet via rules");
});

test("role checks: customers cannot charge, unapproved shops cannot register terminals", async () => {
  assert.equal(await code(cust.call("chargeOnlineFn", {})), "functions/permission-denied");
  assert.equal(await code(shop.call("enrollPalmFn", {})), "functions/permission-denied");
  await shop.call("registerMerchantFn", { name: "E2E Stores" });
  assert.equal(await code(shop.call("registerTerminalFn", { public_key: "x" })), "functions/permission-denied");
});

test("approval sets the merchant claim; terminal registers with its Ed25519 key", async () => {
  const { approveMerchant } = await import("../../src/merchants.js");
  await approveMerchant(aDb, aAuth, "shop1");
  await shop.auth.currentUser.getIdToken(true);
  const kp = crypto.generateKeyPairSync("ed25519");
  priv = kp.privateKey;
  const raw = Buffer.from(kp.publicKey.export({ format: "jwk" }).x, "base64url").toString("base64");
  terminalId = (await shop.call("registerTerminalFn", { public_key: raw, label: "E2E" })).terminal_id;
  assert.ok(terminalId);
});

test("online palm payment, then palm + PIN above ₹500", async () => {
  const base = { terminal_id: terminalId, short_id: "3210" };
  const r1 = await shop.call("chargeOnlineFn", { ...base, amount_paise: 25_000, probe: encodeEmbeddingInt8(capture(7)), idempotency_key: crypto.randomUUID() });
  assert.equal(r1.status, "approved");
  const r2 = await shop.call("chargeOnlineFn", { ...base, amount_paise: 80_000, probe: encodeEmbeddingInt8(capture(8)), idempotency_key: crypto.randomUUID() });
  assert.equal(r2.reason, "pin-required");
  const r3 = await shop.call("chargeOnlineFn", { ...base, amount_paise: 80_000, pin: "4826", probe: encodeEmbeddingInt8(capture(9)), idempotency_key: crypto.randomUUID() });
  assert.equal(r3.status, "approved");
  assert.equal(r3.factor, "palm+pin");
});

test("offline: enable, sync slice, signed record settles, alert delivered", async () => {
  await cust.call("enableOfflineFn", { target_paise: 100_000, consent_version: "2026-11-offline-v1" });
  const s1 = await shop.call("syncOfflineFn", { terminal_id: terminalId, records: [] });
  const slice = s1.slices.find((s) => s.uid === "cust1");
  assert.ok(slice, "slice issued after a prior online payment at this shop");
  assert.equal(s1.model.threshold, 0.5508);
  const payload = JSON.stringify({
    v: 1, terminal_id: terminalId, counter: 1, txn_id: crypto.randomUUID(), created_at: Date.now(),
    slice_id: slice.slice_id, uid: "cust1", amount_paise: 30_000, hand_side: "right", probe: encodeEmbeddingInt8(capture(11)),
  });
  const signature = crypto.sign(null, Buffer.from(payload), priv).toString("base64");
  const s2 = await shop.call("syncOfflineFn", { terminal_id: terminalId, records: [{ payload, signature }] });
  assert.equal(s2.results[0].status, "settled");
  const escrow = await getDoc(doc(cust.fs, "accounts/escrow_cust1"));
  assert.equal(escrow.data().balance_paise, 70_000);
  const alerts = await aDb.collection("notifications").where("uid", "==", "cust1").get();
  assert.ok(alerts.docs.some((d) => d.data().title === "Offline payment settled"));
});

test("books balance across the whole run", async () => {
  const all = await aDb.collection("accounts").get();
  assert.equal(all.docs.reduce((s, d) => s + d.data().balance_paise, 0), 0);
  await Promise.all([deleteApp(cust.app), deleteApp(shop.app)]);
});
