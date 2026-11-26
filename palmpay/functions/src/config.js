import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const __dirname = dirname(fileURLToPath(import.meta.url));
const MODEL_FILE = JSON.parse(readFileSync(join(__dirname, "..", "deploy_config.json"), "utf8"));

// All money is integer paise. RBI offline framework: ₹500/txn, ₹2,000 cumulative.
export const DEFAULT_LIMITS = Object.freeze({
  offline_per_txn_paise: 50_000,
  offline_total_paise: 200_000,
  online_palm_only_max_paise: 50_000, // above this, palm + PIN
  online_per_txn_max_paise: 1_000_000,
  slice_max_paise: 100_000,
  slice_ttl_hours: 24,
  template_ttl_days: 7,
  late_sync_grace_hours: 48,
  overcommit: 1.0,
  pin_max_attempts: 5,
  pin_lockout_minutes: 30,
  topup_min_paise: 100,
  topup_max_paise: 1_000_000,
  wallet_max_paise: 1_000_000,
});

export const MODEL = Object.freeze({
  threshold: Number(MODEL_FILE["verification_threshold_FAR_0.1pct"]),
  modelVersion: String(MODEL_FILE.model_version),
  dim: Number(MODEL_FILE.embedding_dim ?? 256),
});

export async function loadLimits(db) {
  const snap = await db.doc("config/limits").get();
  return { ...DEFAULT_LIMITS, ...(snap.exists ? snap.data() : {}) };
}
