import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { db, limits, resetDb, makeUser, makeMerchant, makeTerminal, capture, identity, packed, key, sumAllBalances } from "./helpers.js";
import { chargeOnline } from "../src/payments.js";
import { acct, balanceOf } from "../src/ledger.js";
import { deleteMyData, enrollPalm, CONSENT_VERSION } from "../src/users.js";

let user, term;
beforeEach(async () => {
  await resetDb();
  user = await makeUser({ uid: "u1", phone: "+919876543210", seed: 11, wallet: 200_000 });
  await makeMerchant("m1", "Chai Point");
  term = await makeTerminal("m1");
});

const charge = (over = {}) =>
  chargeOnline(db, "m1", {
    terminal_id: term.id,
    amount_paise: 20_000,
    short_id: "3210",
    probe: packed(capture(user.id, Math.floor(Math.random() * 1e9))),
    hand_side: "right",
    idempotency_key: key(),
    ...over,
  }, limits);

test("≤ ₹500 online: palm alone approves, money moves wallet -> merchant", async () => {
  const r = await charge();
  assert.equal(r.status, "approved");
  assert.equal(r.factor, "palm");
  assert.equal(await balanceOf(db, acct.wallet("u1")), 180_000);
  assert.equal(await balanceOf(db, acct.merchant("m1")), 20_000);
  assert.equal(await sumAllBalances(), 0);
  const n = await db.collection("notifications").where("uid", "==", "u1").get();
  assert.equal(n.size, 1);
  assert.ok((await db.doc("merchant_customers/m1_u1").get()).exists, "shop becomes eligible for offline sync");
});

test("> ₹500 online needs the PIN; wrong PIN declines, right PIN approves", async () => {
  assert.equal((await charge({ amount_paise: 75_000 })).reason, "pin-required");
  assert.equal((await charge({ amount_paise: 75_000, pin: "1357" })).reason, "pin-wrong");
  const ok = await charge({ amount_paise: 75_000, pin: "4826" });
  assert.equal(ok.status, "approved");
  assert.equal(ok.factor, "palm+pin");
});

test("PIN locks after 5 wrong attempts, even for the right PIN", async () => {
  for (let i = 0; i < 4; i++) assert.equal((await charge({ amount_paise: 75_000, pin: "1357" })).reason, "pin-wrong");
  assert.equal((await charge({ amount_paise: 75_000, pin: "1357" })).reason, "pin-locked");
  assert.equal((await charge({ amount_paise: 75_000, pin: "4826" })).reason, "pin-locked");
});

test("an impostor palm is declined and the PIN counter is untouched", async () => {
  const impostor = packed(capture(identity(999), 5));
  const r = await charge({ probe: impostor, amount_paise: 75_000, pin: "0000" });
  assert.equal(r.reason, "palm-not-matched");
  const s = (await db.doc("user_secrets/u1").get()).data();
  assert.equal(s.pin_failures ?? 0, 0);
  assert.equal(await balanceOf(db, acct.wallet("u1")), 200_000);
});

test("wrong hand side is declined", async () => {
  assert.equal((await charge({ hand_side: "left" })).reason, "palm-not-matched");
});

test("replayed probe (bit-identical) is declined", async () => {
  const probe = packed(capture(user.id, 42));
  assert.equal((await charge({ probe })).status, "approved");
  assert.equal((await charge({ probe })).reason, "replayed-probe");
});

test("same idempotency key returns the first result and charges once", async () => {
  const k = key();
  const a = await charge({ idempotency_key: k });
  const b = await charge({ idempotency_key: k, probe: packed(capture(user.id, 77)) });
  assert.deepEqual(a, b);
  assert.equal(await balanceOf(db, acct.wallet("u1")), 180_000);
});

test("insufficient funds declines without moving money", async () => {
  assert.equal((await charge({ amount_paise: 999_999, pin: "4826" })).reason, "insufficient-funds");
  assert.equal(await balanceOf(db, acct.merchant("m1")), 0);
});

