import crypto from "node:crypto";
import { FieldValue } from "firebase-admin/firestore";
import { fail, requirePaise } from "./errors.js";
import { acct, postTransfer, balanceOf } from "./ledger.js";
import { notify, rupees } from "./notify.js";

const hmac = (secret, data) => crypto.createHmac("sha256", secret).update(data).digest("hex");

function safeEqualHex(a, b) {
  const x = Buffer.from(String(a ?? ""), "utf8"), y = Buffer.from(String(b ?? ""), "utf8");
  return x.length === y.length && crypto.timingSafeEqual(x, y);
}

// https://razorpay.com/docs/payments/server-integration/nodejs/payment-gateway/build-integration/#verify-payment-signature
export const verifyCheckoutSignature = (orderId, paymentId, signature, keySecret) =>
  safeEqualHex(hmac(keySecret, `${orderId}|${paymentId}`), signature);

// Webhook signature is HMAC-SHA256 of the *raw* request body with the webhook secret.
export const verifyWebhookSignature = (rawBody, signature, webhookSecret) =>
  safeEqualHex(hmac(webhookSecret, rawBody), signature);

export async function createTopupOrder(db, uid, { amount_paise }, limits, { keyId, keySecret, fetchFn = fetch }) {
  const amount = requirePaise(amount_paise);
  if (amount < limits.topup_min_paise || amount > limits.topup_max_paise) fail("invalid-argument", "top-up amount out of range");
  if ((await balanceOf(db, acct.wallet(uid))) + amount > limits.wallet_max_paise) fail("failed-precondition", "wallet limit reached");
  const res = await fetchFn("https://api.razorpay.com/v1/orders", {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: "Basic " + Buffer.from(`${keyId}:${keySecret}`).toString("base64") },
    body: JSON.stringify({ amount, currency: "INR", receipt: `tu_${uid.slice(0, 20)}_${Date.now()}`, notes: { uid } }),
  });
  if (!res.ok) fail("unavailable", `razorpay order failed (${res.status})`);
  const order = await res.json();
  if (order.amount !== amount || order.currency !== "INR") fail("internal", "razorpay order mismatch");
  await db.collection("topup_orders").doc(order.id).set({ uid, amount_paise: amount, status: "created", created_at: FieldValue.serverTimestamp() });
  return { order_id: order.id, amount_paise: amount, key_id: keyId };
}

/** Credits the wallet exactly once per Razorpay payment id. Amount comes from our order doc, never the client. */
export async function creditTopup(db, { orderId, paymentId, source }, messaging = null) {
  const orderRef = db.collection("topup_orders").doc(String(orderId));
  const res = await db.runTransaction(async (t) => {
    const order = (await t.get(orderRef)).data();
    if (!order) fail("not-found", "unknown order");
    if (order.status === "paid" && order.payment_id !== paymentId) fail("failed-precondition", "order already paid by another payment");
    const tr = await postTransfer(t, db, {
      id: `topup_${paymentId}`,
      kind: "topup",
      entries: [
        { account: acct.razorpay, delta: -order.amount_paise },
        { account: acct.wallet(order.uid), delta: order.amount_paise },
      ],
      parties: [order.uid],
      meta: { order_id: orderId, payment_id: paymentId, source },
    });
    if (!tr.replayed) t.update(orderRef, { status: "paid", payment_id: paymentId, paid_at: FieldValue.serverTimestamp() });
    return { uid: order.uid, amount: order.amount_paise, replayed: tr.replayed };
  });
  if (!res.replayed) await notify(db, res.uid, { title: "Wallet topped up", body: `${rupees(res.amount)} added` }, messaging);
  return { credited: !res.replayed, amount_paise: res.amount };
}

export async function verifyTopup(db, uid, { order_id, payment_id, signature }, { keyId, keySecret, fetchFn = fetch }, messaging) {
  if (!/^order_[A-Za-z0-9]+$/.test(String(order_id)) || !/^pay_[A-Za-z0-9]+$/.test(String(payment_id))) {
    fail("invalid-argument", "bad order or payment id");
  }
  if (!verifyCheckoutSignature(order_id, payment_id, signature, keySecret)) fail("permission-denied", "bad payment signature");
  const order = (await db.collection("topup_orders").doc(String(order_id)).get()).data();
  if (order?.uid !== uid) fail("permission-denied", "order belongs to another user");

  // Signature proves the checkout result; only a captured payment is money.
  const auth = { Authorization: "Basic " + Buffer.from(`${keyId}:${keySecret}`).toString("base64") };
  const base = `https://api.razorpay.com/v1/payments/${encodeURIComponent(payment_id)}`;
  let p = await (await fetchFn(base, { headers: auth })).json();
  if (p.status === "authorized") {
    p = await (await fetchFn(`${base}/capture`, {
      method: "POST",
      headers: { ...auth, "Content-Type": "application/json" },
      body: JSON.stringify({ amount: order.amount_paise, currency: "INR" }),
    })).json();
  }
  if (p.status !== "captured" || p.order_id !== order_id || p.amount !== order.amount_paise) {
    fail("failed-precondition", `payment not captured (${p.status ?? "unknown"})`);
  }
  return creditTopup(db, { orderId: order_id, paymentId: payment_id, source: "checkout" }, messaging);
}

export async function handleWebhook(db, rawBody, signature, webhookSecret, messaging) {
  if (!verifyWebhookSignature(rawBody, signature, webhookSecret)) return { status: 400, body: "bad signature" };
  let evt;
  try {
    evt = JSON.parse(rawBody.toString("utf8"));
  } catch {
    return { status: 200, body: "ignored" }; // non-2xx would make Razorpay retry forever
  }
  if (evt.event !== "payment.captured") return { status: 200, body: "ignored" };
  const p = evt.payload?.payment?.entity;
  if (!/^order_[A-Za-z0-9]+$/.test(String(p?.order_id)) || !/^pay_[A-Za-z0-9]+$/.test(String(p?.id))) return { status: 200, body: "ignored" };
  const order = (await db.collection("topup_orders").doc(p.order_id).get()).data();
  if (!order) return { status: 200, body: "unknown order" };
  if (p.amount !== order.amount_paise || p.currency !== "INR") {
    console.error("webhook amount mismatch", p.order_id);
    return { status: 200, body: "mismatch logged" };
  }
  await creditTopup(db, { orderId: p.order_id, paymentId: p.id, source: "webhook" }, messaging);
  return { status: 200, body: "ok" };
}
