import crypto from "node:crypto";
import { initializeApp, getApps } from "firebase-admin/app";
import { getFirestore } from "firebase-admin/firestore";
import { DEFAULT_LIMITS, MODEL } from "../src/config.js";
import { acct, openAccount, postTransfer } from "../src/ledger.js";
import { ensureUser, enrollPalm, setPin, CONSENT_VERSION } from "../src/users.js";
import { registerMerchant, approveMerchant, registerTerminal } from "../src/merchants.js";
import { encodeEmbeddingInt8 } from "../src/match.js";

export const PROJECT = "demo-palmpay";
if (!process.env.FIRESTORE_EMULATOR_HOST) throw new Error("run via `npm test` (needs the Firestore emulator)");
if (!getApps().length) initializeApp({ projectId: PROJECT });
export const db = getFirestore();
export const limits = { ...DEFAULT_LIMITS };

export async function resetDb() {
  const res = await fetch(`http://${process.env.FIRESTORE_EMULATOR_HOST}/emulator/v1/projects/${PROJECT}/databases/(default)/documents`, { method: "DELETE" });
  if (!res.ok) throw new Error(`reset failed ${res.status}`);
  await openAccount(db, acct.razorpay, { type: "system", owner: "system" });
}

// Deterministic synthetic palms: a genuine identity is a fixed unit vector;
// captures are that vector plus noise, re-normalised.
function rng(seed) {
  let s = seed >>> 0;
  return () => ((s = (s * 1664525 + 1013904223) >>> 0) / 2 ** 32) * 2 - 1;
}
export const unit = (v) => {
  const n = Math.sqrt(v.reduce((a, x) => a + x * x, 0));
  return v.map((x) => x / n);
};
export const identity = (seed) => {
  const r = rng(seed);
  return unit(Array.from({ length: MODEL.dim }, r));
};
export const capture = (id, seed, noise = 0.2) => {
  const r = rng(seed);
  return unit(id.map((x) => x + (noise * r()) / Math.sqrt(MODEL.dim) * 4));
};
export const packed = (vec) => encodeEmbeddingInt8(vec);

export const templatesFor = (id) =>
  [1, 2, 3, 4].map((i) => ({ vec: capture(id, 1000 + i), model_version: MODEL.modelVersion, enroll_luma_mean: 120 }));

export async function makeUser({ uid, phone, seed, wallet = 0, pin = "4826" }) {
  await ensureUser(db, { uid, phone });
  const id = identity(seed);
  await enrollPalm(db, uid, { templates: templatesFor(id), hand_side: "right", consent_version: CONSENT_VERSION });
  if (pin) await setPin(db, uid, { pin }, limits);
  if (wallet) await fund(uid, wallet);
  return { uid, id };
}

export async function fund(uid, amount) {
  await db.runTransaction((t) =>
    postTransfer(t, db, {
      id: `test_fund_${uid}_${crypto.randomUUID()}`,
      kind: "topup",
      entries: [{ account: acct.razorpay, delta: -amount }, { account: acct.wallet(uid), delta: amount }],
      parties: [uid],
    }),
  );
}

const fakeAuth = { getUser: async () => ({ customClaims: {} }), setCustomUserClaims: async () => {} };

export async function makeMerchant(uid, name = "Test Shop") {
  await registerMerchant(db, uid, { name });
  await approveMerchant(db, fakeAuth, uid);
  return uid;
}

export async function makeTerminal(merchantUid) {
  const { publicKey, privateKey } = crypto.generateKeyPairSync("ed25519");
  const raw = Buffer.from(publicKey.export({ format: "jwk" }).x, "base64url").toString("base64");
  const { terminal_id } = await registerTerminal(db, merchantUid, { public_key: raw, label: "T" });
  let counter = 0;
  const sign = (payload) => crypto.sign(null, Buffer.from(payload), privateKey).toString("base64");
  return {
    id: terminal_id,
    record(fields) {
      const payload = JSON.stringify({ v: 1, terminal_id, counter: ++counter, txn_id: crypto.randomUUID(), created_at: Date.now(), hand_side: "right", ...fields });
      return { payload, signature: sign(payload) };
    },
    sign,
  };
}

export const key = () => crypto.randomUUID();

export async function sumAllBalances() {
  const all = await db.collection("accounts").get();
  return all.docs.reduce((s, d) => s + d.data().balance_paise, 0);
}
