import crypto from "node:crypto";
import { FieldValue } from "firebase-admin/firestore";
import { fail, requirePaise } from "./errors.js";
import { acct, postTransfer } from "./ledger.js";
import { decodeEmbeddingInt8, matchProbe, probeHash } from "./match.js";
import { MODEL } from "./config.js";
import { requireActiveMerchant, requireTerminal } from "./merchants.js";
import { notify, rupees } from "./notify.js";

export const OFFLINE_CONSENT_VERSION = "2026-11-offline-v1";
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const CLOCK_SKEW_MS = 10 * 60_000;
const DOC_ID_RE = /^[A-Za-z0-9_-]{1,128}$/; // ids end up in doc paths: no "/" or ".."

// ── Customer side ────────────────────────────────────────────────────────────

/** Turn on (or refill) offline mode: move wallet money into escrow up to `target_paise`. */
export async function enableOffline(db, uid, { target_paise, consent_version }, limits) {
  const target = requirePaise(target_paise, "target_paise");
  if (target > limits.offline_total_paise) fail("invalid-argument", `offline balance is capped at ${rupees(limits.offline_total_paise)}`);
  if (consent_version !== OFFLINE_CONSENT_VERSION) fail("failed-precondition", "accept the current offline-mode consent first");
  const userRef = db.collection("users").doc(uid);
  return db.runTransaction(async (t) => {
    const user = (await t.get(userRef)).data();
    if (!user?.palm_enrolled) fail("failed-precondition", "enrol your palm first");
    const escrow = (await t.get(db.collection("accounts").doc(acct.escrow(uid)))).data()?.balance_paise ?? 0;
    const delta = target - escrow;
    if (delta > 0) {
      await postTransfer(t, db, {
        id: `escrow_in_${uid}_${crypto.randomUUID()}`,
        kind: "offline_fund",
        entries: [{ account: acct.wallet(uid), delta: -delta }, { account: acct.escrow(uid), delta }],
        parties: [uid],
      });
    }
    t.update(userRef, {
      offline: { enabled: true, consent_version, consent_at: FieldValue.serverTimestamp(), target_paise: target },
    });
    return { escrow_paise: Math.max(escrow, target) };
  });
}

export async function disableOffline(db, uid, limits, now = Date.now()) {
  const slices = await db.collection("offline_slices").where("uid", "==", uid).where("status", "==", "active").get();
  const batch = db.batch();
  slices.forEach((s) => batch.update(s.ref, { status: "revoked", revoked_at: now }));
  batch.update(db.collection("users").doc(uid), { "offline.enabled": false, "offline.disabled_at": FieldValue.serverTimestamp() });
  await batch.commit();
  return releaseEscrowIfClear(db, uid, limits, now);
}

/**
 * Escrow goes back to the wallet only when no terminal can still hold a
 * spendable slice: every slice is closed, or past expiry + late-sync grace.
 */
export async function releaseEscrowIfClear(db, uid, limits, now = Date.now()) {
  const graceMs = limits.late_sync_grace_hours * 3_600_000;
  return db.runTransaction(async (t) => {
    const user = (await t.get(db.collection("users").doc(uid))).data();
    if (user?.offline?.enabled) return { released: 0, reason: "offline-enabled" };
    const open = await t.get(db.collection("offline_slices").where("uid", "==", uid).where("status", "in", ["active", "revoked"]));
    const pending = open.docs.filter((s) => s.data().expires_at + graceMs > now);
    if (pending.length) return { released: 0, reason: "slices-outstanding", pending: pending.length };
    const escrow = (await t.get(db.collection("accounts").doc(acct.escrow(uid)))).data()?.balance_paise ?? 0;
    if (escrow > 0) {
      await postTransfer(t, db, {
        id: `escrow_out_${uid}_${crypto.randomUUID()}`,
        kind: "offline_release",
        entries: [{ account: acct.escrow(uid), delta: -escrow }, { account: acct.wallet(uid), delta: escrow }],
        parties: [uid],
      });
    }
    open.docs.forEach((s) => t.update(s.ref, { status: "closed", closed_reason: "expired" }));
    return { released: escrow };
  });
}

// ── Terminal side ────────────────────────────────────────────────────────────

function publicKeyFromRaw(b64) {
  const x = Buffer.from(b64, "base64").toString("base64url");
  return crypto.createPublicKey({ key: { kty: "OKP", crv: "Ed25519", x }, format: "jwk" });
}

export function verifyRecordSignature(publicKeyB64, payload, signatureB64) {
  try {
    return crypto.verify(null, Buffer.from(payload, "utf8"), publicKeyFromRaw(publicKeyB64), Buffer.from(String(signatureB64), "base64"));
  } catch {
    return false;
  }
}

