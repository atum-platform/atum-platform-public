// Pure rules of atum.workspace-transactions/1 (spec/workspace-transactions/v1; S1 build plan
// §3.6) that the Drive broker applies: the frozen limits, workspace-relative paths, the engine's
// exclusion list, sibling names and the placement decision. No I/O lives here.

export const LIMITS = {
  manifestMaxEntries: 5000,
  manifestMaxDepth: 16,
  outputsMax: 16,
  outputMaxBytes: 33_554_432,
  totalMaxBytes: 67_108_864,
  putTimeoutMs: 120_000,
  hydrateMaxBytes: 67_108_864,
  hydrateMaxFiles: 2000,
} as const;

export interface ResourceId { storage: string; space: string; opaque: string; }
export type WsReason = "invalid" | "not_eligible" | "stale_term" | "grant_revoked" | "excluded_name" | "too_large" | "too_many"
  | "depth_exceeded" | "not_found" | "conflict" | "unknown";
export const WS_REASONS: readonly WsReason[] = ["invalid", "not_eligible", "stale_term", "grant_revoked", "excluded_name", "too_large",
  "too_many", "depth_exceeded", "not_found", "conflict", "unknown"];

/** A refusal the broker answers with the contract's `ws.error` envelope. */
export class WorkspaceError extends Error {
  readonly reason: WsReason;
  readonly status: 400 | 403 | 404 | 409 | 412 | 503;
  constructor(reason: WsReason, status?: 400 | 403 | 404 | 409 | 412 | 503) {
    super(reason);
    this.reason = reason;
    this.status = status ?? statusFor(reason);
  }
}
export function statusFor(reason: WsReason): 400 | 403 | 404 | 409 | 412 | 503 {
  switch (reason) {
    case "invalid": case "too_large": case "too_many": case "depth_exceeded": return 400;
    case "not_eligible": case "stale_term": case "grant_revoked": case "excluded_name": return 403;
    case "not_found": return 404;
    case "conflict": return 409;
    default: return 503;
  }
}
export const wsError = (error: WorkspaceError) => ({ error: `matrix_${error.status}`, details: { reason: error.reason } });

/** A workspace-relative path: no leading or trailing slash, no empty, "." or ".." segment, no
 * backslash or control character, at most 1024 UTF-8 bytes and 16 levels. */
export function validPath(value: unknown): value is string {
  if (typeof value !== "string" || value.length < 1 || Buffer.byteLength(value, "utf8") > 1024) return false;
  if (/[\u0000-\u001f\u007f\\]/u.test(value) || value.startsWith("/") || value.endsWith("/")) return false;
  const segments = value.split("/");
  return segments.length <= LIMITS.manifestMaxDepth && segments.every(segment => segment !== "" && segment !== "." && segment !== "..");
}

// The engine's exclusion list (contract `exclusions`; the same rules as SQL
// atum_private.cloud_workspace_excluded): never hydrated, never written. Case-insensitive.
const EXCLUDED_SEGMENTS = new Set([".hermes", ".atum", ".git", ".ssh", ".gnupg", ".aws", ".kube", ".docker", "node_modules", "__pycache__",
  ".venv", "venv", ".tox", ".cache", ".pytest_cache", ".mypy_cache", ".trash", ".trashes", ".fseventsd", ".spotlight-v100",
  ".temporaryitems", ".documentrevisions-v100"]);
const EXCLUDED_LEAF = new RegExp([
  "^\\.env", "^\\.(netrc|npmrc|pypirc|git-credentials)$", "^id_(rsa|dsa|ecdsa|ed25519)",
  "\\.(pem|key|p12|pfx|jks|keystore|kdbx)$", "\\.(db|sqlite|sqlite3)$", "\\.(db|sqlite|sqlite3)-", "-(wal|shm|journal)$",
  "^\\.ds_store$", "^\\._", "^~\\$", "^\\.~lock\\.", "\\.(part|filepart|crdownload|sock|socket)$", "~$", "^\\..*\\.sw[a-p]$",
  "^\\.atum-drive", "^\\._?sync_.*\\.db", "^\\.csync_journal\\.db", "^\\.owncloudsync\\.log", "^\\.sync-exclude\\.lst$",
].join("|"), "u");
export function excluded(path: string): boolean {
  const segments = path.toLowerCase().split("/");
  return segments.some(segment => EXCLUDED_SEGMENTS.has(segment)) || EXCLUDED_LEAF.test(segments[segments.length - 1] ?? "");
}

/** `"<name> (T <yyyy-mm-dd> <task8>)<.ext>"` beside the original (contract `sibling_naming`). */
export function siblingPath(path: string, isoDate: string, taskId: string): string {
  const slash = path.lastIndexOf("/");
  const directory = slash >= 0 ? path.slice(0, slash + 1) : "";
  const base = slash >= 0 ? path.slice(slash + 1) : path;
  const dot = base.lastIndexOf(".");
  const stem = dot > 0 ? base.slice(0, dot) : base;
  const extension = dot > 0 ? base.slice(dot) : "";
  return `${directory}${stem} (T ${isoDate} ${taskId.slice(0, 8)})${extension}`;
}

export interface PlacementOutput { path: string; mode: "create" | "replace"; baseEtag: string | null; }
export interface ServerFact { present: boolean; etag?: string; excluded?: boolean; }
export type Decision = { decision: "place"; reason: null } | { decision: "sibling"; reason: "input_changed" | "etag_conflict" }
  | { decision: "refused"; reason: "excluded_name" };
/**
 * The S1 rule: a write to an excluded name is refused; any changed input makes every output a
 * sibling; a create places only where nothing is; a replace places only over its base ETag.
 */
export function decidePlacement(output: PlacementOutput, server: ServerFact, inputChanged: boolean): Decision {
  if (server.excluded || excluded(output.path)) return { decision: "refused", reason: "excluded_name" };
  if (inputChanged) return { decision: "sibling", reason: "input_changed" };
  if (output.mode === "create") return server.present ? { decision: "sibling", reason: "etag_conflict" } : { decision: "place", reason: null };
  if (server.present && output.baseEtag !== null && output.baseEtag === server.etag) return { decision: "place", reason: null };
  return { decision: "sibling", reason: "etag_conflict" };
}

export type OutputState = "placed" | "sibling" | "unknown" | "not_attempted";
export type CommitResult = "committed" | "committed_with_siblings" | "stale_inputs" | "unknown";
/** Unknown outranks a stale input, which outranks a sibling; an output never attempted leaves the
 * transaction unconfirmed. */
export function commitResult(states: OutputState[], changed: Array<{ actual: string }>): CommitResult {
  if (states.some(state => state === "unknown" || state === "not_attempted")) return "unknown";
  if (changed.some(change => change.actual === "absent")) return "stale_inputs";
  if (states.some(state => state === "sibling")) return "committed_with_siblings";
  return "committed";
}

export const sameResource = (a: ResourceId, b: ResourceId) => a.storage === b.storage && a.space === b.space && a.opaque === b.opaque;
export const printable = (value: unknown, maximum: number): value is string =>
  typeof value === "string" && value.length >= 1 && value.length <= maximum && /^[!-~]+$/u.test(value);
export function validResource(value: unknown): value is ResourceId {
  if (!value || typeof value !== "object" || Array.isArray(value)) return false;
  const keys = Object.keys(value).sort();
  const v = value as Record<string, unknown>;
  return keys.join(",") === "opaque,space,storage" && printable(v.storage, 255) && printable(v.space, 255) && printable(v.opaque, 255);
}
