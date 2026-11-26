import { test, before, after } from "node:test";
import { readFileSync } from "node:fs";
import { initializeTestEnvironment, assertFails, assertSucceeds } from "@firebase/rules-unit-testing";
import { doc, getDoc, setDoc, updateDoc, collection, query, where, getDocs } from "firebase/firestore";

let env;
before(async () => {
  const [host, port] = process.env.FIRESTORE_EMULATOR_HOST.split(":");
  env = await initializeTestEnvironment({
    projectId: "demo-palmpay-rules",
    firestore: { rules: readFileSync(new URL("../../firestore.rules", import.meta.url), "utf8"), host, port: Number(port) },
  });
  await env.withSecurityRulesDisabled(async (ctx) => {
    const d = ctx.firestore();
    await setDoc(doc(d, "users/alice"), { phone: "+91..." });
    await setDoc(doc(d, "user_secrets/alice"), { templates: [], pin_hash: "x" });
    await setDoc(doc(d, "accounts/wallet_alice"), { owner: "alice", balance_paise: 100 });
    await setDoc(doc(d, "accounts/wallet_bob"), { owner: "bob", balance_paise: 100 });
    await setDoc(doc(d, "ledger/t1"), { parties: ["alice", "shop"], entries: [] });
    await setDoc(doc(d, "notifications/n1"), { uid: "alice" });
    await setDoc(doc(d, "terminals/term1"), { merchant_id: "shop", public_key: "k" });
    await setDoc(doc(d, "offline_slices/s1"), { uid: "alice" });
    await setDoc(doc(d, "config/limits"), { overcommit: 1 });
  });
});
after(() => env.cleanup());

const as = (uid) => env.authenticatedContext(uid).firestore();

test("owners can read their own data", async () => {
  const a = as("alice");
  await assertSucceeds(getDoc(doc(a, "users/alice")));
  await assertSucceeds(getDoc(doc(a, "accounts/wallet_alice")));
  await assertSucceeds(getDoc(doc(a, "ledger/t1")));
  await assertSucceeds(getDocs(query(collection(a, "notifications"), where("uid", "==", "alice"))));
  await assertSucceeds(getDoc(doc(a, "config/limits")));
  await assertSucceeds(getDoc(doc(as("shop"), "terminals/term1")));
});

test("nobody reads other people's data or any secret", async () => {
  const a = as("alice");
  await assertFails(getDoc(doc(a, "accounts/wallet_bob")));
  await assertFails(getDoc(doc(as("bob"), "users/alice")));
  await assertFails(getDoc(doc(as("bob"), "ledger/t1")));
  await assertFails(getDoc(doc(a, "user_secrets/alice")), "templates and PIN hash are server-only, even for the owner");
  await assertFails(getDoc(doc(a, "offline_slices/s1")));
  await assertFails(getDoc(doc(as("bob"), "terminals/term1")));
  await assertFails(getDoc(doc(env.unauthenticatedContext().firestore(), "config/limits")));
});

test("clients can write nothing — not even their own balance", async () => {
  const a = as("alice");
  await assertFails(updateDoc(doc(a, "accounts/wallet_alice"), { balance_paise: 1e9 }));
  await assertFails(setDoc(doc(a, "ledger/fake"), { parties: ["alice"] }));
  await assertFails(updateDoc(doc(a, "users/alice"), { palm_enrolled: true }));
  await assertFails(setDoc(doc(a, "config/limits"), { offline_total_paise: 1e9 }));
  await assertFails(setDoc(doc(as("shop"), "terminals/term2"), { merchant_id: "shop" }));
});
