/**
 * Self-calibrating room boundary (BUILD BRIEF — Minimal-Network Verification,
 * Part 2). Matches a student's Wi-Fi scan against the ADVISOR's scan taken at
 * session-open time — not a stale walk-around fingerprint — using the
 * dominant AP's signal-strength delta, corroborated by a handful of others.
 *
 * HONEST LIMIT, stated once here rather than reworded at every call site:
 * this gives ROOM-level confidence in a venue with a dedicated AP overhead,
 * and BUILDING/FLOOR-level confidence elsewhere (see matchWifiProfile's own
 * note — that fallback path has the identical limit). A student in the
 * corridor immediately outside may still pass. The real presence anchor
 * remains the advisor-opened, palm-verified, time-boxed session.
 */

export const DEFAULT_BOUNDARY_DB = 12;
export const BOUNDARY_CLAMP_MIN = 8;
export const BOUNDARY_CLAMP_MAX = 18;
export const CORROBORATION_K = 2;
export const CORROBORATION_TOLERANCE_DB = 20;
export const BOUNDARY_MAX_SAMPLES = 200;
export const BOUNDARY_MIN_SAMPLES_FOR_LEARNING = 100;
export const BOUNDARY_RECOMPUTE_EVERY = 20;
// p95 at or above this means in-room spread is as large as the between-room
// gap — Wi-Fi cannot discriminate that room (no AP in/above it, or a very
// large room). Flagged, not silently rejected.
export const INDISCRIMINATE_P95_DB = 18;

function normScan(list) {
  return (list || [])
    .filter((a) => a && a.bssid)
    .map((a) => ({ bssid: String(a.bssid).toLowerCase(), rssi: Number(a.rssi) }))
    .filter((a) => isFinite(a.rssi));
}

/**
 * anchorScan: the advisor's top-8 APs at session open, [{bssid, rssi}].
 * studentScan: the student's scan, same shape.
 * boundaryDb: this venue's learned (or default) threshold in dB.
 *
 * Returns { ok, reason, dominantDeltaDb, corroboratingAps, matchScore }.
 * `reason` is only set when !ok, and is one of:
 *   'wifi_dominant_ap_missing' | 'wifi_mismatch'
 */
export function matchAnchorWifi(anchorScan, studentScan, boundaryDb) {
  const anchor = normScan(anchorScan).sort((a, b) => b.rssi - a.rssi);
  const student = normScan(studentScan);
  const boundary = Number.isFinite(boundaryDb) ? boundaryDb : DEFAULT_BOUNDARY_DB;

  if (anchor.length === 0) {
    // Should never happen — caller only takes this path when anchor_scan
    // exists — but fail closed on 'dominant AP missing' rather than throw.
    return { ok: false, reason: "wifi_dominant_ap_missing", dominantDeltaDb: null, corroboratingAps: 0, matchScore: 0 };
  }

  const studentByBssid = new Map(student.map((a) => [a.bssid, a.rssi]));

  // 1. DOMINANT AP — the strongest in the anchor scan — must appear in the
  // student's scan. This is the one in/above the room, so its presence and
  // strength is the single most informative signal available.
  const dominant = anchor[0];
  const seenDominant = studentByBssid.get(dominant.bssid);
  if (seenDominant === undefined) {
    return { ok: false, reason: "wifi_dominant_ap_missing", dominantDeltaDb: null, corroboratingAps: 0, matchScore: 0 };
  }

  // 2. DELTA — how far the dominant AP's strength moved between the advisor's
  // scan (taken standing in the room, moments before) and the student's.
  const dominantDeltaDb = Math.abs(seenDominant - dominant.rssi);
  const deltaOk = dominantDeltaDb <= boundary;

  // 3. CORROBORATION — at least K of the anchor's top-5 APs also show up in
  // the student's scan, each within a looser tolerance. Guards against a
  // lucky single-AP match (e.g. a corridor AP that happens to also be the
  // room's dominant one).
  const top5 = anchor.slice(0, 5);
  const corroboratingAps = top5.filter((a) => {
    const seen = studentByBssid.get(a.bssid);
    return seen !== undefined && Math.abs(seen - a.rssi) <= CORROBORATION_TOLERANCE_DB;
  }).length;
  const corroborationOk = corroboratingAps >= Math.min(CORROBORATION_K, top5.length);

  const ok = deltaOk && corroborationOk;
  // 0..1, purely for logging/tuning — not used to decide ok.
  const matchScore = Math.max(0, 1 - dominantDeltaDb / (boundary * 2)) * 0.6 +
    (corroboratingAps / Math.max(1, top5.length)) * 0.4;

  return {
    ok,
    reason: ok ? null : "wifi_mismatch",
    dominantDeltaDb,
    corroboratingAps,
    matchScore: Math.max(0, Math.min(1, matchScore)),
  };
}

