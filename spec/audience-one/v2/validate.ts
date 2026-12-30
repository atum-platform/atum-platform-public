import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

type JsonObject = Record<string, unknown>;

const root = dirname(fileURLToPath(import.meta.url));
const contractPath = join(root, "contract-amendment.json");
const pinPath = join(root, "PINNED-SHA256");
const bytes = readFileSync(contractPath);
const actualHash = createHash("sha256").update(bytes).digest("hex");
const expectedHash = readFileSync(pinPath, "utf8").trim();
const contract = JSON.parse(bytes.toString("utf8")) as JsonObject;

function fail(message: string): never { throw new Error(message); }
function require(condition: boolean, message: string): void { if (!condition) fail(message); }
function object(value: unknown, label: string): JsonObject {
  if (value === null || typeof value !== "object" || Array.isArray(value)) fail(`${label} must be an object`);
  return value as JsonObject;
}
function array(value: unknown, label: string): unknown[] {
  if (!Array.isArray(value)) fail(`${label} must be an array`);
  return value;
}
function strings(value: unknown, label: string): string[] {
  const values = array(value, label);
  if (!values.every((entry) => typeof entry === "string")) fail(`${label} must contain strings`);
  return values as string[];
}
function expand(value: JsonObject, field: string): string {
  if (typeof value[field] === "string") return value[field] as string;
  const repeat = object(value[`${field}_repeat`], `${field}_repeat`);
  require(typeof repeat.text === "string" && Number.isInteger(repeat.count) && Number(repeat.count) >= 0,
    `${field}_repeat is invalid`);
  return (repeat.text as string).repeat(Number(repeat.count));
}
function scalarCount(value: string): number { return Array.from(value).length; }
function byteCount(value: string): number { return Buffer.byteLength(value, "utf8"); }
function instant(value: unknown): number {
  const parsed = typeof value === "string" ? Date.parse(value) : Number.NaN;
  return parsed;
}
function sha256(value: unknown): boolean { return typeof value === "string" && /^[0-9a-f]{64}$/.test(value); }

require(actualHash === expectedHash, `contract hash mismatch: ${actualHash}`);
require(contract.profile === "atum.audience-one/2", "unexpected profile");
const amends = object(contract.amends, "amends");
require(amends.profile === "atum.audience-one/1", "v2 must amend v1");
require(amends.sha256 === "1ad14c470aa6946db95cb324d012e56ecaba7066518086d8fa46f96dff47f6b9",
  "v1 base pin changed");

const milestones = object(contract.milestones, "milestones");
const personal = object(milestones.personal_mac_functional, "personal_mac_functional");
const distribution = object(milestones.distribution_ready_future, "distribution_ready_future");
require(personal.owner === "Minh", "personal Mac milestone owner changed");
require(strings(personal.not_required, "personal.not_required").includes("Apple notarization or stapling"),
  "notarization must remain deferred");
require(distribution.blocks_personal_mac_functional === false && distribution.blocks_general_distribution === true,
  "distribution gate boundary changed");

const ownership = object(contract.ownership, "ownership");
for (const lane of ["F1", "R1", "R2", "R3", "P5R", "O1", "I1"]) {
  require(strings(ownership[lane], `ownership.${lane}`).length > 0, `missing ${lane} ownership`);
}
const authority = object(contract.execution_authority, "execution_authority");
require(strings(authority.executor_kinds, "executor_kinds").join(",") === "provider,device",
  "executor kinds or server ordering changed");
const forbiddenClientFields = strings(authority.forbidden_client_fields, "forbidden_client_fields");
for (const field of ["owner_id", "executor_kind", "app_version_id", "installation_id", "scope_fingerprint"]) {
  require(forbiddenClientFields.includes(field), `missing forbidden client field ${field}`);
}

const provider = object(contract.provider_transport, "provider_transport");
require(provider.method === "POST" && provider.path === "/api/atum/actions/execute", "provider endpoint changed");
require(object(provider.headers, "provider headers")["Idempotency-Key"] === "immutable execution_id",
  "provider idempotency authority changed");
const device = object(contract.device_transport, "device_transport");
require(strings(device.claimed_execution_required, "claimed_execution_required").includes("execution_request"),
  "device claim must carry full execution request");
require(strings(device.claimed_execution_required, "claimed_execution_required").includes("scope_fingerprint"),
  "device claim must carry approved scope fingerprint");
for (const field of ["execution_request_key_id", "execution_request_signature"]) {
  require(strings(device.claimed_execution_required, "claimed_execution_required").includes(field),
    `device claim must carry ${field}`);
}

const bounds = object(contract.bounds, "bounds");
const requestBounds = object(bounds.request_text, "request_text bounds");
const localeBounds = object(bounds.locale, "locale bounds");
const contextBounds = object(bounds.bounded_turn_context, "context bounds");
const memoryBounds = object(bounds.owner_memory, "memory bounds");
require(requestBounds.unicode_scalars_max === 20_000 && requestBounds.utf8_bytes_max === 80_000,
  "request bounds changed");
require(localeBounds.unicode_scalars_max === 35 && localeBounds.utf8_bytes_max === 140, "locale bounds changed");
require(contextBounds.items_max === 20 && memoryBounds.items_max === 50, "collection bounds changed");

