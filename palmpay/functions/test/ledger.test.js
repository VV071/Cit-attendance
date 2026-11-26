import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { db, resetDb, makeUser, fund, sumAllBalances } from "./helpers.js";
import { acct, postTransfer, balanceOf } from "../src/ledger.js";

beforeEach(resetDb);

const transfer = (id, from, to, amount) =>
  db.runTransaction((t) =>
    postTransfer(t, db, { id, kind: "test", entries: [{ account: from, delta: -amount }, { account: to, delta: amount }], parties: [] }),
  );

test("transfer moves money and writes an immutable ledger doc", async () => {
  await makeUser({ uid: "a", phone: "+919000000001", seed: 1, wallet: 10_000 });
  await makeUser({ uid: "b", phone: "+919000000002", seed: 2 });
  await transfer("t1", acct.wallet("a"), acct.wallet("b"), 2_500);
  assert.equal(await balanceOf(db, acct.wallet("a")), 7_500);
  assert.equal(await balanceOf(db, acct.wallet("b")), 2_500);
  assert.equal((await db.doc("ledger/t1").get()).data().entries.length, 2);
});

test("overdraft is refused and nothing is written", async () => {
  await makeUser({ uid: "a", phone: "+919000000001", seed: 1, wallet: 1_000 });
  await makeUser({ uid: "b", phone: "+919000000002", seed: 2 });
  await assert.rejects(transfer("t1", acct.wallet("a"), acct.wallet("b"), 1_001), /insufficient funds/);
  assert.equal(await balanceOf(db, acct.wallet("a")), 1_000);
  assert.equal((await db.doc("ledger/t1").get()).exists, false);
});

test("same transfer id is applied once (idempotent)", async () => {
  await makeUser({ uid: "a", phone: "+919000000001", seed: 1, wallet: 5_000 });
  await makeUser({ uid: "b", phone: "+919000000002", seed: 2 });
  await transfer("dup", acct.wallet("a"), acct.wallet("b"), 1_000);
  const again = await transfer("dup", acct.wallet("a"), acct.wallet("b"), 1_000);
  assert.equal(again.replayed, true);
  assert.equal(await balanceOf(db, acct.wallet("a")), 4_000);
});

test("unbalanced and non-integer entries are rejected", async () => {
  await makeUser({ uid: "a", phone: "+919000000001", seed: 1, wallet: 5_000 });
  await assert.rejects(
    db.runTransaction((t) => postTransfer(t, db, { id: "x", kind: "t", entries: [{ account: acct.wallet("a"), delta: -5 }] })),
    /unbalanced/,
  );
  await assert.rejects(
    db.runTransaction((t) => postTransfer(t, db, { id: "y", kind: "t", entries: [{ account: acct.wallet("a"), delta: -0.5 }, { account: acct.razorpay, delta: 0.5 }] })),
    /integer/,
  );
});

test("50 concurrent spends never overdraw and the books always sum to zero", async () => {
  await makeUser({ uid: "a", phone: "+919000000001", seed: 1, wallet: 10_000 });
  await makeUser({ uid: "b", phone: "+919000000002", seed: 2 });
  const results = await Promise.allSettled(
    Array.from({ length: 50 }, (_, i) => transfer(`c${i}`, acct.wallet("a"), acct.wallet("b"), 500)),
  );
  const ok = results.filter((r) => r.status === "fulfilled").length;
  const a = await balanceOf(db, acct.wallet("a"));
  const b = await balanceOf(db, acct.wallet("b"));
  assert.ok(ok > 0 && ok <= 20, `at most ₹100 / ₹5 = 20 spends can succeed (got ${ok})`);
  assert.ok(a >= 0, "never overdrawn");
  assert.equal(b, ok * 500, "every successful spend credited exactly once");
  assert.equal(a + b, 10_000);
  assert.equal((await db.collection("ledger").where("kind", "==", "test").get()).size, ok);
  await fund("b", 123);
  assert.equal(await sumAllBalances(), 0);
});
