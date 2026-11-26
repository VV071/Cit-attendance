import { FieldValue } from "firebase-admin/firestore";
import { fail } from "./errors.js";

// Account ids. Balances are integer paise. Only razorpay_clearing may go
// negative: it mirrors money that entered from outside the ledger.
export const acct = {
  wallet: (uid) => `wallet_${uid}`,
  escrow: (uid) => `escrow_${uid}`,
  merchant: (mid) => `merchant_${mid}`,
  razorpay: "razorpay_clearing",
};
const SYSTEM = new Set([acct.razorpay]);

export async function openAccount(db, id, { type, owner }) {
  const ref = db.collection("accounts").doc(id);
  await db.runTransaction(async (t) => {
    if ((await t.get(ref)).exists) return;
    t.set(ref, { type, owner, balance_paise: 0, created_at: FieldValue.serverTimestamp() });
  });
}

/**
 * Post one balanced transfer inside transaction `t`. Every read happens before
 * any write, so callers must finish their own reads first and do their writes
 * after. Idempotent on `id`: a repeat returns { replayed: true, existing } and
 * writes nothing.
 */
export async function postTransfer(t, db, { id, kind, entries, parties = [], meta = {} }) {
  if (!id) fail("internal", "transfer id required");
  if (!entries.length || entries.some((e) => !Number.isSafeInteger(e.delta) || e.delta === 0)) {
    fail("internal", "entries must be non-zero integer paise");
  }
  if (entries.reduce((s, e) => s + e.delta, 0) !== 0) fail("internal", "unbalanced transfer");

  const ledgerRef = db.collection("ledger").doc(id);
  const ids = [...new Set(entries.map((e) => e.account))];
  const [existing, ...accSnaps] = await t.getAll(ledgerRef, ...ids.map((a) => db.collection("accounts").doc(a)));
  if (existing.exists) return { replayed: true, existing: existing.data() };

  const next = {};
  accSnaps.forEach((snap, i) => {
    if (!snap.exists) fail("failed-precondition", `account ${ids[i]} missing`);
    next[ids[i]] = snap.data().balance_paise;
  });
  for (const e of entries) next[e.account] += e.delta;
  for (const a of ids) {
    if (next[a] < 0 && !SYSTEM.has(a)) fail("failed-precondition", "insufficient funds", { account: a });
  }

  for (const a of ids) t.update(db.collection("accounts").doc(a), { balance_paise: next[a] });
  t.create(ledgerRef, { kind, entries, parties, meta, created_at: FieldValue.serverTimestamp() });
  return { replayed: false, balances: next };
}

export async function balanceOf(db, id) {
  const s = await db.collection("accounts").doc(id).get();
  return s.exists ? s.data().balance_paise : 0;
}
