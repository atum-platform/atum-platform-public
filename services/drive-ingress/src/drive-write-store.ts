import { createDriveWriteEngine } from "./drive-write.ts";
import {
  WRITE_KINDS,
  type AdvanceResult,
  type ClaimResult,
  type DriveWriteHandler,
  type DriveWriteRow,
  type DriveWriteStore,
  type InvalidateUnclaimedResult,
  type LiveReservationRecord,
  type OpenResult,
  type SettleResult,
  type WriteKind,
} from "./drive-write-types.ts";
import type { DriveIngressConfig, UploadLedger } from "./ingress.ts";

const SUBJECT_RE = /^[0-9A-HJKMNP-TV-Z]{26}$/;
const WRITE_KIND_SET: ReadonlySet<string> = new Set(WRITE_KINDS);
const DEFAULT_RPC_TIMEOUT_MS = 5_000;
const MAX_RPC_RESPONSE_BYTES = 1_048_576;

export interface DriveWriteRolloutConfig {
  enabled: boolean;
  grants: ReadonlySet<WriteKind>;
  canarySubjects?: ReadonlySet<string>;
}

/**
 * Parses RD-9 Drive + rollout flags strictly from environment variables (rendered from
 * `/atum/drive/drive_write_*` SSM parameters by `deploy/drive/production/render.py`).
 *
 * Three modes (§4.1):
 * - `ATUM_DRIVE_WRITE_ENABLED` absent  => `undefined` (**absent** mode: engine not wired,
 *   zero startup SQL calls, `/atum/drive-write/*` answers `403 route_not_allowed`).
 * - `ATUM_DRIVE_WRITE_ENABLED=false`   => `{ enabled: false, grants: empty }` (**off** mode:
 *   capability reports `rollout: "off"`, POST/transfer answer `403 rollout_withdrawn`,
 *   GET/DELETE remain served for in-flight recovery and cancellation).
 * - `ATUM_DRIVE_WRITE_ENABLED=true`    => `{ enabled: true, grants, canarySubjects? }` (**on** mode).
 *
 * Fails closed at startup on any malformed flag, unknown/duplicate grant, or bad subject.
 */
export function driveWriteEnvConfig(
  env: Record<string, string | undefined> = process.env,
): DriveWriteRolloutConfig | undefined {
  const rawEnabled = env.ATUM_DRIVE_WRITE_ENABLED;
  const rawGrants = env.ATUM_DRIVE_WRITE_GRANTS;
  const rawCanary = env.ATUM_DRIVE_WRITE_CANARY_SUBJECTS;

  const parsedGrants = parseDriveWriteGrants(rawGrants);
  const parsedCanary = parseDriveWriteCanarySubjects(rawCanary);

  if (rawEnabled === undefined) {
    return undefined;
  }
  if (rawEnabled === "false") {
    return {
      enabled: false,
      grants: new Set<WriteKind>(),
      ...(parsedCanary ? { canarySubjects: parsedCanary } : {}),
    };
  }
  if (rawEnabled === "true") {
    return {
      enabled: true,
      grants: parsedGrants,
      ...(parsedCanary ? { canarySubjects: parsedCanary } : {}),
    };
  }
  throw new Error("invalid_ATUM_DRIVE_WRITE_ENABLED");
}

function parseDriveWriteGrants(raw: string | undefined): ReadonlySet<WriteKind> {
  if (raw === undefined || raw === "none") return new Set<WriteKind>();
  if (raw.trim() !== raw || raw.length === 0) {
    throw new Error("invalid_ATUM_DRIVE_WRITE_GRANTS");
  }
  const parts = raw.split(",");
  const result = new Set<WriteKind>();
  for (const part of parts) {
    if (!WRITE_KIND_SET.has(part) || result.has(part as WriteKind)) {
      throw new Error("invalid_ATUM_DRIVE_WRITE_GRANTS");
    }
    result.add(part as WriteKind);
  }
  return result;
}

function parseDriveWriteCanarySubjects(raw: string | undefined): ReadonlySet<string> | undefined {
  if (raw === undefined || raw === "everyone") return undefined;
  if (raw.trim() !== raw || raw.length === 0) {
    throw new Error("invalid_ATUM_DRIVE_WRITE_CANARY_SUBJECTS");
  }
  const parts = raw.split(",");
  if (parts.length < 1 || parts.length > 32) {
    throw new Error("invalid_ATUM_DRIVE_WRITE_CANARY_SUBJECTS");
  }
  const result = new Set<string>();
  for (const part of parts) {
    if (!SUBJECT_RE.test(part) || result.has(part)) {
      throw new Error("invalid_ATUM_DRIVE_WRITE_CANARY_SUBJECTS");
    }
    result.add(part);
  }
  return result;
}

