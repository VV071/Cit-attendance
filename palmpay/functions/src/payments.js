import { FieldValue } from "firebase-admin/firestore";
import { fail, requirePaise } from "./errors.js";
import { acct, postTransfer } from "./ledger.js";
import { decodeEmbeddingInt8, matchProbe, probeHash } from "./match.js";
import { checkPinAtomic } from "./pin.js";
import { requireActiveMerchant, requireTerminal } from "./merchants.js";
import { notify, rupees } from "./notify.js";

const KEY_RE = /^[0-9a-f-]{16,64}$/i;

/** Short ID (4 or 6 digits) -> exactly one active user, else a typed decline. */
export async function resolveShortId(db, shortId) {
  const s = String(shortId ?? "");
  const field = /^\d{4}$/.test(s) ? "short_id4" : /^\d{6}$/.test(s) ? "short_id6" : null;
  if (!field) fail("invalid-argument", "short_id must be 4 or 6 digits");
  const q = await db.collection("users").where(field, "==", s).where("status", "==", "active").limit(3).get();
  if (q.empty) return { error: "unknown-id" };
  if (q.size > 1) return { error: field === "short_id4" ? "need-more-digits" : "ambiguous-id" };
  return { uid: q.docs[0].id, user: q.docs[0].data() };
}

/**
 * Face-to-face online charge from a registered terminal.
 * ≤ online_palm_only_max: palm only. Above: palm + PIN.
 * Returns { status: "approved" | "declined", ... } — declines are data, not errors,
 * so the terminal can show them.
 */
export async function chargeOnline(db, merchantUid, req, limits, messaging = null) {
  const amount = requirePaise(req.amount_paise);
  if (amount > limits.online_per_txn_max_paise) fail("invalid-argument", "amount over per-transaction limit");
  if (!KEY_RE.test(String(req.idempotency_key ?? ""))) fail("invalid-argument", "idempotency_key required");
  const merchant = await requireActiveMerchant(db, merchantUid);
  const terminal = await requireTerminal(db, merchantUid, req.terminal_id);
  const txnId = `online_${req.idempotency_key}`;

  const prior = await db.collection("payments").doc(txnId).get();
  if (prior.exists) return prior.data().result;

  const who = await resolveShortId(db, req.short_id);
  if (who.error) return { status: "declined", reason: who.error };
  const { uid, user } = who;
  if (!user.palm_enrolled) return { status: "declined", reason: "not-enrolled" };

  const probe = decodeEmbeddingInt8(req.probe);
  const hash = probeHash(req.probe);
  const secretRef = db.collection("user_secrets").doc(uid);
  const secret = (await secretRef.get()).data() ?? {};
  const match = matchProbe(probe, secret.templates, { handSide: req.hand_side });
  if (!match.accepted) {
    await db.collection("match_attempts").add({ uid, merchant_id: merchantUid, terminal_id: terminal.id, score: match.score, reason: match.reason, at: FieldValue.serverTimestamp() });
    return { status: "declined", reason: "palm-not-matched" };
  }

  const needsPin = amount > limits.online_palm_only_max_paise;
  if (needsPin) {
    if (!user.pin_set) return { status: "declined", reason: "pin-not-set" };
    if (!req.pin) return { status: "declined", reason: "pin-required" };
    const res = await checkPinAtomic(db, uid, req.pin, limits);
    if (!res.ok) return { status: "declined", reason: res.reason };
  }

  const result = await db.runTransaction(async (t) => {
    const hashRef = db.collection("probe_hashes").doc(hash);
    const payRef = db.collection("payments").doc(txnId);
    const [paid, used] = await t.getAll(payRef, hashRef);
    if (paid.exists) return { ...paid.data().result, replay: true }; // concurrent retry of the same key
    if (used.exists) return { status: "declined", reason: "replayed-probe" };
    const tr = await postTransfer(t, db, {
      id: txnId,
      kind: "palm_online",
      entries: [
        { account: acct.wallet(uid), delta: -amount },
        { account: acct.merchant(merchantUid), delta: amount },
      ],
      parties: [uid, merchantUid],
      meta: { terminal_id: terminal.id, merchant_name: merchant.name, factor: needsPin ? "palm+pin" : "palm", score: match.score },
    }).catch((e) => {
      if (e.code === "failed-precondition" && e.message === "insufficient funds") return { insufficient: true };
      throw e;
    });
    if (tr.insufficient) return { status: "declined", reason: "insufficient-funds" };
    if (tr.replayed) return { status: "approved", txn_id: txnId, amount_paise: amount, factor: needsPin ? "palm+pin" : "palm", replay: true };
    const out = { status: "approved", txn_id: txnId, amount_paise: amount, factor: needsPin ? "palm+pin" : "palm" };
    t.create(hashRef, { txn_id: txnId, at: FieldValue.serverTimestamp() });
    t.set(db.collection("merchant_customers").doc(`${merchantUid}_${uid}`), { merchant_id: merchantUid, uid, last_paid_at: FieldValue.serverTimestamp() }, { merge: true });
    t.set(db.collection("payments").doc(txnId), { result: out, uid, merchant_id: merchantUid, at: FieldValue.serverTimestamp() });
    return out;
  });

  if (result.replay) {
    delete result.replay;
    return result;
  }
  if (result.status === "approved") {
    await notify(db, uid, { title: "Payment made", body: `${rupees(amount)} paid to ${merchant.name}`, data: { txn_id: txnId } }, messaging);
  }
  return result;
}
