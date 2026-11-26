import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";
import crypto from "node:crypto";
import { db, limits, resetDb, makeUser, sumAllBalances } from "./helpers.js";
import { createTopupOrder, verifyTopup, handleWebhook } from "../src/razorpay.js";
import { acct, balanceOf } from "../src/ledger.js";

const KEY_ID = "rzp_test_dummy", SECRET = "secret_dummy", WH = "wh_dummy";
const sig = (s, d) => crypto.createHmac("sha256", s).update(d).digest("hex");

// Minimal fake of the three Razorpay endpoints we call.
function fakeRazorpay({ captureMode = "auto", amountOverride } = {}) {
  const payments = new Map();
  const calls = [];
  const fetchFn = async (url, init = {}) => {
    calls.push({ url, method: init.method ?? "GET", auth: init.headers?.Authorization });
    const json = (o, status = 200) => ({ ok: status < 300, status, json: async () => o });
    if (url.endsWith("/v1/orders")) {
      const body = JSON.parse(init.body);
      return json({ id: `order_${crypto.randomUUID().slice(0, 8)}`, amount: amountOverride ?? body.amount, currency: body.currency });
    }
    const m = url.match(/payments\/([^/]+)(\/capture)?$/);
    if (m) {
      const p = payments.get(decodeURIComponent(m[1]));
      if (m[2]) p.status = "captured";
      return json(p);
    }
    return json({}, 404);
  };
  const pay = (orderId, amount) => {
    const id = `pay_${crypto.randomUUID().slice(0, 8)}`;
    payments.set(id, { id, order_id: orderId, amount, currency: "INR", status: captureMode === "auto" ? "captured" : "authorized" });
    return { payment_id: id, signature: sig(SECRET, `${orderId}|${id}`) };
  };
  return { fetchFn, pay, calls };
}

beforeEach(async () => {
  await resetDb();
  await makeUser({ uid: "u1", phone: "+919876543210", seed: 1 });
  await makeUser({ uid: "u2", phone: "+919876500000", seed: 2 });
});

test("order -> checkout -> verify credits the wallet once, with basic auth", async () => {
  const rz = fakeRazorpay();
  const o = await createTopupOrder(db, "u1", { amount_paise: 50_000 }, limits, { keyId: KEY_ID, keySecret: SECRET, fetchFn: rz.fetchFn });
  assert.equal(o.key_id, KEY_ID);
  assert.equal(rz.calls[0].auth, "Basic " + Buffer.from(`${KEY_ID}:${SECRET}`).toString("base64"));
  const p = rz.pay(o.order_id, 50_000);
  const r1 = await verifyTopup(db, "u1", { order_id: o.order_id, ...p }, { keyId: KEY_ID, keySecret: SECRET, fetchFn: rz.fetchFn });
  const r2 = await verifyTopup(db, "u1", { order_id: o.order_id, ...p }, { keyId: KEY_ID, keySecret: SECRET, fetchFn: rz.fetchFn });
  assert.equal(r1.credited, true);
  assert.equal(r2.credited, false, "second verify is a no-op");
  assert.equal(await balanceOf(db, acct.wallet("u1")), 50_000);
  assert.equal(await sumAllBalances(), 0);
});

test("authorized (manual-capture) payment is captured before crediting", async () => {
  const rz = fakeRazorpay({ captureMode: "manual" });
  const o = await createTopupOrder(db, "u1", { amount_paise: 10_000 }, limits, { keyId: KEY_ID, keySecret: SECRET, fetchFn: rz.fetchFn });
  const p = rz.pay(o.order_id, 10_000);
  await verifyTopup(db, "u1", { order_id: o.order_id, ...p }, { keyId: KEY_ID, keySecret: SECRET, fetchFn: rz.fetchFn });
  assert.ok(rz.calls.some((c) => c.url.endsWith("/capture") && c.method === "POST"));
  assert.equal(await balanceOf(db, acct.wallet("u1")), 10_000);
});

