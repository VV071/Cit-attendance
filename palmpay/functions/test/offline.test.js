import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { db, limits, resetDb, makeUser, makeMerchant, makeTerminal, capture, identity, packed, key, sumAllBalances } from "./helpers.js";
import { chargeOnline } from "../src/payments.js";
import { enableOffline, disableOffline, releaseEscrowIfClear, syncOffline, OFFLINE_CONSENT_VERSION } from "../src/offline.js";
import { acceptOfflineRisk } from "../src/merchants.js";
import { acct, balanceOf } from "../src/ledger.js";

let user, seed = 1;
const probe = () => packed(capture(user.id, 5000 + seed++));

async function payOnlineOnce(merchant, term) {
  const r = await chargeOnline(db, merchant, {
    terminal_id: term.id, amount_paise: 100, short_id: "3210", probe: probe(), hand_side: "right", idempotency_key: key(),
  }, limits);
  assert.equal(r.status, "approved");
}

const sync = (merchant, term, records = [], lim = limits, now) => syncOffline(db, merchant, { terminal_id: term.id, records }, lim, null, now);
const sliceFor = (res) => res.slices.find((s) => s.uid === "u1");
const spend = (term, slice, amount, extra = {}) =>
  term.record({ slice_id: slice.slice_id, uid: "u1", amount_paise: amount, probe: probe(), ...extra });

beforeEach(async () => {
  await resetDb();
  user = await makeUser({ uid: "u1", phone: "+919876543210", seed: 21, wallet: 500_000 });
  await makeMerchant("m1", "Kirana");
});

test("enable offline: consent required, ₹2,000 cap, wallet -> escrow, refill tops up to target", async () => {
  await assert.rejects(enableOffline(db, "u1", { target_paise: 100_000, consent_version: "old" }, limits), /consent/);
  await assert.rejects(enableOffline(db, "u1", { target_paise: 200_001, consent_version: OFFLINE_CONSENT_VERSION }, limits), /capped/);
  await enableOffline(db, "u1", { target_paise: 200_000, consent_version: OFFLINE_CONSENT_VERSION }, limits);
  assert.equal(await balanceOf(db, acct.escrow("u1")), 200_000);
  assert.equal(await balanceOf(db, acct.wallet("u1")), 300_000);
  await enableOffline(db, "u1", { target_paise: 200_000, consent_version: OFFLINE_CONSENT_VERSION }, limits);
  assert.equal(await balanceOf(db, acct.escrow("u1")), 200_000, "refill is to-target, not additive");
  assert.equal(await sumAllBalances(), 0);
});

test("slices go only to shops the customer has paid online before, and only with consent", async () => {
  const t = await makeTerminal("m1");
  await enableOffline(db, "u1", { target_paise: 200_000, consent_version: OFFLINE_CONSENT_VERSION }, limits);
  assert.equal((await sync("m1", t)).slices.length, 0, "no prior online payment at this shop");
  await payOnlineOnce("m1", t);
  const s = sliceFor(await sync("m1", t));
  assert.equal(s.amount_paise, 100_000, "slice capped at slice_max");
  assert.equal(s.templates.length, 4);
  assert.equal(s.short_id4, "3210");
  assert.ok(s.purge_at > s.expires_at);
  await disableOffline(db, "u1", limits);
  assert.equal((await sync("m1", t)).slices.length, 0, "consent withdrawn -> terminal must purge");
});

test("offline spend settles escrow -> merchant with a delayed alert", async () => {
  const t = await makeTerminal("m1");
  await payOnlineOnce("m1", t);
  await enableOffline(db, "u1", { target_paise: 200_000, consent_version: OFFLINE_CONSENT_VERSION }, limits);
  const s = sliceFor(await sync("m1", t));
  const res = await sync("m1", t, [spend(t, s, 30_000), spend(t, s, 20_000)]);
  assert.deepEqual(res.results.map((r) => r.status), ["settled", "settled"]);
  assert.equal(await balanceOf(db, acct.escrow("u1")), 150_000);
  assert.equal(await balanceOf(db, acct.merchant("m1")), 50_100);
  const alerts = await db.collection("notifications").where("uid", "==", "u1").get();
  assert.equal(alerts.docs.filter((d) => d.data().title === "Offline payment settled").length, 2);
  assert.equal(await sumAllBalances(), 0);
});

