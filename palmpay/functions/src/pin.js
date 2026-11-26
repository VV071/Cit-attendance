import crypto from "node:crypto";
import { fail } from "./errors.js";

const N = 16384, r = 8, p = 1, KEYLEN = 32;

const scrypt = (pin, salt) =>
  new Promise((res, rej) =>
    crypto.scrypt(pin, salt, KEYLEN, { N, r, p }, (e, k) => (e ? rej(e) : res(k))),
  );

export function assertPinFormat(pin) {
  if (typeof pin !== "string" || !/^\d{4,6}$/.test(pin)) fail("invalid-argument", "PIN must be 4-6 digits");
  if (/^(\d)\1+$/.test(pin) || "0123456789".includes(pin) || "9876543210".includes(pin)) {
    fail("invalid-argument", "PIN too easy to guess");
  }
}

export async function hashPin(pin) {
  assertPinFormat(pin);
  const salt = crypto.randomBytes(16);
  return { pin_hash: (await scrypt(pin, salt)).toString("base64"), pin_salt: salt.toString("base64") };
}

async function pinMatches(pin, secret) {
  if (typeof pin !== "string" || !secret?.pin_hash) return false;
  const k = await scrypt(pin, Buffer.from(secret.pin_salt, "base64"));
  return crypto.timingSafeEqual(k, Buffer.from(secret.pin_hash, "base64"));
}

/**
 * PIN check + lockout bookkeeping in one transaction on user_secrets/{uid},
 * so parallel guesses serialise instead of all reading the same failure count.
 */
export function checkPinAtomic(db, uid, pin, limits) {
  const ref = db.collection("user_secrets").doc(uid);
  return db.runTransaction(async (t) => {
    const res = await checkPin(pin, (await t.get(ref)).data() ?? {}, limits);
    if (Object.keys(res.updates).length) t.set(ref, res.updates, { merge: true });
    return res;
  });
}

/** Pure PIN check against `secret`; returns the lockout field updates to persist. */
export async function checkPin(pin, secret, limits, now = Date.now()) {
  const lockedUntil = secret?.pin_locked_until ?? 0;
  if (lockedUntil > now) return { ok: false, reason: "pin-locked", updates: {} };
  if (await pinMatches(pin, secret)) return { ok: true, updates: { pin_failures: 0, pin_locked_until: 0 } };
  const failures = (secret?.pin_failures ?? 0) + 1;
  const lock = failures >= limits.pin_max_attempts;
  return {
    ok: false,
    reason: lock ? "pin-locked" : "pin-wrong",
    updates: {
      pin_failures: lock ? 0 : failures,
      pin_locked_until: lock ? now + limits.pin_lockout_minutes * 60_000 : 0,
    },
  };
}
