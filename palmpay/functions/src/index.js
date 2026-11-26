import { initializeApp } from "firebase-admin/app";
import { getFirestore } from "firebase-admin/firestore";
import { getAuth } from "firebase-admin/auth";
import { getMessaging } from "firebase-admin/messaging";
import { onCall, onRequest, HttpsError } from "firebase-functions/v2/https";
import { onSchedule } from "firebase-functions/v2/scheduler";
import { setGlobalOptions } from "firebase-functions/v2";
import { defineSecret, defineString } from "firebase-functions/params";

import { loadLimits } from "./config.js";
import { PayError } from "./errors.js";
import { acct, openAccount } from "./ledger.js";
import { ensureUser, enrollPalm, setPin, deleteMyData } from "./users.js";
import { registerMerchant, approveMerchant, acceptOfflineRisk, registerTerminal } from "./merchants.js";
import { chargeOnline } from "./payments.js";
import { createTopupOrder, verifyTopup, handleWebhook } from "./razorpay.js";
import { enableOffline, disableOffline, releaseEscrowIfClear, syncOffline } from "./offline.js";

initializeApp();
const db = getFirestore();
const messaging = getMessaging();
setGlobalOptions({ region: "asia-south1", maxInstances: 20 });

const RZP_KEY_ID = defineString("RAZORPAY_KEY_ID", { default: "" });
const RZP_KEY_SECRET = defineSecret("RAZORPAY_KEY_SECRET");
const RZP_WEBHOOK_SECRET = defineSecret("RAZORPAY_WEBHOOK_SECRET");

let systemReady;
const ensureSystem = () =>
  (systemReady ??= openAccount(db, acct.razorpay, { type: "system", owner: "system" }).catch((e) => {
    systemReady = undefined; // don't cache a transient failure for the instance's lifetime
    throw e;
  }));

function customer(req) {
  const a = req.auth;
  if (!a) throw new HttpsError("unauthenticated", "Sign in first.");
  if (!a.token.phone_number) throw new HttpsError("permission-denied", "Customer accounts sign in with a phone number.");
  return { uid: a.uid, phone: a.token.phone_number };
}
function signedInEmail(req) {
  const a = req.auth;
  if (!a) throw new HttpsError("unauthenticated", "Sign in first.");
  if (!a.token.email || !a.token.email_verified) throw new HttpsError("permission-denied", "Verify your email first.");
  return a.uid;
}
function merchant(req) {
  const uid = signedInEmail(req);
  if (req.auth.token.merchant !== true) throw new HttpsError("permission-denied", "Merchant not approved yet.");
  return uid;
}
function admin(req) {
  if (req.auth?.token?.admin !== true) throw new HttpsError("permission-denied", "Admins only.");
}

// Wrap a handler: PayError -> HttpsError, everything else -> opaque internal.
const call = (fn, opts = {}) =>
  onCall({ enforceAppCheck: false, ...opts }, async (req) => {
    try {
      await ensureSystem();
      return await fn(req, req.data ?? {});
    } catch (e) {
      if (e instanceof HttpsError) throw e;
      if (e instanceof PayError) throw new HttpsError(e.code, e.message, e.details);
      console.error(e);
      throw new HttpsError("internal", "Something went wrong.");
    }
  });

// ── Customer ────────────────────────────────────────────────────────────────
export const ensureUserFn = call((req) => ensureUser(db, customer(req)));
export const enrollPalmFn = call((req, d) => enrollPalm(db, customer(req).uid, d));
export const setPinFn = call(async (req, d) => setPin(db, customer(req).uid, d, await loadLimits(db)));
export const deleteMyDataFn = call((req) => deleteMyData(db, customer(req).uid));
export const registerFcmTokenFn = call(async (req, d) => {
  const { uid } = customer(req);
  if (typeof d.token !== "string" || d.token.length > 4096) throw new HttpsError("invalid-argument", "token required");
  await db.collection("users").doc(uid).update({ fcm_token: d.token });
  return { ok: true };
});
export const enableOfflineFn = call(async (req, d) => enableOffline(db, customer(req).uid, d, await loadLimits(db)));
export const disableOfflineFn = call(async (req) => disableOffline(db, customer(req).uid, await loadLimits(db)));

export const createTopupOrderFn = call(
  async (req, d) => createTopupOrder(db, customer(req).uid, d, await loadLimits(db), { keyId: RZP_KEY_ID.value(), keySecret: RZP_KEY_SECRET.value() }),
  { secrets: [RZP_KEY_SECRET] },
);
export const verifyTopupFn = call(
  (req, d) => verifyTopup(db, customer(req).uid, d, { keyId: RZP_KEY_ID.value(), keySecret: RZP_KEY_SECRET.value() }, messaging),
  { secrets: [RZP_KEY_SECRET] },
);

// ── Merchant / terminal ─────────────────────────────────────────────────────
export const registerMerchantFn = call((req, d) => registerMerchant(db, signedInEmail(req), d));
export const acceptOfflineRiskFn = call((req, d) => acceptOfflineRisk(db, merchant(req), d));
export const registerTerminalFn = call((req, d) => registerTerminal(db, merchant(req), d));
export const chargeOnlineFn = call(async (req, d) => chargeOnline(db, merchant(req), d, await loadLimits(db), messaging));
export const syncOfflineFn = call(async (req, d) => syncOffline(db, merchant(req), d, await loadLimits(db), messaging), { timeoutSeconds: 300 });

// ── Admin ───────────────────────────────────────────────────────────────────
export const approveMerchantFn = call(async (req, d) => {
  admin(req);
  await approveMerchant(db, getAuth(), String(d.merchant_uid ?? ""));
  return { ok: true };
});

// ── Razorpay webhook (payment.captured) ─────────────────────────────────────
export const razorpayWebhook = onRequest({ secrets: [RZP_WEBHOOK_SECRET] }, async (req, res) => {
  if (req.method !== "POST") return void res.status(405).send("POST only");
  try {
    await ensureSystem();
    const out = await handleWebhook(db, req.rawBody, req.get("x-razorpay-signature"), RZP_WEBHOOK_SECRET.value(), messaging);
    res.status(out.status).send(out.body);
  } catch (e) {
    console.error("webhook", e);
    res.status(500).send("error"); // Razorpay retries non-2xx
  }
});

// ── Housekeeping: return idle escrow once no slice can still be spent ───────
export const releaseEscrows = onSchedule("every 60 minutes", async () => {
  const limits = await loadLimits(db);
  const q = await db.collection("accounts").where("type", "==", "offline_escrow").where("balance_paise", ">", 0).get();
  for (const a of q.docs) {
    await releaseEscrowIfClear(db, a.data().owner, limits).catch((e) => console.error("release", a.id, e));
  }
});
