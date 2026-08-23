/**
 * Packed transport encoding for the attendance submit payload (BUILD BRIEF —
 * Minimal-Network Verification, §1.2/§1.3). Measured against real stored
 * embeddings before adoption: int8-per-vector-scale round-trips at
 * min cosine 0.999961 (bar was > 0.999) — see scratchpad drift.mjs.
 *
 * This is transport only. Decoding always produces a plain float array that
 * feeds the SAME scoring/threshold code as the legacy JSON path — nothing
 * about the verdict logic changes here.
 */

const EMBEDDING_DIM = 256;

/** [4 bytes float32 LE scale][256 bytes int8] -> number[256] */
export function decodeEmbeddingInt8(base64) {
  const buf = Buffer.from(base64, "base64");
  if (buf.length !== 4 + EMBEDDING_DIM) {
    throw new Error(`bad packed embedding length: ${buf.length}`);
  }
  const scale = buf.readFloatLE(0);
  const out = new Array(EMBEDDING_DIM);
  for (let i = 0; i < EMBEDDING_DIM; i++) {
    out[i] = buf.readInt8(4 + i) * scale;
  }
  return out;
}

/** Encoder kept for test/round-trip use — the client encodes in Dart. */
export function encodeEmbeddingInt8(vec) {
  if (vec.length !== EMBEDDING_DIM) throw new Error("expected 256-d vector");
  const maxAbs = Math.max(...vec.map(Math.abs)) || 1e-9;
  const scale = maxAbs / 127;
  const buf = Buffer.alloc(4 + EMBEDDING_DIM);
  buf.writeFloatLE(scale, 0);
  for (let i = 0; i < EMBEDDING_DIM; i++) {
    const q = Math.max(-127, Math.min(127, Math.round(vec[i] / scale)));
    buf.writeInt8(q, 4 + i);
  }
  return buf.toString("base64");
}

/** Each AP: 6 raw BSSID bytes + 1 signed RSSI byte. No SSIDs — server matches on BSSID only. */
export function decodeWifiScan(base64) {
  const buf = Buffer.from(base64, "base64");
  if (buf.length % 7 !== 0) throw new Error(`bad packed wifi scan length: ${buf.length}`);
  const out = [];
  for (let i = 0; i < buf.length; i += 7) {
    const bssid = Array.from(buf.subarray(i, i + 6))
      .map((b) => b.toString(16).padStart(2, "0"))
      .join(":");
    const rssi = buf.readInt8(i + 6);
    out.push({ bssid, rssi });
  }
  return out;
}

export function encodeWifiScan(aps) {
  const top = [...aps].sort((a, b) => b.rssi - a.rssi).slice(0, 8);
  const buf = Buffer.alloc(top.length * 7);
  top.forEach((ap, i) => {
    const hex = String(ap.bssid).replace(/:/g, "");
    const bytes = Buffer.from(hex, "hex");
    bytes.copy(buf, i * 7, 0, 6);
    buf.writeInt8(Math.max(-128, Math.min(127, Math.round(ap.rssi))), i * 7 + 6);
  });
  return buf.toString("base64");
}

/**
 * Accepts either the new packed field or the legacy plain-array field —
 * during rollout, older installed app builds still send the legacy shape and
 * must keep working exactly as before.
 */
export function resolveEmbedding(data, packedField, legacyField) {
  if (typeof data[packedField] === "string") {
    return decodeEmbeddingInt8(data[packedField]);
  }
  if (Array.isArray(data[legacyField])) return data[legacyField];
  return null;
}

export function resolveWifiScan(data, packedField, legacyField) {
  if (typeof data[packedField] === "string") {
    return decodeWifiScan(data[packedField]);
  }
  if (Array.isArray(data[legacyField])) return data[legacyField];
  return [];
}
