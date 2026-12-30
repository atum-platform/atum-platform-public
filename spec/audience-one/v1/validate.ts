import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

type JsonObject = Record<string, unknown>;

const root = dirname(fileURLToPath(import.meta.url));
const contractPath = join(root, "contract.json");
const pinPath = join(root, "PINNED-SHA256");
const bytes = readFileSync(contractPath);
const actualHash = createHash("sha256").update(bytes).digest("hex");
const expectedHash = readFileSync(pinPath, "utf8").trim();
const contract = JSON.parse(bytes.toString("utf8")) as JsonObject;

function fail(message: string): never {
  throw new Error(message);
}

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

function unique(values: string[], label: string): void {
  if (new Set(values).size !== values.length) fail(`${label} must be unique`);
}

if (actualHash !== expectedHash) fail(`contract hash mismatch: ${actualHash}`);
if (contract.profile !== "atum.audience-one/1") fail("unexpected profile");

const protocol = object(contract.protocol, "protocol");
if (protocol.published_action_release !== "0.7.1" || protocol.next_release !== "0.7.2") {
  fail("protocol release train changed");
}
if (protocol.compatibility !== "strictly-additive") fail("0.7.2 must remain strictly additive");
if (protocol.published_action_tag !== "atum-protocol-v0.7.1"
  || protocol.published_action_sha256 !== "f7e4b2037b88abad9f602e02c4e43080414958ce72bbcb16e107d91f2edd7887") {
  fail("published 0.7.1 baseline pin changed");
}

const allocations = array(contract.migration_allocations, "migration_allocations").map((value, index) =>
  object(value, `migration_allocations[${index}]`));
if (allocations.map((value) => value.number).join(",") !== "0029,0030") fail("migration allocation order changed");
if (allocations[0]?.owner !== "P1" || allocations[1]?.owner !== "P1") fail("P1 must own 0029 and 0030");

const requiredRouteIds = [
  "pairing.request", "pairing.exchange", "device.heartbeat", "execution.claim",
  "execution.renew", "execution.progress", "execution.settle", "device.revoke",
];
const authContexts = object(contract.auth_contexts, "auth_contexts");
const routes = array(contract.routes, "routes").map((value, index) => object(value, `routes[${index}]`));
const routeIds = routes.map((route) => String(route.id));
unique(routeIds, "route ids");
if (requiredRouteIds.some((routeId) => !routeIds.includes(routeId))) fail("required route missing");
for (const route of routes) {
  if (route.owner !== "P1") fail(`route ${String(route.id)} must be P1-owned`);
  if (!(String(route.auth) in authContexts)) fail(`route ${String(route.id)} has unknown auth context`);
  if (!String(route.path).startsWith("/api/")) fail(`route ${String(route.id)} must be route-owned`);
}
if (!String(authContexts.owner_session_path).includes("validates CSRF")) fail("device revoke auth must validate CSRF");

const dtos = object(contract.dtos, "dtos");
const requiredDtos = [
  "PairingRequest", "PairingOffer", "PairingExchange", "PairingGrant", "Heartbeat", "HeartbeatAck",
  "Claim", "ClaimResult", "Renew", "LeaseAck", "Progress", "ProgressAck", "Settle", "SettlementAck",
  "Revoke", "RevocationAck",
];
if (requiredDtos.some((name) => !(name in dtos))) fail("required DTO missing");
const revokeForbidden = strings(object(dtos.Revoke, "dto Revoke").forbidden, "Revoke.forbidden");
if (!revokeForbidden.includes("installation_id")) fail("Revoke must forbid body-selected installation_id");

const enums = object(contract.enums, "enums");
const enumBindings: Readonly<Record<string, Readonly<Record<string, string>>>> = {
  Heartbeat: { presence: "presence" },
  HeartbeatAck: { credential_state: "credential_state" },
  ClaimResult: { result: "claim_result" },
  Progress: { state: "progress_state" },
  ProgressAck: { authoritative_state: "execution_state" },
  Settle: { outcome: "settlement_outcome" },
  SettlementAck: { authoritative_state: "execution_state" },
  RevocationAck: { state: "installation_state" },
};