const projection = object(contract.browser_projection, "browser_projection");
const browserRoutes = object(projection.routes, "browser routes");
require(browserRoutes.discovery === "GET /api/conversations/{conversation_id}/actions", "discovery route changed");
require(browserRoutes.detail === "GET /api/actions/{proposal_id}"
  && browserRoutes.decision === "POST /api/actions/{proposal_id}/decision"
  && browserRoutes.completions === "GET /api/actions/completions"
  && browserRoutes.completion_viewed === "POST /api/actions/{execution_id}/viewed"
  && browserRoutes.devices === "GET /api/devices", "browser route set changed");
const projectionRequired = strings(projection.action_projection_required, "action_projection_required");
const additionalProjectionRequired = strings(projection.additional_action_projection_required,
  "additional_action_projection_required");
for (const field of ["proposal_id", "source_message_id", "app_name", "confirmation_tier", "progress",
  "failure_message_id", "reconciliation_deadline"]) {
  require(projectionRequired.includes(field), `projection field missing: ${field}`);
}
const replay = object(contract.replay_and_versioning, "replay_and_versioning");
require(strings(replay.journal_identity, "journal_identity").join(",")
  === "execution_id,proposal_id,request_fingerprint,scope_fingerprint", "journal identity changed");
require(String(replay.no_wedge_rule).includes("cannot leave a queued execution"), "version wedge rule missing");

function vectorIssues(kind: string, value: JsonObject): Set<string> {
  const issues = new Set<string>();
  if (kind === "forbidden_client_field") {
    if (Object.keys(value).some((field) => forbiddenClientFields.includes(field))) issues.add("forbidden_client_field");
    return issues;
  }
  if (kind === "authority") {
    const approved = instant(value.approved_at);
    const scopeExpiry = instant(value.scope_expires_at);
    const proposalExpiry = instant(value.proposal_expires_at);
    const policyExpiry = instant(value.policy_expires_at);
    if (!strings(authority.executor_kinds, "executor_kinds").includes(String(value.executor_kind))
      || value.max_executions !== 1
      || !sha256(value.request_fingerprint) || !sha256(value.scope_fingerprint)
      || ![approved, scopeExpiry, proposalExpiry, policyExpiry].every(Number.isFinite)
      || approved >= scopeExpiry || scopeExpiry - approved > 86_400_000
      || scopeExpiry > proposalExpiry || scopeExpiry > policyExpiry) issues.add("scope_authority");
    return issues;
  }
  if (kind === "bounds") {
    const requestText = expand(value, "request_text");
    const locale = expand(value, "locale");
    const context = strings(value.bounded_turn_context, "bounded_turn_context");
    const memory = strings(value.owner_memory, "owner_memory");
    if (scalarCount(requestText) < 1 || scalarCount(requestText) > Number(requestBounds.unicode_scalars_max)
      || byteCount(requestText) > Number(requestBounds.utf8_bytes_max)
      || scalarCount(locale) < Number(localeBounds.unicode_scalars_min)
      || scalarCount(locale) > Number(localeBounds.unicode_scalars_max)
      || byteCount(locale) > Number(localeBounds.utf8_bytes_max)
      || context.length > Number(contextBounds.items_max)
      || context.some((item) => scalarCount(item) < 1
        || scalarCount(item) > Number(contextBounds.item_unicode_scalars_max)
        || byteCount(item) > Number(contextBounds.item_utf8_bytes_max))
      || memory.length > Number(memoryBounds.items_max)
      || memory.some((item) => scalarCount(item) < 1
        || scalarCount(item) > Number(memoryBounds.content_unicode_scalars_max)
        || byteCount(item) > Number(memoryBounds.content_utf8_bytes_max))) issues.add("bounds");
    return issues;
  }
  if (kind === "replay") {
    const stored = strings(value.stored, "stored replay identity");
    const offered = strings(value.offered, "offered replay identity");
    if (stored.length !== 4 || offered.length !== 4 || stored.some((entry, index) => entry !== offered[index])) {
      issues.add("idempotency_conflict");
    }
    return issues;
  }
  if (kind === "projection") {
    if ([...projectionRequired, ...additionalProjectionRequired].some((field) => !(field in value))) {
      issues.add("missing_projection_field");
    }
    return issues;
  }
  issues.add("unknown_vector_kind");
  return issues;
}

const vectors = array(contract.vectors, "vectors").map((value, index) => object(value, `vectors[${index}]`));
require(vectors.length === 5, "fixture count must remain 5");
for (const vector of vectors) {
  const issues = vectorIssues(String(vector.kind), object(vector.value, `vector ${String(vector.name)} value`));
  require(issues.size === 0, `${String(vector.name)} failed: ${[...issues].join(", ")}`);
  console.log(`PASS ${String(vector.name)}`);
}
const negatives = array(contract.negative_vectors, "negative_vectors")
  .map((value, index) => object(value, `negative_vectors[${index}]`));
require(negatives.length === 7, "rejection fixture count must remain 7");
for (const vector of negatives) {
  const issues = vectorIssues(String(vector.kind), object(vector.value, `negative ${String(vector.name)} value`));
  require(issues.has(String(vector.rejection)), `${String(vector.name)} did not produce ${String(vector.rejection)}`);
  console.log(`PASS rejects ${String(vector.name)}`);
}

console.log(`PASS amendment sha256 ${actualHash}`);
console.log(`PASS ${vectors.length} shared vectors and ${negatives.length} rejections (TypeScript)`);