function isObject(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function expectRow(value: unknown): DriveWriteRow {
  if (!isObject(value)) throw new Error("drive_write_rpc_invalid_row");
  if (
    typeof value.operationKey !== "string" ||
    typeof value.fingerprintHex !== "string" ||
    typeof value.kind !== "string" ||
    typeof value.spaceId !== "string" ||
    typeof value.parentId !== "string" ||
    typeof value.onConflict !== "string" ||
    typeof value.declaredLength !== "number" ||
    typeof value.state !== "string" ||
    typeof value.phase !== "string" ||
    typeof value.sealed !== "boolean" ||
    typeof value.version !== "number" ||
    typeof value.createdAtMs !== "number" ||
    typeof value.updatedAtMs !== "number"
  ) {
    throw new Error("drive_write_rpc_invalid_row");
  }
  return value as unknown as DriveWriteRow;
}

async function boundedRpcJson(response: Response, maxBytes: number = MAX_RPC_RESPONSE_BYTES): Promise<unknown> {
  const bytes = new Uint8Array(await response.arrayBuffer());
  if (bytes.byteLength > maxBytes) throw new Error("drive_write_rpc_oversized");
  try {
    return JSON.parse(new TextDecoder().decode(bytes));
  } catch {
    throw new Error("drive_write_rpc_json");
  }
}

/**
 * PostgREST SQL adapter backed by the exact 7 `atum.drive_write_*` functions granted ONLY to
 * `atum_drive_ingress` (Migration `0644_drive_write_receipts_v1.sql`).
 */
export function supabaseDriveWriteStore(
  config: DriveIngressConfig,
  request: typeof fetch = fetch,
  timeoutMs: number = DEFAULT_RPC_TIMEOUT_MS,
): DriveWriteStore {
  const rpc = async (name: string, payload: Record<string, unknown>): Promise<unknown> => {
    const endpoint = new URL(`rest/v1/rpc/${name}`, config.supabaseUrl);
    const response = await request(endpoint, {
      method: "POST",
      redirect: "error",
      signal: AbortSignal.timeout(timeoutMs),
      headers: {
        Authorization: `Bearer ${config.authorityToken}`,
        apikey: config.supabaseApiKey,
        "Content-Type": "application/json",
        Accept: "application/json",
        "Content-Profile": "atum",
        "Accept-Profile": "atum",
      },
      body: JSON.stringify(payload),
    });
    if (!response.ok) {
      throw new Error(`drive_write_rpc_${name}_${response.status}`);
    }
    const raw = await boundedRpcJson(response);
    return Array.isArray(raw) && name !== "drive_write_live_reservations" ? raw[0] : raw;
  };

  return {
    async open(issuer, subject, input): Promise<OpenResult> {
      const res = await rpc("drive_write_open", { p_issuer: issuer, p_subject: subject, p_input: input });
      if (!isObject(res) || typeof res.status !== "string") throw new Error("drive_write_rpc_open");
      if (res.status === "ok" && typeof res.created === "boolean") {
        return { status: "ok", created: res.created, row: expectRow(res.row) };
      }
      if (res.status === "key_reused" || res.status === "too_many_intents" || res.status === "suspended") {
        return { status: res.status };
      }
      throw new Error("drive_write_rpc_open");
    },

    async claim(issuer, subject, input): Promise<ClaimResult> {
      const res = await rpc("drive_write_claim", { p_issuer: issuer, p_subject: subject, p_input: input });
      if (!isObject(res) || typeof res.status !== "string") throw new Error("drive_write_rpc_claim");
      if (res.status === "claimed") return { status: "claimed", row: expectRow(res.row) };
      if (res.status === "version_conflict") return { status: "version_conflict", row: expectRow(res.row) };
      if (
        res.status === "name_taken" ||
        res.status === "too_many_operations" ||
        res.status === "quota_exceeded" ||
        res.status === "suspended"
      ) {
        return { status: res.status };
      }
      throw new Error("drive_write_rpc_claim");
    },

    async invalidateUnclaimed(issuer, subject, operationKey, expectedVersion): Promise<InvalidateUnclaimedResult> {
      const res = await rpc("drive_write_settle", {
        p_issuer: issuer,
        p_subject: subject,
        p_input: {
          operationKey,
          expectedVersion,
          outcome: "failed",
          ground: "no_finish_possible",
          reason: "claim_invalidated",
          requiredPhase: "opened",
        },
      });
      if (!isObject(res) || typeof res.status !== "string") throw new Error("drive_write_rpc_invalidate");
      if (res.status === "settled") return { status: "invalidated", row: expectRow(res.row) };
      if (res.status === "version_conflict" || res.status === "rejected") {
        return { status: "version_conflict", row: expectRow(res.row) };
      }
      if (res.status === "not_found" || res.status === "suspended") {
        return { status: res.status };
      }
      throw new Error("drive_write_rpc_invalidate");
    },

    async advance(issuer, subject, input): Promise<AdvanceResult> {
      const res = await rpc("drive_write_advance", { p_issuer: issuer, p_subject: subject, p_input: input });
      if (!isObject(res) || typeof res.status !== "string") throw new Error("drive_write_rpc_advance");
      if (res.status === "advanced") return { status: "advanced", row: expectRow(res.row) };
      if (res.status === "version_conflict") return { status: "version_conflict", row: expectRow(res.row) };
      if (res.status === "invalid_phase") return { status: "invalid_phase", row: expectRow(res.row) };
      if (res.status === "not_found" || res.status === "suspended") return { status: res.status };
      throw new Error("drive_write_rpc_advance");
    },

    async settle(issuer, subject, input): Promise<SettleResult> {
      const res = await rpc("drive_write_settle", { p_issuer: issuer, p_subject: subject, p_input: input });
      if (!isObject(res) || typeof res.status !== "string") throw new Error("drive_write_rpc_settle");
      if (res.status === "settled") return { status: "settled", row: expectRow(res.row) };
      if (res.status === "version_conflict") return { status: "version_conflict", row: expectRow(res.row) };
      if (res.status === "rejected" && typeof res.reason === "string") {
        return { status: "rejected", reason: res.reason, row: expectRow(res.row) };
      }
      if (res.status === "not_found" || res.status === "suspended") return { status: res.status };
      throw new Error("drive_write_rpc_settle");
    },

    async read(issuer, subject, operationKey): Promise<DriveWriteRow | null> {
      const res = await rpc("drive_write_read", {
        p_issuer: issuer,
        p_subject: subject,
        p_operation_key: operationKey,
      });
      if (res === null || res === undefined) return null;
      return expectRow(res);
    },

    async reap(limit): Promise<{ released: Array<{ subject: string; operationKey: string }> }> {
      const res = await rpc("drive_write_reap", { p_limit: limit });
      if (!isObject(res) || !Array.isArray(res.released)) throw new Error("drive_write_rpc_reap");
      const released: Array<{ subject: string; operationKey: string }> = [];
      for (const item of res.released) {
        if (!isObject(item) || typeof item.subject !== "string" || typeof item.operationKey !== "string") {
          throw new Error("drive_write_rpc_reap");
        }
        released.push({ subject: item.subject, operationKey: item.operationKey });
      }
      return { released };
    },

    async liveReservations(): Promise<LiveReservationRecord[]> {
      const res = await rpc("drive_write_live_reservations", {});
      if (!Array.isArray(res)) throw new Error("drive_write_rpc_live_reservations");
      const records: LiveReservationRecord[] = [];
      for (const item of res) {
        if (
          !isObject(item) ||
          typeof item.subject !== "string" ||
          typeof item.operationKey !== "string" ||
          typeof item.byteLength !== "number" ||
          typeof item.createdAtMs !== "number"
        ) {
          throw new Error("drive_write_rpc_live_reservations");
        }
        records.push({
          subject: item.subject,
          operationKey: item.operationKey,
          byteLength: item.byteLength,
          createdAtMs: item.createdAtMs,
        });
      }
      return records;
    },
  };
}

/**
 * Wires the RD-9 Drive + engine from environment flags using the shared `UploadLedger`
 * and the PostgREST `atum_drive_ingress` SQL store. Returns `undefined` in `absent` mode
 * (default when `ATUM_DRIVE_WRITE_ENABLED` is unset).
 */
export function wireDriveWriteFromEnv(
  config: DriveIngressConfig,
  uploads: UploadLedger,
  env: Record<string, string | undefined> = process.env,
  deps: { store?: DriveWriteStore; deferSnapshotLoad?: boolean } = {},
): DriveWriteHandler | undefined {
  const rollout = driveWriteEnvConfig(env);
  if (!rollout) return undefined;
  const store = deps.store ?? supabaseDriveWriteStore(config);
  return createDriveWriteEngine({
    config,
    store,
    uploads,
    enabled: rollout.enabled,
    grants: rollout.grants,
    ...(rollout.canarySubjects ? { canarySubjects: rollout.canarySubjects } : {}),
    ...(deps.deferSnapshotLoad ? { deferSnapshotLoad: true } : {}),
  });
}
