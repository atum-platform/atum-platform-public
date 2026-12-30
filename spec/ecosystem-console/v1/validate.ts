import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

type JsonObject = Record<string, unknown>;

const root = dirname(fileURLToPath(import.meta.url));
const contractBytes = readFileSync(join(root, "observability-contract.json"));
const contract = JSON.parse(contractBytes.toString("utf8")) as JsonObject;
const fail = (message: string): never => { throw new Error(message); };
const isObject = (value: unknown): value is JsonObject =>
  typeof value === "object" && value !== null && !Array.isArray(value);
const exactKeys = (value: JsonObject, expected: string[]): boolean =>
  Object.keys(value).sort().join("\0") === [...expected].sort().join("\0");
const asStrings = (value: unknown, name: string): string[] => {
  if (!Array.isArray(value) || !value.every((item) => typeof item === "string")) fail(`${name} must be strings`);
  return value;
};
const eventContract = contract.event as JsonObject;
const requiredFields = asStrings(eventContract.required_fields, "required_fields");
const levels = new Set(asStrings(eventContract.levels, "levels"));
const outcomes = new Set(asStrings(eventContract.outcome_classes, "outcome_classes"));
const durations = new Set(asStrings(eventContract.duration_buckets, "duration_buckets"));
const sources = new Set(asStrings(eventContract.correlation_sources, "correlation_sources"));
const registeredCodes = new Set(asStrings(eventContract.registered_stable_codes, "registered_stable_codes"));
const registeredServices = new Set(asStrings(eventContract.registered_services, "registered_services"));
const registeredRoutes = new Set(asStrings(eventContract.registered_route_templates, "registered_route_templates"));
const registeredOperations = new Set(asStrings(eventContract.registered_operations, "registered_operations"));
const registeredLabels = new Set(asStrings(eventContract.registered_authority_labels, "registered_authority_labels"));
const registeredFrames = new Set((eventContract.registered_top_frames as JsonObject[]).map((item) =>
  `${String(item.module)}\0${String(item.function)}`));
const stable = /^[a-z][a-z0-9_.]{2,63}$/;
const label = /^[a-z][a-z0-9_.:-]{1,63}$/;
const route = /^\/[A-Za-z0-9_{}./:-]{1,159}$/;
const frame = /^[A-Za-z][A-Za-z0-9_./-]{0,127}$/;
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
const dynamicUuid = /[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}/i;

function validateEvent(value: unknown): boolean {
  if (!isObject(value) || !exactKeys(value, requiredFields)) return false;
  if (value.profile !== contract.profile || typeof value.occurred_at !== "string"
    || Number.isNaN(Date.parse(value.occurred_at)) || !value.occurred_at.endsWith("Z")) return false;
  if (!levels.has(String(value.level)) || !stable.test(String(value.stable_code))
    || !registeredCodes.has(String(value.stable_code))
    || !stable.test(String(value.service)) || !registeredServices.has(String(value.service))
    || !stable.test(String(value.operation)) || !registeredOperations.has(String(value.operation))
    || !outcomes.has(String(value.outcome_class)) || !durations.has(String(value.duration_bucket))) return false;
  if (!route.test(String(value.route_template)) || String(value.route_template).includes("?")
    || dynamicUuid.test(String(value.route_template))
    || !registeredRoutes.has(String(value.route_template))) return false;
  if (!Number.isInteger(value.retry_count) || Number(value.retry_count) < 0
    || Number(value.retry_count) > Number(eventContract.maximum_retry_count)) return false;
  if (!Array.isArray(value.authority_labels)
    || value.authority_labels.length > Number(eventContract.maximum_authority_labels)
    || !value.authority_labels.every((item) => typeof item === "string" && label.test(item)
      && registeredLabels.has(item))) return false;
  if (!isObject(value.correlation) || !exactKeys(value.correlation, ["source", "id"])
    || !sources.has(String(value.correlation.source)) || !uuid.test(String(value.correlation.id))) return false;
  if (!isObject(value.normalized_top_frame)
    || !exactKeys(value.normalized_top_frame, ["module", "function"])
    || !frame.test(String(value.normalized_top_frame.module))
    || !frame.test(String(value.normalized_top_frame.function))
    || String(value.normalized_top_frame.module).startsWith("/")
    || !registeredFrames.has(`${String(value.normalized_top_frame.module)}\0${String(value.normalized_top_frame.function)}`)) return false;
  return Buffer.byteLength(JSON.stringify(value), "utf8") <= Number(contract.maximum_event_bytes);
}

function validateSerializedEvent(input: Uint8Array): boolean {
  if (input.byteLength > Number(contract.maximum_event_bytes)) return false;
  try {
    return validateEvent(JSON.parse(Buffer.from(input).toString("utf8")));
  } catch {
    return false;
  }
}

function positive(name: string): JsonObject {
  const vectors = contract.positive_vectors as JsonObject[];
  return structuredClone(vectors.find((item) => item.name === name)?.value as JsonObject
    ?? fail(`missing positive vector ${name}`));
}

function mutate(fixture: JsonObject): JsonObject {
  const value = positive(String(fixture.source));
  switch (fixture.mutation) {
    case "add_root": case "set_root":
      value[String(fixture.field)] = fixture.value;
      break;
    case "add_correlation": case "set_correlation":
      (value.correlation as JsonObject)[String(fixture.field)] = fixture.value;
      break;
    case "set_frame":
      (value.normalized_top_frame as JsonObject)[String(fixture.field)] = fixture.value;
      break;
    default:
      fail(`unknown mutation ${String(fixture.mutation)}`);
  }
  return value;
}

const actualHash = createHash("sha256").update(contractBytes).digest("hex");
const pinnedHash = readFileSync(join(root, "PINNED-SHA256"), "utf8").trim();
if (actualHash !== pinnedHash) fail(`hash mismatch: expected ${pinnedHash}, got ${actualHash}`);
if (contract.profile !== "atum.ecosystem-console.observability/1" || contract.stage !== "WS8a"
  || contract.status !== "frozen" || contract.maximum_event_bytes !== 8192) fail("contract metadata drift");
if ((contract.positive_vectors as JsonObject[]).length !== 2
  || (contract.negative_vectors as JsonObject[]).length !== 22) fail("vector count drift");

for (const item of contract.positive_vectors as JsonObject[]) {
  const serialized = Buffer.from(JSON.stringify(item.value), "utf8");
  if (!validateEvent(item.value) || !validateSerializedEvent(serialized)) fail(`${String(item.name)} was rejected`);
  console.log(`PASS ${String(item.name)}`);
}
for (const item of contract.negative_vectors as JsonObject[]) {
  if (item.mutation === "oversize_transport") {
    const serialized = Buffer.from(JSON.stringify(positive(String(item.source))), "utf8");
    const padded = Buffer.concat([serialized, Buffer.alloc(Number(item.padding_bytes), 0x20)]);
    if (validateSerializedEvent(padded)) fail(`${String(item.name)} was accepted`);
  } else if (validateEvent(mutate(item))) fail(`${String(item.name)} was accepted`);
  console.log(`PASS rejects ${String(item.name)}`);
}
console.log(`ECOSYSTEM_CONSOLE_OBSERVABILITY_CONTRACT_OK positive=2 negative=22 sha256=${actualHash}`);