test("forged signature, other user's order, and amount mismatch are refused", async () => {
  const rz = fakeRazorpay();
  const ctx = { keyId: KEY_ID, keySecret: SECRET, fetchFn: rz.fetchFn };
  const o = await createTopupOrder(db, "u1", { amount_paise: 10_000 }, limits, ctx);
  const p = rz.pay(o.order_id, 10_000);
  await assert.rejects(verifyTopup(db, "u1", { order_id: o.order_id, payment_id: p.payment_id, signature: "0".repeat(64) }, ctx), /signature/);
  await assert.rejects(verifyTopup(db, "u2", { order_id: o.order_id, ...p }, ctx), /another user/);
  const o2 = await createTopupOrder(db, "u1", { amount_paise: 10_000 }, limits, ctx);
  const cheap = rz.pay(o2.order_id, 100);
  await assert.rejects(verifyTopup(db, "u1", { order_id: o2.order_id, ...cheap }, ctx), /not captured/);
  assert.equal(await balanceOf(db, acct.wallet("u1")), 0);
});

test("order limits and a lying order response", async () => {
  const ctx = { keyId: KEY_ID, keySecret: SECRET, fetchFn: fakeRazorpay().fetchFn };
  await assert.rejects(createTopupOrder(db, "u1", { amount_paise: 50 }, limits, ctx), /out of range/);
  await assert.rejects(createTopupOrder(db, "u1", { amount_paise: 12.5 }, limits, ctx), /integer/);
  await assert.rejects(createTopupOrder(db, "u1", { amount_paise: 2_000_000 }, limits, ctx), /out of range/);
  const liar = { ...ctx, fetchFn: fakeRazorpay({ amountOverride: 1 }).fetchFn };
  await assert.rejects(createTopupOrder(db, "u1", { amount_paise: 10_000 }, limits, liar), /mismatch/);
});

test("webhook: valid signature credits once; checkout + webhook together still credit once", async () => {
  const rz = fakeRazorpay();
  const ctx = { keyId: KEY_ID, keySecret: SECRET, fetchFn: rz.fetchFn };
  const o = await createTopupOrder(db, "u1", { amount_paise: 30_000 }, limits, ctx);
  const p = rz.pay(o.order_id, 30_000);
  const body = Buffer.from(JSON.stringify({
    event: "payment.captured",
    payload: { payment: { entity: { id: p.payment_id, order_id: o.order_id, amount: 30_000, currency: "INR" } } },
  }));
  assert.equal((await handleWebhook(db, body, "bad", WH)).status, 400);
  assert.equal((await handleWebhook(db, body, sig(WH, body), WH)).status, 200);
  assert.equal((await handleWebhook(db, body, sig(WH, body), WH)).status, 200);
  await verifyTopup(db, "u1", { order_id: o.order_id, ...p }, ctx);
  assert.equal(await balanceOf(db, acct.wallet("u1")), 30_000);
  assert.equal((await db.collection("ledger").where("kind", "==", "topup").get()).size, 1);
});

test("webhook with tampered amount is logged, not credited", async () => {
  const rz = fakeRazorpay();
  const o = await createTopupOrder(db, "u1", { amount_paise: 30_000 }, limits, { keyId: KEY_ID, keySecret: SECRET, fetchFn: rz.fetchFn });
  const body = Buffer.from(JSON.stringify({
    event: "payment.captured",
    payload: { payment: { entity: { id: "pay_x", order_id: o.order_id, amount: 999_999, currency: "INR" } } },
  }));
  await handleWebhook(db, body, sig(WH, body), WH);
  assert.equal(await balanceOf(db, acct.wallet("u1")), 0);
});

test("signed but malformed webhook body is acknowledged, not retried", async () => {
  const body = Buffer.from("not json");
  assert.equal((await handleWebhook(db, body, sig(WH, body), WH)).status, 200);
});