function vectorIssues(dtoName: string, value: JsonObject): Set<string> {
  const shape = object(dtos[dtoName], `dto ${dtoName}`);
  const required = strings(shape.required, `${dtoName}.required`);
  const optional = strings(shape.optional, `${dtoName}.optional`);
  const forbidden = shape.forbidden === undefined ? [] : strings(shape.forbidden, `${dtoName}.forbidden`);
  const allowed = new Set([...required, ...optional]);
  const issues = new Set<string>();
  if (value.profile !== contract.profile) issues.add("wrong_profile");
  if (required.some((field) => !(field in value))) issues.add("missing_required");
  if (Object.keys(value).some((field) => !allowed.has(field))) issues.add("undeclared_field");
  if (forbidden.some((field) => field in value)) issues.add("forbidden_field");
  for (const [field, enumName] of Object.entries(enumBindings[dtoName] ?? {})) {
    if (field in value && !strings(enums[enumName], `enums.${enumName}`).includes(String(value[field]))) {
      issues.add("invalid_enum");
    }
  }
  return issues;
}

const vectors = array(contract.vectors, "vectors").map((value, index) => object(value, `vectors[${index}]`));
if (vectors.length !== 18) fail("fixture count must remain 18");
const vectorNames = vectors.map((vector) => String(vector.name));
unique(vectorNames, "vector names");
for (const vector of vectors) {
  const dtoName = String(vector.dto);
  const value = object(vector.value, `vector ${String(vector.name)} value`);
  const issues = vectorIssues(dtoName, value);
  if (issues.size > 0) fail(`${String(vector.name)} failed: ${[...issues].join(", ")}`);
  console.log(`PASS ${String(vector.name)}`);
}

const negativeVectors = array(contract.negative_vectors, "negative_vectors").map((value, index) =>
  object(value, `negative_vectors[${index}]`));
if (negativeVectors.length !== 8) fail("rejection fixture count must remain 8");
const negativeNames = negativeVectors.map((vector) => String(vector.name));
unique(negativeNames, "negative vector names");
for (const vector of negativeVectors) {
  const issues = vectorIssues(String(vector.dto), object(vector.value, `negative vector ${String(vector.name)} value`));
  const expected = String(vector.rejection);
  if (!issues.has(expected)) fail(`${String(vector.name)} did not produce ${expected}: ${[...issues].join(", ")}`);
  console.log(`PASS rejects ${String(vector.name)}`);
}

const errors = array(contract.errors, "errors").map((value, index) => object(value, `errors[${index}]`));
unique(errors.map((error) => String(error.code)), "error codes");
for (const error of errors) {
  if (error.requires_retry_after === true && error.retryable !== true) fail(`${String(error.code)} retry guidance is inconsistent`);
}

const copy = array(contract.copy, "copy").map((value, index) => object(value, `copy[${index}]`));
const copyKeys = copy.map((entry) => String(entry.key));
unique(copyKeys, "copy keys");
for (const key of [
  "routing.machine", "routing.unpaired", "routing.offline", "proposal.expired", "proposal.cancelled",
  "proposal.decision_failed", "execution.revoked", "failure.owner_message", "completion.badge",
  "device.stale", "pairing.browser_code", "companion.transport_offline", "companion.integrity_failure",
  "companion.unpaired",
]) {
  if (!copyKeys.includes(key)) fail(`required copy key missing: ${key}`);
}
const copyParameters = object(contract.copy_parameters, "copy_parameters");
for (const entry of copy) {
  if (!String(entry.vi).trim() || !String(entry.en).trim()) fail(`copy ${String(entry.key)} must be bilingual`);
  const declared = strings(entry.parameters, `copy ${String(entry.key)} parameters`).sort();
  const placeholders = [...new Set([...`${String(entry.vi)} ${String(entry.en)}`.matchAll(/\{([a-z_]+)\}/g)]
    .map((match) => match[1]!))].sort();
  if (declared.join(",") !== placeholders.join(",")) fail(`copy ${String(entry.key)} parameter declaration drift`);
  for (const parameter of declared) if (!(parameter in copyParameters)) fail(`copy ${String(entry.key)} uses unknown parameter`);
}

