// Dev helper for the local emulators (never point this at production):
//   node seed/dev.js approve <merchant-email>   verify email + approve shop
//   node seed/dev.js admin <email>              grant the admin claim
//   node seed/dev.js limits '{"overcommit":1.5}' override config/limits
//   node seed/dev.js fund <phone> <rupees>      credit a wallet without Razorpay
import { initializeApp } from "firebase-admin/app";
import { getAuth } from "firebase-admin/auth";
import { getFirestore } from "firebase-admin/firestore";
import { approveMerchant } from "../src/merchants.js";
import { acct, openAccount, postTransfer } from "../src/ledger.js";

process.env.FIRESTORE_EMULATOR_HOST ??= "127.0.0.1:8085";
process.env.FIREBASE_AUTH_EMULATOR_HOST ??= "127.0.0.1:9199";
initializeApp({ projectId: "demo-palmpay" });
const auth = getAuth(), db = getFirestore();
const [cmd, a, b] = process.argv.slice(2);

if (cmd === "approve") {
  const u = await auth.getUserByEmail(a);
  await auth.updateUser(u.uid, { emailVerified: true });
  await approveMerchant(db, auth, u.uid);
  console.log("approved", a, u.uid);
} else if (cmd === "admin") {
  const u = await auth.getUserByEmail(a);
  await auth.setCustomUserClaims(u.uid, { ...(u.customClaims ?? {}), admin: true });
  console.log("admin", a);
} else if (cmd === "limits") {
  await db.doc("config/limits").set(JSON.parse(a), { merge: true });
  console.log("limits", a);
} else if (cmd === "fund") {
  const u = await auth.getUserByPhoneNumber(a);
  await openAccount(db, acct.razorpay, { type: "system", owner: "system" });
  await db.runTransaction((t) =>
    postTransfer(t, db, {
      id: `devfund_${u.uid}_${Date.now()}`,
      kind: "topup",
      entries: [{ account: acct.razorpay, delta: -Math.round(Number(b) * 100) }, { account: acct.wallet(u.uid), delta: Math.round(Number(b) * 100) }],
      parties: [u.uid],
      meta: { source: "dev-seed" },
    }),
  );
  console.log("funded", a, b);
} else {
  console.log("usage: node seed/dev.js approve|admin|limits|fund ...");
}
process.exit(0);