test("double spend across 5 offline terminals: total settled never exceeds escrow (zero loss)", async () => {
  const terms = [];
  for (let i = 0; i < 5; i++) terms.push(await makeTerminal("m1"));
  await payOnlineOnce("m1", terms[0]);
  await enableOffline(db, "u1", { target_paise: 200_000, consent_version: OFFLINE_CONSENT_VERSION }, limits);
  const slices = [];
  for (const t of terms) slices.push(sliceFor(await sync("m1", t)));
  const issued = slices.filter(Boolean).reduce((s, x) => s + x.amount_paise, 0);
  assert.ok(issued <= 200_000, `issued ${issued} must not exceed escrow`);

  // Every terminal goes offline and tries to spend the maximum it was given (and more).
  const results = [];
  for (let i = 0; i < 5; i++) {
    const s = slices[i];
    if (!s) continue;
    const recs = [spend(terms[i], s, 50_000), spend(terms[i], s, 50_000), spend(terms[i], s, 50_000)];
    results.push(...(await sync("m1", terms[i], recs)).results);
  }
  const settled = results.filter((r) => r.status === "settled").length * 50_000;
  assert.ok(settled <= 200_000);
  assert.ok(results.some((r) => r.reason === "slice-exceeded"), "per-terminal slice is enforced");
  assert.ok(await balanceOf(db, acct.escrow("u1")) >= 0);
  const shortfalls = await db.collection("offline_txns").where("status", "==", "settled_shortfall").get();
  assert.equal(shortfalls.size, 0, "overcommit=1 means no shortfall is possible");
  assert.equal(await sumAllBalances(), 0);
});

test("adversarial records: replay, counter rollback, forged signature, over-limit, outside window, wrong palm", async () => {
  const t = await makeTerminal("m1");
  await payOnlineOnce("m1", t);
  await enableOffline(db, "u1", { target_paise: 200_000, consent_version: OFFLINE_CONSENT_VERSION }, limits);
  const s = sliceFor(await sync("m1", t));

  const good = spend(t, s, 10_000);
  const r1 = await sync("m1", t, [good]);
  assert.equal(r1.results[0].status, "settled");
  const s2 = sliceFor(r1);

  const replay = await sync("m1", t, [good]);
  assert.equal(replay.results[0].status, "duplicate", "already-settled record is acknowledged, not re-charged");

  const forged = spend(t, s2, 10_000);
  forged.payload = forged.payload.replace('"amount_paise":10000', '"amount_paise":49000');
  const overLimit = spend(t, s2, 50_001);
  const late = spend(t, s2, 1_000, { created_at: s2.expires_at + 1 });
  const impostor = spend(t, s2, 1_000, { probe: packed(capture(identity(777), 1)) });
  const leftHand = spend(t, s2, 1_000, { hand_side: "left" });
  const pathEscape = spend(t, s2, 1_000, { slice_id: "../users/u1" });
  const res = await sync("m1", t, [forged, overLimit, late, impostor, leftHand, pathEscape]);
  assert.ok(res.results.some((r) => r.reason === "bad-payload"), "path-like ids are rejected, batch continues");
  const by = Object.fromEntries(res.results.map((r) => [r.reason ?? r.status, r.status]));
  assert.equal(by["bad-signature"], "rejected");
  assert.equal(by["over-per-txn-limit"], "quarantined");
  assert.equal(by["outside-slice-window"], "quarantined");
  assert.equal(by["palm-not-matched"], "quarantined");

  // Counter rollback: a genuinely signed record with an old counter number.
  const rollback = { ...spend(t, s2, 1_000) };
  const p = JSON.parse(rollback.payload);
  p.counter = 1;
  rollback.payload = JSON.stringify(p);
  rollback.signature = t.sign(rollback.payload);
  assert.equal((await sync("m1", t, [rollback])).results[0].reason, "counter-rollback");

  assert.equal(await balanceOf(db, acct.escrow("u1")), 190_000, "only the one good record moved money");
  assert.equal(await sumAllBalances(), 0);
});

test("online success with a lost response + offline fallback charges once", async () => {
  const t = await makeTerminal("m1");
  await payOnlineOnce("m1", t);
  await enableOffline(db, "u1", { target_paise: 100_000, consent_version: OFFLINE_CONSENT_VERSION }, limits);
  const s = sliceFor(await sync("m1", t));
  const k = key();
  const online = await chargeOnline(db, "m1", { terminal_id: t.id, amount_paise: 5_000, short_id: "3210", probe: probe(), hand_side: "right", idempotency_key: k }, limits);
  assert.equal(online.status, "approved"); // ...but the terminal never saw this response
  const res = await sync("m1", t, [spend(t, s, 5_000, { online_key: k })]);
  assert.equal(res.results[0].reason, "already-paid-online");
  assert.equal(await balanceOf(db, acct.escrow("u1")), 100_000);
});

