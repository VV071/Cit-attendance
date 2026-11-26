import { FieldValue } from "firebase-admin/firestore";
import { fail } from "./errors.js";
import { acct, openAccount } from "./ledger.js";

export async function registerMerchant(db, uid, { name }) {
  if (typeof name !== "string" || name.trim().length < 2 || name.length > 80) fail("invalid-argument", "shop name required");
  const ref = db.collection("merchants").doc(uid);
  if ((await ref.get()).exists) return (await ref.get()).data();
  const doc = { name: name.trim(), status: "pending", created_at: FieldValue.serverTimestamp() };
  await ref.set(doc);
  return doc;
}

export async function approveMerchant(db, auth, merchantUid) {
  const ref = db.collection("merchants").doc(merchantUid);
  if (!(await ref.get()).exists) fail("not-found", "merchant not found");
  await openAccount(db, acct.merchant(merchantUid), { type: "merchant", owner: merchantUid });
  await ref.update({ status: "active", approved_at: FieldValue.serverTimestamp() });
  const existing = (await auth.getUser(merchantUid)).customClaims ?? {};
  await auth.setCustomUserClaims(merchantUid, { ...existing, merchant: true });
}

// Recorded acceptance of offline overspend risk (worst case = Σ slices − escrow).
export async function acceptOfflineRisk(db, merchantUid, { accepted_by, terms_version }) {
  if (!accepted_by || !terms_version) fail("invalid-argument", "name and terms version required");
  await db.collection("merchants").doc(merchantUid).update({
    risk_acceptance: { accepted_by, terms_version, at: FieldValue.serverTimestamp() },
  });
}

export async function requireActiveMerchant(db, uid) {
  const m = (await db.collection("merchants").doc(uid).get()).data();
  if (m?.status !== "active") fail("permission-denied", "merchant not approved");
  return m;
}

// Terminal = one device of a merchant, identified by its Ed25519 public key.
export async function registerTerminal(db, merchantUid, { public_key, label }) {
  await requireActiveMerchant(db, merchantUid);
  const raw = Buffer.from(String(public_key ?? ""), "base64");
  if (raw.length !== 32) fail("invalid-argument", "public_key must be a raw 32-byte Ed25519 key (base64)");
  const ref = await db.collection("terminals").add({
    merchant_id: merchantUid,
    public_key: raw.toString("base64"),
    label: String(label ?? "Terminal").slice(0, 40),
    last_counter: 0,
    status: "active",
    created_at: FieldValue.serverTimestamp(),
  });
  return { terminal_id: ref.id };
}

export async function requireTerminal(db, merchantUid, terminalId) {
  if (typeof terminalId !== "string" || !/^[A-Za-z0-9_-]{1,128}$/.test(terminalId)) fail("invalid-argument", "terminal_id required");
  const snap = await db.collection("terminals").doc(terminalId).get();
  const t = snap.data();
  if (!t || t.merchant_id !== merchantUid || t.status !== "active") fail("permission-denied", "unknown or inactive terminal");
  return { id: snap.id, ...t };
}