/** Settle one signed offline record. Returns { status, reason? }. */
async function settleRecord(db, terminalId, merchant, merchantUid, rec, limits, now) {
  let p;
  try {
    p = JSON.parse(rec.payload);
  } catch {
    return { status: "rejected", reason: "bad-payload" };
  }
  const termRef = db.collection("terminals").doc(terminalId);
  const pubKey = (await termRef.get()).data().public_key;
  if (!verifyRecordSignature(pubKey, rec.payload, rec.signature)) return { status: "rejected", reason: "bad-signature" };
  if (
    p.v !== 1 || p.terminal_id !== terminalId || !UUID_RE.test(String(p.txn_id)) || !Number.isSafeInteger(p.counter) ||
    !DOC_ID_RE.test(String(p.slice_id)) || !DOC_ID_RE.test(String(p.uid))
  ) {
    return { status: "rejected", reason: "bad-payload" };
  }

  const txRef = db.collection("offline_txns").doc(p.txn_id);
  const hash = probeHash(p.probe);
  let probe;
  try {
    probe = decodeEmbeddingInt8(p.probe);
  } catch {
    probe = null;
  }

  // If the terminal tried online first and fell back, the same key links both
  // attempts; a lost-response online success must not be charged again.
  const onlineRef = db.collection("payments").doc(`online_${/^[0-9a-f-]{16,64}$/i.test(String(p.online_key)) ? p.online_key : "none"}`);

  return db.runTransaction(async (t) => {
    const [term, existing, slice, secret, hashDoc, online] = await t.getAll(
      termRef,
      txRef,
      db.collection("offline_slices").doc(String(p.slice_id)),
      db.collection("user_secrets").doc(String(p.uid)),
      db.collection("probe_hashes").doc(hash),
      onlineRef,
    );
    if (existing.exists) return { status: "duplicate", txn_id: p.txn_id, counter: p.counter };
    const lastCounter = term.data().last_counter ?? 0;
    if (p.counter <= lastCounter) return { status: "rejected", reason: "counter-rollback" };

    const quarantine = (reason) => {
      t.update(termRef, { last_counter: p.counter });
      t.create(txRef, { ...p, probe: null, terminal_id: terminalId, merchant_id: merchantUid, status: "quarantined", reason, received_at: now });
      return { status: "quarantined", reason, txn_id: p.txn_id, counter: p.counter };
    };

    if (online.exists && online.data().result?.status === "approved") return quarantine("already-paid-online");
    const s = slice.data();
    if (!s || s.terminal_id !== terminalId || s.uid !== p.uid) return quarantine("unknown-slice");
    if (!Number.isSafeInteger(p.amount_paise) || p.amount_paise <= 0 || p.amount_paise > limits.offline_per_txn_paise) return quarantine("over-per-txn-limit");
    if (!Number.isSafeInteger(p.created_at) || p.created_at > s.expires_at || p.created_at < s.issued_at - CLOCK_SKEW_MS || p.created_at > now + CLOCK_SKEW_MS) {
      return quarantine("outside-slice-window");
    }
    if (s.spent_paise + p.amount_paise > s.amount_paise) return quarantine("slice-exceeded");
    if (!probe) return quarantine("bad-probe");
    if (hashDoc.exists) return quarantine("replayed-probe");
    const m = matchProbe(probe, secret.data()?.templates, { handSide: p.hand_side });
    if (!m.accepted) return quarantine("palm-not-matched");

    // Escrow first, then wallet; anything left is an overspend shortfall the
    // merchant accepted (only possible when overcommit > 1).
    const accts = await t.getAll(db.collection("accounts").doc(acct.escrow(p.uid)), db.collection("accounts").doc(acct.wallet(p.uid)));
    const fromEscrow = Math.min(accts[0].data()?.balance_paise ?? 0, p.amount_paise);
    const fromWallet = Math.min(accts[1].data()?.balance_paise ?? 0, p.amount_paise - fromEscrow);
    const shortfall = p.amount_paise - fromEscrow - fromWallet;
    const collected = fromEscrow + fromWallet;
    const entries = [];
    if (fromEscrow) entries.push({ account: acct.escrow(p.uid), delta: -fromEscrow });
    if (fromWallet) entries.push({ account: acct.wallet(p.uid), delta: -fromWallet });
    if (collected) {
      entries.push({ account: acct.merchant(merchantUid), delta: collected });
      await postTransfer(t, db, {
        id: `offline_${p.txn_id}`,
        kind: "palm_offline",
        entries,
        parties: [p.uid, merchantUid],
        meta: { terminal_id: terminalId, merchant_name: merchant.name, counter: p.counter, offline_created_at: p.created_at, shortfall_paise: shortfall },
      });
    }
    const late = now > s.expires_at + limits.late_sync_grace_hours * 3_600_000;
    t.update(termRef, { last_counter: p.counter, last_sync_at: now });
    t.update(slice.ref, { spent_paise: s.spent_paise + p.amount_paise });
    t.create(db.collection("probe_hashes").doc(hash), { txn_id: p.txn_id, at: now });
    t.create(txRef, {
      ...p, probe: null, terminal_id: terminalId, merchant_id: merchantUid, score: m.score,
      status: shortfall ? "settled_shortfall" : "settled", collected_paise: collected, shortfall_paise: shortfall, late, received_at: now,
    });
    return { status: shortfall ? "settled_shortfall" : "settled", txn_id: p.txn_id, counter: p.counter, uid: p.uid, amount: p.amount_paise };
  });
}