test("short-ID collision asks for 6 digits; 6 digits resolves", async () => {
  await makeUser({ uid: "u2", phone: "+919811113210", seed: 12, wallet: 1_000 });
  assert.equal((await charge()).reason, "need-more-digits");
  assert.equal((await charge({ short_id: "543210" })).status, "approved");
});

test("unknown id, unknown terminal, unapproved merchant", async () => {
  assert.equal((await charge({ short_id: "0000" })).reason, "unknown-id");
  await assert.rejects(charge({ terminal_id: "nope" }), /terminal/);
  await db.doc("merchants/m1").update({ status: "suspended" });
  await assert.rejects(charge(), /not approved/);
});

test("enrollment validation: bad vectors, wrong model, missing consent", async () => {
  const good = { vec: identity(3), model_version: "palm_256_l2_fp32_v5" };
  await assert.rejects(enrollPalm(db, "u1", { templates: [good], hand_side: "right", consent_version: CONSENT_VERSION }), /2-6/);
  await assert.rejects(enrollPalm(db, "u1", { templates: [good, { ...good, vec: good.vec.map((x) => x * 2) }], hand_side: "right", consent_version: CONSENT_VERSION }), /normalised/);
  await assert.rejects(enrollPalm(db, "u1", { templates: [good, { ...good, model_version: "v4" }], hand_side: "right", consent_version: CONSENT_VERSION }), /model version/);
  await assert.rejects(enrollPalm(db, "u1", { templates: [good, good], hand_side: "right", consent_version: "old" }), /consent/);
});

test("deleteMyData refuses with balance, then erases templates and ids", async () => {
  await assert.rejects(deleteMyData(db, "u1"), /balance/);
  assert.equal((await charge({ amount_paise: 200_000, pin: "4826" })).status, "approved");
  await deleteMyData(db, "u1");
  assert.equal((await db.doc("user_secrets/u1").get()).exists, false);
  const u = (await db.doc("users/u1").get()).data();
  assert.equal(u.status, "deleted");
  assert.equal(u.short_id4, undefined);
  assert.equal((await charge()).reason, "unknown-id");
});

test("concurrent retries with the same key: one debit, every caller sees approved", async () => {
  const k = key();
  const probe = packed(capture(user.id, 4242));
  const rs = await Promise.allSettled([1, 2, 3].map(() => charge({ idempotency_key: k, probe })));
  // Under contention a caller may get an aborted transaction; none may see a decline.
  const ok = rs.filter((r) => r.status === "fulfilled").map((r) => r.value);
  assert.ok(ok.length >= 1 && ok.every((r) => r.status === "approved"), JSON.stringify(ok));
  assert.equal((await charge({ idempotency_key: k, probe })).status, "approved", "a later retry returns the stored result");
  assert.equal(await balanceOf(db, acct.wallet("u1")), 180_000);
  const n = await db.collection("notifications").where("uid", "==", "u1").get();
  assert.equal(n.size, 1, "one alert for one payment");
});

test("parallel wrong-PIN guesses cannot exceed the lockout", async () => {
  const rs = await Promise.all(Array.from({ length: 12 }, () => charge({ amount_paise: 75_000, pin: "1357" })));
  assert.ok(rs.filter((r) => r.reason === "pin-wrong").length <= 4, "at most max-1 guesses are evaluated before lock");
  assert.equal((await charge({ amount_paise: 75_000, pin: "4826" })).reason, "pin-locked");
});

test("a deleted user can sign up again and pay", async () => {
  assert.equal((await charge({ amount_paise: 200_000, pin: "4826" })).status, "approved");
  await deleteMyData(db, "u1");
  const again = await makeUser({ uid: "u1", phone: "+919876543210", seed: 11, wallet: 10_000 });
  user = again;
  assert.equal((await charge({ amount_paise: 1_000 })).status, "approved");
});
