import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { array, type Check, constant, int, nullable, object, oneOf, pattern, shape, timestamp, uuid } from "./contract-shape.ts";

// Exact-key validators for atum.workspace-transactions/1 (spec/workspace-transactions/v1; S1
// build plan §3.6), owned by WS-5 and imported by the controller route (matrix-cloud-controller.ts)
// and the owner route (matrix-cloud-domain.ts). A request that is not exactly its shape is refused
// with 400 invalid before any SQL; an authority answer that is not its shape is 503. SQL
// (supabase/migrations/0178) re-checks every rule; these validators only keep the edge exact.
//
// The controller's `files` resource carries the contract's five operations (ws_manifest, ws_read,
// ws_stage, ws_commit, ws_place) plus this provider's own lookup `ws_grant`. The contract names
// `ws_place` without freezing its body: here it is the Drive broker's write-side step, sent with the
// controller's own credential while the broker works for it — `activate` (the grant's folder now
// exists), `guard` (before each write), `finish` (the commit's outcome) and `record` (the
// controller's transaction manifest, written once to <ws>/.atum/tasks/).

export const WORKSPACE_LIMITS = {
  manifestMaxEntries: 5000,
  manifestMaxDepth: 16,
  outputsMax: 16,
  outputMaxBytes: 33_554_432,
  totalMaxBytes: 67_108_864,
} as const;

const sha256Hex = pattern(/^[0-9a-f]{64}$/u);
const etag = pattern(/^[!-~]+$/u, 1, 512);
const printable255 = pattern(/^[!-~]+$/u, 1, 255);
const resource = shape({ storage: printable255, space: printable255, opaque: printable255 });
/** A workspace-relative path: no leading or trailing slash, no empty, "." or ".." segment, no
 * backslash or control character, at most 1024 UTF-8 bytes and 16 levels. */
export const workspacePath: Check = value => {
  if (typeof value !== "string" || value.length < 1 || Buffer.byteLength(value, "utf8") > 1024) return false;
  if (/[\u0000-\u001f\u007f\\]/u.test(value) || value.startsWith("/") || value.endsWith("/")) return false;
  const segments = value.split("/");
  return segments.length <= WORKSPACE_LIMITS.manifestMaxDepth && segments.every(segment => segment !== "" && segment !== "." && segment !== "..");
};
const label = pattern(/^\/[!-~ ]+$/u, 2, 255);
const size = int(0, WORKSPACE_LIMITS.outputMaxBytes);
const outputState = oneOf("placed", "sibling", "unknown", "not_attempted");
const result = oneOf("committed", "committed_with_siblings", "stale_inputs", "unknown");
const changed = shape({ path: workspacePath, expected: etag, actual: (value: unknown) => value === "absent" || etag(value) });
const dependencyCheck = shape({ at: timestamp, changed: array(changed, WORKSPACE_LIMITS.manifestMaxEntries) });
const placement: Check = value => shape({ path: workspacePath, mode: oneOf("create", "replace"), baseEtag: nullable(etag), artifactId: uuid, sha256: sha256Hex })(value)
  && ((value as Record<string, unknown>).mode === "replace" || (value as Record<string, unknown>).baseEtag === null);
const placedOutput = shape({ path: workspacePath, state: outputState, placed: nullable(shape({ resource, etag })), siblingPath: nullable(workspacePath) });

const task = (operation: string, extra: Record<string, Check> = {}) =>
  shape({ executorId: uuid, operation: constant(operation), leaseToken: uuid, grantId: uuid, taskId: uuid, ...extra });
const place = (step: string, extra: Record<string, Check> = {}, optional: Record<string, Check> = {}) =>
  shape({ executorId: uuid, operation: constant("ws_place"), leaseToken: uuid, grantId: uuid, taskId: uuid, step: constant(step), ...extra }, optional);
const uniquePaths = (paths: string[]) => new Set(paths.map(path => path.toLowerCase())).size === paths.length;

const REQUESTS: Record<string, Check> = {
  ws_grant: shape({ executorId: uuid, operation: constant("ws_grant") }),
  ws_manifest: task("ws_manifest"),
  ws_abandon: task("ws_abandon"),
  ws_read: task("ws_read", { resource, etag }),
  ws_stage: task("ws_stage", { artifactId: uuid, sha256: sha256Hex, size }),
  ws_commit: value => task("ws_commit", {
      inputManifestHash: sha256Hex,
      dependencies: array(shape({ resource, path: workspacePath, etag }), WORKSPACE_LIMITS.manifestMaxEntries),
      placements: array(placement, WORKSPACE_LIMITS.outputsMax),
    })(value) && uniquePaths(((value as { placements: Array<{ path: string }> }).placements).map(item => item.path)),
  ws_place: value => {
    if (!object(value)) return false;
    switch (value.step) {
      case "activate": return place("activate", { resource }, { previous: resource })(value);
      case "guard": return place("guard", { admissionId: uuid })(value);
      case "finish": return place("finish", { admissionId: uuid,
        result: shape({ result, dependencyCheck, outputs: array(placedOutput, WORKSPACE_LIMITS.outputsMax) }) })(value);
      case "record": return place("record", { recordSha256: sha256Hex,
        summary: shape({ result, inputManifestHash: sha256Hex, outputs: array(shape({ path: workspacePath, state: outputState }), WORKSPACE_LIMITS.outputsMax) }) })(value);
      default: return false;
    }
  },
};

/** A `ws_*` operation on the controller's `files` resource. */
export function wsOperationInput(value: unknown): Record<string, unknown> {
  const operation = object(value) && typeof value.operation === "string" ? value.operation : "";
  const check = Object.hasOwn(REQUESTS, operation) ? REQUESTS[operation] : undefined;
  if (!check || !check(value)) throw new CloudAuthorityError(400, "invalid");
  return value as Record<string, unknown>;
}

/** The owner's POST /api/matrix/v1/cloud/workspaces body ({agentPrincipal}). */
export function workspaceGrantInput(value: unknown): Record<string, unknown> {
  if (!shape({ agentPrincipal: uuid })(value)) throw new CloudAuthorityError(400, "invalid");
  return value as Record<string, unknown>;
}

const grantResponse = shape({ grantId: uuid, agentPrincipal: uuid, label, createdAt: timestamp });
/** The grant DA answers the owner with; anything else never reaches a client. */
export function workspaceGrantResult(value: unknown): Record<string, unknown> {
  if (!grantResponse(value)) throw new CloudAuthorityError(503, "unavailable");
  return value as Record<string, unknown>;
}

type Rpc = (name: string, args: Record<string, unknown>) => Promise<unknown>;
/**
 * POST /cloud/workspaces for matrix-cloud-domain.ts's `workspaces` dependency: create-or-get the
 * agent's workspace grant (atum.cloud_workspace_grant_request). The grant is pending until the
 * agent's first manifest, when the Drive broker creates `/Agents/<name>` in the owner's personal
 * space and activates it, so no route of the Shell ever reaches OpenCloud.
 */
export function cloudWorkspaces(rpc: Rpc) {
  return async (owner: { principal: string }, input: Record<string, unknown>): Promise<Record<string, unknown>> =>
    workspaceGrantResult(await rpc("cloud_workspace_grant_request", { p_owner: owner.principal, p_input: workspaceGrantInput(input) }));
}
