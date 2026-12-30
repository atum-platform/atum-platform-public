// Exact shapes of atum.workspace-transactions/1 messages the Drive broker reads and writes
// (spec/workspace-transactions/v1 contract.json): a value passes only with exactly its required
// keys, any of its optional keys, and each value valid — the contract checker's semantics.
import { LIMITS, validPath } from "./workspace-rules.ts";

type Check = (value: unknown) => boolean;
const object = (value: unknown): value is Record<string, unknown> => !!value && typeof value === "object" && !Array.isArray(value);
const pattern = (expression: RegExp, min = 0, max = Infinity): Check => value =>
  typeof value === "string" && [...value].length >= min && [...value].length <= max && expression.test(value);
const int = (min: number, max = Number.MAX_SAFE_INTEGER): Check => value => Number.isSafeInteger(value) && (value as number) >= min && (value as number) <= max;
const constant = (expected: unknown): Check => value => value === expected;
const oneOf = (...values: unknown[]): Check => value => values.includes(value);
const nullable = (check: Check): Check => value => value === null || check(value);
const array = (check: Check, max: number): Check => value => Array.isArray(value) && value.length <= max && value.every(check);
function shape(required: Record<string, Check>, optional: Record<string, Check> = {}): Check {
  return value => object(value)
    && Object.keys(required).every(key => Object.hasOwn(value, key) && required[key]!(value[key]))
    && Object.keys(value).every(key => Object.hasOwn(required, key) || (Object.hasOwn(optional, key) && optional[key]!(value[key])));
}

const uuid = pattern(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const sha256Hex = pattern(/^[0-9a-f]{64}$/u);
const etag = pattern(/^[!-~]+$/u, 1, 512);
const printable255 = pattern(/^[!-~]+$/u, 1, 255);
const timestamp = int(0);
const wsPath: Check = value => validPath(value);
const label = pattern(/^\/[!-~ ]+$/u, 2, 255);
const size = int(0, LIMITS.outputMaxBytes);
export const resource = shape({ storage: printable255, space: printable255, opaque: printable255 });
const outputState = oneOf("placed", "sibling", "unknown", "not_attempted");
const result = oneOf("committed", "committed_with_siblings", "stale_inputs", "unknown");
const changed = shape({ path: wsPath, expected: etag, actual: (value: unknown) => value === "absent" || etag(value) });
const dependencyCheck = shape({ at: timestamp, changed: array(changed, LIMITS.manifestMaxEntries) });
const placed = nullable(shape({ resource, etag }));
const task = (operation: string, extra: Record<string, Check> = {}) =>
  shape({ executorId: uuid, operation: constant(operation), leaseToken: uuid, grantId: uuid, taskId: uuid, ...extra });
const uniquePaths = (paths: string[]) => new Set(paths.map(path => path.toLowerCase())).size === paths.length;

export interface Placement { path: string; mode: "create" | "replace"; baseEtag: string | null; artifactId: string; sha256: string; }
export interface Dependency { resource: { storage: string; space: string; opaque: string }; path: string; etag: string; }
const placement: Check = value => shape({ path: wsPath, mode: oneOf("create", "replace"), baseEtag: nullable(etag), artifactId: uuid, sha256: sha256Hex })(value)
  && ((value as Record<string, unknown>).mode === "replace" || (value as Record<string, unknown>).baseEtag === null);

export const manifestRequest = task("ws_manifest");
/** Provider-only recovery for an old lease task; no Drive bytes are changed. */
export const abandonRequest = task("ws_abandon");
export const readRequest = task("ws_read", { resource, etag });
export const stageRequest = task("ws_stage", { artifactId: uuid, sha256: sha256Hex, size });
export const commitRequest: Check = value => task("ws_commit", { inputManifestHash: sha256Hex,
    dependencies: array(shape({ resource, path: wsPath, etag }), LIMITS.manifestMaxEntries), placements: array(placement, LIMITS.outputsMax) })(value)
  && uniquePaths((value as { placements: Placement[] }).placements.map(item => item.path));
/** The binding a record carries in its header; the transaction manifest is the body. */
export const recordRequest = shape({ executorId: uuid, leaseToken: uuid, grantId: uuid, taskId: uuid });

export const manifestEntry = shape({ path: wsPath, etag, size, sha256: sha256Hex, kind: oneOf("file", "container") });
export const manifestResponse = shape({ entries: array(manifestEntry, LIMITS.manifestMaxEntries), truncated: (v: unknown) => typeof v === "boolean",
  excluded: int(0, 1_000_000) });
export const stageResponse = shape({ artifactId: uuid, staged: (v: unknown) => typeof v === "boolean" });
export const commitResponse = shape({ result, dependencyCheck,
  outputs: array(shape({ path: wsPath, state: outputState, placed, siblingPath: nullable(wsPath) }), LIMITS.outputsMax) });

const input = shape({ resource, path: wsPath, etag, size, sha256: sha256Hex,
  source: pattern(/^(?:cloud|device:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$/u, 1, 300),
  localState: oneOf("clean", "dirty", "new", "absent") },
  { deviceRevision: shape({ inode: int(0), mtimeNs: pattern(/^[0-9]+$/u, 1, 24), size: int(0) }) });
const output = shape({ path: wsPath, mode: oneOf("create", "replace"), baseEtag: nullable(etag),
  artifact: shape({ sha256: sha256Hex, size, staged: shape({ artifactId: uuid }) }), state: outputState },
  { placed, siblingPath: nullable(wsPath) });
export const transactionManifest = shape({ v: constant(1), taskId: uuid, owner: uuid, agent: uuid, invocationId: uuid, leaseGeneration: int(1),
  workspace: shape({ resource, label }), inputs: array(input, LIMITS.hydrateMaxFiles), inputManifestHash: sha256Hex,
  outputs: array(output, LIMITS.outputsMax), deletionsProposed: array(wsPath, 1000), dependencyCheck, result });

export interface TransactionManifest {
  v: 1; taskId: string; owner: string; agent: string; invocationId: string; leaseGeneration: number;
  workspace: { resource: { storage: string; space: string; opaque: string }; label: string };
  inputs: unknown[]; inputManifestHash: string; outputs: Array<{ path: string; state: string }>; deletionsProposed: string[];
  dependencyCheck: { at: number; changed: unknown[] }; result: string;
}

// A Hermes host's form of every workspace step: the controller's shape with `leaseToken` replaced by
// the process's own identity. The shapes above stay the one definition of each step; `legacyShape`
// maps a host step onto them (a placeholder lease token in the place of the host fields), and
// `hostFieldsValid` checks the host fields themselves. A host step never carries a lease token.
export const HOST_FIELDS = ["processCredentialId", "operationId", "owner", "agent", "generation"] as const;
const PLACEHOLDER_LEASE = "00000000-0000-4000-8000-000000000000";
const hostFieldCheck = shape({ processCredentialId: sha256Hex, operationId: pattern(/^.+$/u, 1, 512), owner: uuid, agent: uuid, generation: int(1) });
export function hostFieldsValid(value: Record<string, unknown>): boolean {
  return !("leaseToken" in value) && hostFieldCheck(Object.fromEntries(HOST_FIELDS.map(field => [field, value[field]])));
}
export function legacyShape(value: Record<string, any>): Record<string, any> {
  if (!("processCredentialId" in value)) return value;
  const copy: Record<string, any> = { ...value };
  for (const field of HOST_FIELDS) delete copy[field];
  copy.leaseToken = PLACEHOLDER_LEASE;
  return copy;
}