test("has_more keeps existing slices so unsent records cannot be over-allocated", async () => {
  const t = await makeTerminal("m1");
  await payOnlineOnce("m1", t);
  await enableOffline(db, "u1", { target_paise: 100_000, consent_version: OFFLINE_CONSENT_VERSION }, limits);
  const s = sliceFor(await sync("m1", t));
  const partial = await syncOffline(db, "m1", { terminal_id: t.id, records: [spend(t, s, 10_000)], has_more: true }, limits);
  assert.equal(partial.slices, null);
  const active = await db.collection("offline_slices").where("terminal_id", "==", t.id).where("status", "==", "active").get();
  assert.equal(active.size, 1, "slice stays active while records are still queued");
  assert.equal(active.docs[0].id, s.slice_id);
});

test("withdrawn consent: in-flight offline records still settle, then escrow returns to wallet", async () => {
  const t1 = await makeTerminal("m1");
  await payOnlineOnce("m1", t1);
  await enableOffline(db, "u1", { target_paise: 100_000, consent_version: OFFLINE_CONSENT_VERSION }, limits);
  const s = sliceFor(await sync("m1", t1));
  const offlineRec = spend(t1, s, 25_000); // made while the terminal was offline

  const off = await disableOffline(db, "u1", limits);
  assert.equal(off.reason, "slices-outstanding", "escrow held while a terminal may still have a spendable slice");

  const res = await sync("m1", t1, [offlineRec]);
  assert.equal(res.results[0].status, "settled", "terminal could not know about the withdrawal");
  assert.equal(res.slices.length, 0);
  const rel = await releaseEscrowIfClear(db, "u1", limits);
  assert.equal(rel.released, 75_000);
  assert.equal(await balanceOf(db, acct.escrow("u1")), 0);
  assert.equal(await balanceOf(db, acct.wallet("u1")), 500_000 - 100 - 25_000);
});

test("escrow is released after expiry + grace even if a terminal never syncs again", async () => {
  const t1 = await makeTerminal("m1");
  await payOnlineOnce("m1", t1);
  await enableOffline(db, "u1", { target_paise: 100_000, consent_version: OFFLINE_CONSENT_VERSION }, limits);
  const s = sliceFor(await sync("m1", t1));
  await disableOffline(db, "u1", limits);
  const later = s.expires_at + limits.late_sync_grace_hours * 3_600_000 + 1;
  assert.equal((await releaseEscrowIfClear(db, "u1", limits, later)).released, 100_000);
});

test("overcommit > 1 only for merchants who accepted the risk; shortfall drawn from wallet first", async () => {
  const lim = { ...limits, overcommit: 2, slice_max_paise: 100_000 };
  const terms = [await makeTerminal("m1"), await makeTerminal("m1"), await makeTerminal("m1")];
  await payOnlineOnce("m1", terms[0]);
  await enableOffline(db, "u1", { target_paise: 100_000, consent_version: OFFLINE_CONSENT_VERSION }, lim);

  const without = [];
  for (const t of terms) without.push(sliceFor(await sync("m1", t, [], lim)));
  assert.equal(without.filter(Boolean).reduce((s, x) => s + x.amount_paise, 0), 100_000, "no risk acceptance -> no overcommit");

  await acceptOfflineRisk(db, "m1", { accepted_by: "Owner", terms_version: "risk-v1" });
  const withRisk = [];
  for (const t of terms) withRisk.push(sliceFor(await sync("m1", t, [], lim)));
  const issued = withRisk.filter(Boolean).reduce((s, x) => s + x.amount_paise, 0);
  assert.equal(issued, 200_000, "escrow × overcommit");

  // Drain the wallet so the shortfall path is exercised.
  await chargeOnline(db, "m1", { terminal_id: terms[0].id, amount_paise: 399_900, short_id: "3210", probe: probe(), hand_side: "right", pin: "4826", idempotency_key: key() }, lim);
  const res = [];
  for (let i = 0; i < 3; i++) {
    const s = withRisk[i];
    if (!s) continue;
    res.push(...(await sync("m1", terms[i], [spend(terms[i], s, 50_000), spend(terms[i], s, 50_000)], lim)).results);
  }
  const short = await db.collection("offline_txns").where("status", "==", "settled_shortfall").get();
  const shortfall = short.docs.reduce((s, d) => s + d.data().shortfall_paise, 0);
  assert.ok(shortfall > 0, "overcommitted spend beyond escrow creates a recorded shortfall");
  assert.ok(shortfall <= issued - 100_000, "worst case = Σ slices − escrow");
  assert.equal(await balanceOf(db, acct.escrow("u1")), 0);
  assert.equal(await sumAllBalances(), 0);
});