function percentile(sortedAsc, p) {
  if (sortedAsc.length === 0) return null;
  const idx = Math.min(sortedAsc.length - 1, Math.max(0, Math.ceil((p / 100) * sortedAsc.length) - 1));
  return sortedAsc[idx];
}

/**
 * Fold one more observed in-room delta into a venue's learned boundary.
 *
 * Called only for attendance that was ACCEPTED on palm — i.e. we already
 * trust this student really was in the room, so their Wi-Fi delta is a
 * genuine in-room sample, not noise from a false accept.
 *
 * Recomputes boundary_db only every BOUNDARY_RECOMPUTE_EVERY-th sample once
 * BOUNDARY_MIN_SAMPLES_FOR_LEARNING is reached — "on a schedule, not per
 * request" (brief §2.4) — so this is cheap to call on every accepted mark.
 */
export function foldBoundarySample(existing, deltaDb) {
  const deltas = Array.isArray(existing?.boundary_deltas) ? [...existing.boundary_deltas] : [];
  deltas.push(deltaDb);
  while (deltas.length > BOUNDARY_MAX_SAMPLES) deltas.shift();

  const samples = (existing?.boundary_samples ?? 0) + 1;
  const out = { boundary_deltas: deltas, boundary_samples: samples };

  // A MANUALLY SET boundary is never overwritten by the learner.
  //
  // Someone walked to the edge of that room and set this deliberately. Having
  // it silently replaced a hundred accepted marks later — by a figure derived
  // from the very students the boundary is meant to bound — would make the
  // control untrustworthy: staff would set it, watch it drift, and stop using
  // it. Samples keep accumulating either way, so `boundary_raw_p95` still
  // shows what the data WOULD suggest and the two can be compared.
  const manual = existing?.boundary_manual === true;
  const dueForRecompute =
    !manual &&
    samples >= BOUNDARY_MIN_SAMPLES_FOR_LEARNING && samples % BOUNDARY_RECOMPUTE_EVERY === 0;

  // Still surface what the data says about a manually-set room, without acting
  // on it — that is how a wrong manual boundary gets noticed.
  if (manual && samples >= BOUNDARY_MIN_SAMPLES_FOR_LEARNING &&
      samples % BOUNDARY_RECOMPUTE_EVERY === 0) {
    const sorted = [...deltas].sort((a, b) => a - b);
    out.boundary_raw_p95 = percentile(sorted, 95);
    out.wifi_indiscriminate = out.boundary_raw_p95 >= INDISCRIMINATE_P95_DB;
  }

  if (dueForRecompute) {
    const sorted = [...deltas].sort((a, b) => a - b);
    const p95 = percentile(sorted, 95);
    out.boundary_raw_p95 = p95;
    out.boundary_db = Math.max(BOUNDARY_CLAMP_MIN, Math.min(BOUNDARY_CLAMP_MAX, p95));
    out.boundary_updated_at = new Date().toISOString();
    out.wifi_indiscriminate = p95 >= INDISCRIMINATE_P95_DB;
  }
  return out;
}
