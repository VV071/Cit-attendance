import { FieldValue } from "firebase-admin/firestore";
import { MODEL } from "./config.js";
import { fail } from "./errors.js";
import { acct, openAccount } from "./ledger.js";
import { hashPin, checkPinAtomic } from "./pin.js";

export const CONSENT_VERSION = "2026-11-v1";

export function shortIds(phone) {
  const digits = String(phone ?? "").replace(/\D/g, "");
  if (digits.length < 10) fail("failed-precondition", "a verified phone number is required");
  return { short_id4: digits.slice(-4), short_id6: digits.slice(-6) };
}

export async function ensureUser(db, { uid, phone }) {
  const ref = db.collection("users").doc(uid);
  const snap = await ref.get();
  // A user who erased their data starts over as a fresh account.
  if (!snap.exists || snap.data().status === "deleted") {
    await ref.set({
      phone,
      ...shortIds(phone),
      palm_enrolled: false,
      pin_set: false,
      offline: { enabled: false },
      status: "active",
      created_at: FieldValue.serverTimestamp(),
    });
  }
  await openAccount(db, acct.wallet(uid), { type: "wallet", owner: uid });
  await openAccount(db, acct.escrow(uid), { type: "offline_escrow", owner: uid });
  return (await ref.get()).data();
}

function validateTemplates(templates, handSide) {
  if (!Array.isArray(templates) || templates.length < 2 || templates.length > 6) {
    fail("invalid-argument", "enrollment needs 2-6 pass templates");
  }
  return templates.map((t) => {
    const vec = t?.vec;
    if (!Array.isArray(vec) || vec.length !== MODEL.dim || !vec.every(Number.isFinite)) {
      fail("invalid-argument", "template must be 256 finite floats");
    }
    const norm = Math.sqrt(vec.reduce((s, v) => s + v * v, 0));
    if (Math.abs(norm - 1) > 0.05) fail("invalid-argument", "template is not L2-normalised");
    if (t.model_version !== MODEL.modelVersion) fail("failed-precondition", "model version mismatch");
    return {
      vec,
      hand_side: handSide,
      model_version: MODEL.modelVersion,
      enroll_luma_mean: Number.isFinite(t.enroll_luma_mean) ? t.enroll_luma_mean : null,
    };
  });
}

export async function enrollPalm(db, uid, { templates, hand_side, consent_version }) {
  if (!["left", "right"].includes(hand_side)) fail("invalid-argument", "hand_side must be left or right");
  if (consent_version !== CONSENT_VERSION) fail("failed-precondition", "accept the current biometric consent first");
  const clean = validateTemplates(templates, hand_side);
  const userRef = db.collection("users").doc(uid);
  if (!(await userRef.get()).exists) fail("failed-precondition", "call ensureUser first");
  await db.collection("user_secrets").doc(uid).set({ templates: clean, templates_updated_at: Date.now() }, { merge: true });
  await userRef.update({
    palm_enrolled: true,
    hand_side,
    biometric_consent: { version: consent_version, at: FieldValue.serverTimestamp() },
    template_version: FieldValue.increment(1),
  });
  return { templates: clean.length };
}

export async function setPin(db, uid, { pin, old_pin }, limits) {
  const ref = db.collection("user_secrets").doc(uid);
  const secret = (await ref.get()).data() ?? {};
  if (secret.pin_hash) {
    const res = await checkPinAtomic(db, uid, old_pin, limits);
    if (!res.ok) fail("permission-denied", res.reason);
  }
  await ref.set({ ...(await hashPin(pin)), pin_failures: 0, pin_locked_until: 0 }, { merge: true });
  await db.collection("users").doc(uid).update({ pin_set: true });
  return { ok: true };
}

// DPDP erasure. Money must be withdrawn first; slices are revoked so terminals
// purge the template at their next sync.
export async function deleteMyData(db, uid) {
  // One transaction: a credit landing between the balance check and the
  // erase would otherwise strand money on an anonymised account.
  return db.runTransaction(async (t) => {
    const [wallet, escrow] = await t.getAll(db.collection("accounts").doc(acct.wallet(uid)), db.collection("accounts").doc(acct.escrow(uid)));
    if ((wallet.data()?.balance_paise ?? 0) !== 0 || (escrow.data()?.balance_paise ?? 0) !== 0) {
      fail("failed-precondition", "withdraw or spend your balance before deleting your data");
    }
    const slices = await t.get(db.collection("offline_slices").where("uid", "==", uid).where("status", "==", "active"));
    slices.forEach((s) => t.update(s.ref, { status: "revoked", revoked_reason: "erasure" }));
    t.delete(db.collection("user_secrets").doc(uid));
    t.update(db.collection("users").doc(uid), {
      status: "deleted",
      palm_enrolled: false,
      pin_set: false,
      hand_side: FieldValue.delete(),
      phone: FieldValue.delete(),
      short_id4: FieldValue.delete(),
      short_id6: FieldValue.delete(),
      offline: { enabled: false },
      fcm_token: FieldValue.delete(),
      deleted_at: FieldValue.serverTimestamp(),
    });
    return { ok: true };
  });
}
