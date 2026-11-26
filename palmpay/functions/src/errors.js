// Domain error with a stable code; index.js maps it to HttpsError.
export class PayError extends Error {
  constructor(code, message, details) {
    super(message);
    this.code = code;
    this.details = details;
  }
}

export const fail = (code, message, details) => {
  throw new PayError(code, message, details);
};

export function requirePaise(v, name = "amount_paise") {
  if (!Number.isSafeInteger(v) || v <= 0) fail("invalid-argument", `${name} must be a positive integer (paise)`);
  return v;
}