/** Fresh slices for one terminal. Per-user transaction so concurrent syncs cannot over-allocate. */
async function issueSlices(db, terminalId, merchantUid, merchant, limits, now) {
  const graceMs = limits.late_sync_grace_hours * 3_600_000;
  const overcommit = merchant.risk_acceptance ? Math.max(1, limits.overcommit) : 1;
  const old = await db.collection("offline_slices").where("terminal_id", "==", terminalId).where("status", "in", ["active", "revoked"]).get();
  const closeBatch = db.batch();
  old.forEach((s) => closeBatch.update(s.ref, { status: "closed", closed_reason: "resynced", closed_at: now }));
  await closeBatch.commit();

  const customers = await db.collection("merchant_customers").where("merchant_id", "==", merchantUid).get();
  const issueFor = (uid) =>
    db.runTransaction(async (t) => {
      const [userSnap, secretSnap, escrowSnap] = await t.getAll(
        db.collection("users").doc(uid),
        db.collection("user_secrets").doc(uid),
        db.collection("accounts").doc(acct.escrow(uid)),
      );
      const u = userSnap.data();
      if (!u || u.status !== "active" || !u.palm_enrolled || !u.offline?.enabled) return null;
      const templates = secretSnap.data()?.templates ?? [];
      if (!templates.length) return null;
      const others = await t.get(db.collection("offline_slices").where("uid", "==", uid).where("status", "in", ["active", "revoked"]));
      const outstanding = others.docs
        .map((d) => d.data())
        .filter((s) => s.expires_at + graceMs > now)
        .reduce((sum, s) => sum + (s.amount_paise - s.spent_paise), 0);
      const escrow = escrowSnap.data()?.balance_paise ?? 0;
      const amount = Math.min(limits.slice_max_paise, Math.floor(escrow * overcommit) - outstanding);
      if (amount < 100) return null;
      const ref = db.collection("offline_slices").doc();
      const doc = {
        uid, terminal_id: terminalId, merchant_id: merchantUid, amount_paise: amount, spent_paise: 0,
        issued_at: now, expires_at: now + limits.slice_ttl_hours * 3_600_000, status: "active",
        overcommitted: amount > escrow - outstanding,
      };
      t.create(ref, doc);
      return {
        slice_id: ref.id, uid, short_id4: u.short_id4, short_id6: u.short_id6, hand_side: u.hand_side,
        templates: templates.map((x) => ({ vec: x.vec, hand_side: x.hand_side, model_version: x.model_version })),
        amount_paise: amount, per_txn_max_paise: limits.offline_per_txn_paise,
        issued_at: doc.issued_at, expires_at: doc.expires_at,
        purge_at: now + limits.template_ttl_days * 86_400_000,
      };
    });
  const out = [];
  const uids = customers.docs.map((c) => c.data().uid);
  // ponytail: chunked parallelism (10 at a time); a merchant with very many past
  // customers wants a prefilter on offline-enabled users instead.
  for (let i = 0; i < uids.length; i += 10) {
    out.push(...(await Promise.all(uids.slice(i, i + 10).map(issueFor))).filter(Boolean));
  }
  return out;
}

/**
 * Terminal sync: settle queued signed records (in counter order), then hand
 * back a fresh slice set. Anything not in `slices` must be purged by the terminal.
 */
export async function syncOffline(db, merchantUid, { terminal_id, records = [], has_more = false }, limits, messaging = null, now = Date.now()) {
  const merchant = await requireActiveMerchant(db, merchantUid);
  await requireTerminal(db, merchantUid, terminal_id);
  if (!Array.isArray(records) || records.length > 500) fail("invalid-argument", "records must be an array of at most 500");

  const parsed = records.map((r) => {
    let counter = Infinity;
    try { counter = JSON.parse(r.payload).counter; } catch { /* bad payload sorts last */ }
    return { r, counter };
  }).sort((a, b) => a.counter - b.counter);

  const results = [];
  for (const { r } of parsed) {
    const res = await settleRecord(db, terminal_id, merchant, merchantUid, r, limits, now);
    results.push(res);
    if (res.status.startsWith("settled")) {
      await notify(db, res.uid, {
        title: "Offline payment settled",
        body: `${rupees(res.amount)} paid to ${merchant.name} (offline)`,
        data: { txn_id: res.txn_id },
      }, messaging);
    }
  }

  // While the terminal still holds unsent records, its current slices are
  // still being spent against: keep them (slices: null) until the queue drains.
  const slices = has_more === true ? null : await issueSlices(db, terminal_id, merchantUid, merchant, limits, now);
  return {
    results: results.map(({ uid, amount, ...rest }) => rest),
    slices,
    limits: { per_txn_paise: limits.offline_per_txn_paise },
    model: { threshold: MODEL.threshold, model_version: MODEL.modelVersion },
    server_time: now,
  };
}