const matrix = array(contract.state_matrix, "state_matrix").map((value, index) => object(value, `state_matrix[${index}]`));
unique(matrix.map((row) => `${String(row.surface)}:${String(row.state)}`), "state matrix rows");
for (const row of matrix) {
  if (!copyKeys.includes(String(row.copy_key))) fail(`state matrix ${String(row.state)} has unknown copy key`);
  for (const field of ["placement", "primary_action", "persistence", "timeout", "announcement", "voice"]) {
    if (!String(row[field] ?? "").trim()) fail(`state matrix ${String(row.state)} misses ${field}`);
  }
}
for (const requiredState of [
  "proposed", "expired", "cancelled", "decision_failed", "execution_revoked", "device_stale",
  "device_offline", "pairing_success", "pairing_failed", "companion_transport_offline", "companion_unpaired",
]) {
  if (!matrix.some((row) => row.state === requiredState)) fail(`required state matrix row missing: ${requiredState}`);
}

const transitions = object(contract.transitions, "transitions");
for (const [transitionName, enumName] of Object.entries({ pairing: "pairing_state", proposal: "proposal_state", installation: "installation_state", execution: "execution_state" })) {
  const allowedStates = new Set(strings(enums[enumName], `enums.${enumName}`));
  for (const transition of strings(transitions[transitionName], `transitions.${transitionName}`)) {
    const [from, to, extra] = transition.split("->");
    if (extra !== undefined || !from || !to || !allowedStates.has(from) || !allowedStates.has(to)) {
      fail(`invalid ${transitionName} transition: ${transition}`);
    }
  }
}
const executionTransitions = strings(transitions.execution, "transitions.execution");
for (const terminal of ["partial", "succeeded", "failed", "cancelled", "interrupted", "revoked"]) {
  if (executionTransitions.some((transition) => transition.startsWith(`${terminal}->`))) {
    fail(`terminal execution state has outgoing transition: ${terminal}`);
  }
}
const stateProjections = object(contract.state_projections, "state_projections");
for (const projection of ["execution.revoked", "progress.partial", "pairing.exchanged"]) {
  if (!String(stateProjections[projection] ?? "").trim()) fail(`missing state projection: ${projection}`);
}
if (!strings(contract.transport_rules, "transport_rules").some((rule) => rule.includes("only Settle.outcome partial"))) {
  fail("partial progress/receipt distinction is missing");
}

const viewModels = object(contract.view_models, "view_models");
for (const surface of ["browser", "companion"]) {
  const models = array(viewModels[surface], `view_models.${surface}`).map((value, index) =>
    object(value, `view_models.${surface}[${index}]`));
  unique(models.map((model) => String(model.name)), `${surface} view-model names`);
}

const serialized = JSON.stringify(contract);
for (const forbidden of ["platform_service_credential", "auth.users.id"]) {
  if (serialized.includes(forbidden)) fail(`forbidden authority phrase present: ${forbidden}`);
}
const settleVector = vectors.find((vector) => vector.dto === "Settle");
if (!settleVector) fail("settlement vector missing");
const settleValue = object(settleVector.value, "settlement vector value");
if (JSON.stringify(settleValue.resource_refs).includes('"url"')) fail("resource refs must be URL-free");

console.log(`PASS contract sha256 ${actualHash}`);
console.log(`PASS ${vectors.length} shared vectors and ${negativeVectors.length} rejections (TypeScript)`);
