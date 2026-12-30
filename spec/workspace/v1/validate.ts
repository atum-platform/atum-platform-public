import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

type Obj = Record<string, any>;

const root = dirname(fileURLToPath(import.meta.url));
const contractBytes = readFileSync(join(root, "workspace-contract.json"));
const contract = JSON.parse(contractBytes.toString("utf8")) as Obj;
const MAX_FRAME = 16_384;
const SAFE_INTEGER = 9_007_199_254_740_991;
const UUID = /^(?!00000000-0000-0000-0000-000000000000$)[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/u;
const TOKEN = /^[A-Za-z0-9][A-Za-z0-9._:-]{7,127}$/u;
const CODE = /^[A-Z][A-Z0-9_]{2,63}$/u;
const MIME = /^[a-z0-9][a-z0-9!#$&^_.+-]{0,63}\/[a-z0-9][a-z0-9!#$&^_.+-]{0,127}$/u;
const VERSION = /^(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})$/u;
const EXPECTED_DIRECTIONS = ["renderer_to_main", "main_to_renderer", "app_to_host", "host_to_app", "adapter_to_host"];
const EXPECTED_TYPES = ["workspace.tab.snapshot", "workspace.command", "workspace.intent", "workspace.intent.result", "workspace.task.event", "workspace.error", "tool.adapter.manifest"];
const EXPECTED_FORBIDDEN = ["app_id", "source_app_id", "turn_id", "source_turn_id", "conversation_id", "workspace_id", "membership_id", "grant_id", "actor", "actor_id", "owner_id", "provenance", "browser_target_id", "target_id", "cdp_endpoint", "session_id", "credential", "cookie", "filesystem_path", "path"];

const fail = (message: string): never => { throw new Error(message); };
const exact = (value: unknown, fields: readonly string[]): value is Obj =>
  value !== null && typeof value === "object" && !Array.isArray(value)
  && Object.keys(value as Obj).length === fields.length
  && fields.every((field) => Object.hasOwn(value as Obj, field));
const oneOf = (value: unknown, values: readonly unknown[]): boolean => values.includes(value);
const uuid = (value: unknown): value is string => typeof value === "string" && UUID.test(value);
const token = (value: unknown): value is string => typeof value === "string" && TOKEN.test(value);
const scalarLength = (value: string): number => [...value].length;
const cleanText = (value: unknown, maximum = 256): value is string =>
  typeof value === "string" && scalarLength(value) > 0 && scalarLength(value) <= maximum
  && value === value.normalize("NFC") && !/[\p{Cc}\p{Cf}]/u.test(value) && value.trim().length > 0;

function normalize(value: unknown): unknown {
  if (typeof value === "string") {
    const result = value.normalize("NFC");
    if (/\p{Cs}/u.test(result)) fail("surrogate code point");
    return result;
  }
  if (value === null || typeof value === "boolean") return value;
  if (typeof value === "number") {
    if (!Number.isSafeInteger(value) || Math.abs(value) > SAFE_INTEGER) fail("noncanonical number");
    return value;
  }
  if (Array.isArray(value)) return value.map(normalize);
  if (typeof value === "object") {
    const output: Obj = {};
    for (const [rawKey, child] of Object.entries(value as Obj)) {
      const key = rawKey.normalize("NFC");
      if (Object.hasOwn(output, key)) fail("NFC key collision");
      output[key] = normalize(child);
    }
    return output;
  }
  fail("unsupported JSON value");
}

function canonicalJson(value: unknown): Buffer {
  const normalized = normalize(value);
  const sort = (child: any): any => Array.isArray(child)
    ? child.map(sort)
    : child !== null && typeof child === "object"
      ? Object.fromEntries(Object.keys(child).sort().map((key) => [key, sort(child[key])]))
      : child;
  return Buffer.from(JSON.stringify(sort(normalized)), "utf8");
}

function strictLoads(raw: Buffer): unknown {
  if (raw.length > MAX_FRAME) fail("frame bound");
  if (raw.subarray(0, 3).equals(Buffer.from([0xef, 0xbb, 0xbf]))) fail("BOM");
  let text: string;
  try { text = new TextDecoder("utf-8", { fatal: true }).decode(raw); }
  catch { fail("UTF-8"); }
  let value: unknown;
  try { value = JSON.parse(text!); }
  catch { fail("JSON"); }
  if (!canonicalJson(value).equals(raw)) fail("canonical JSON");
  return value;
}

function containsForbiddenAuthority(value: unknown): boolean {
  if (Array.isArray(value)) return value.some(containsForbiddenAuthority);
  if (value === null || typeof value !== "object") return false;
  const forbidden = contract.wire.forbidden_authority_fields as string[];
  return Object.entries(value as Obj).some(([key, child]) => forbidden.includes(key) || containsForbiddenAuthority(child));
}

function ordinaryUrl(value: unknown): boolean {
  if (typeof value !== "string" || scalarLength(value) > 2048 || value !== value.normalize("NFC")) return false;
  if (value === "about:blank") return true;
  if (!value.startsWith("http://") && !value.startsWith("https://")) return false;
  try {
    const parsed = new URL(value);
    const authority = value.split("://", 2)[1]?.split(/[/?#]/u, 1)[0] ?? "";
    return (parsed.protocol === "http:" || parsed.protocol === "https:")
      && !/[@%\\]/u.test(authority) && !parsed.username && !parsed.password;
  } catch { return false; }
}

function publicDnsHostname(hostname: string): boolean {
  const host = hostname.toLowerCase().replace(/^\[|\]$/gu, "").replace(/\.+$/gu, "");
  if (host === "localhost" || host.endsWith(".localhost") || host.endsWith(".local")) return false;
  // App-authored v1 URLs use public DNS names. Requiring the final label to
  // start with a letter rejects numeric, octal, and 0x-prefixed IPv4 parts.
  if (host.includes(":") || !host.includes(".") || host.length > 253) return false;
  const parts = host.split(".");
  const label = /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/u;
  return parts.every((part) => label.test(part)) && /^[a-z]/u.test(parts.at(-1)!);
}

function appHttpsUrl(value: unknown): boolean {
  if (typeof value !== "string" || scalarLength(value) > 2048 || value !== value.normalize("NFC")) return false;
  if (!value.startsWith("https://")) return false;
  try {
    const parsed = new URL(value);
    const authority = value.split("://", 2)[1]?.split(/[/?#]/u, 1)[0] ?? "";
    return parsed.protocol === "https:" && !/[^\x00-\x7f]|[@%\\]/u.test(authority)
      && !parsed.username && !parsed.password
      && Boolean(parsed.hostname) && publicDnsHostname(parsed.hostname);
  } catch { return false; }
}

function validError(value: unknown): boolean {
  return exact(value, ["correlation_id", "code", "stage", "retryable", "message_key"])
    && uuid(value.correlation_id) && typeof value.code === "string" && CODE.test(value.code)
    && oneOf(value.stage, contract.contracts.error_stages)
    && typeof value.retryable === "boolean" && cleanText(value.message_key, 128) && TOKEN.test(value.message_key);
}

function validResource(value: unknown): boolean {
  return exact(value, ["resource_ref_id", "kind", "title", "mime_type", "version", "origin_label"])
    && token(value.resource_ref_id) && oneOf(value.kind, contract.contracts.resource_kinds)
    && cleanText(value.title, 256)
    && (value.mime_type === null || (typeof value.mime_type === "string" && MIME.test(value.mime_type)))
    && (value.version === null || token(value.version))
    && (value.origin_label === null || cleanText(value.origin_label, 64));
}

function validTab(value: unknown): boolean {
  if (!exact(value, ["tab_id", "kind", "title", "position", "resource", "task_id", "browser_url", "dirty", "status", "control"])) return false;
  if (!token(value.tab_id) || !oneOf(value.kind, contract.contracts.tab_kinds) || !cleanText(value.title, 256)
      || !Number.isInteger(value.position) || value.position < 0 || value.position > 9_999
      || !(value.resource === null || validResource(value.resource))
      || !(value.task_id === null || token(value.task_id))
      || !(value.browser_url === null || ordinaryUrl(value.browser_url))
      || typeof value.dirty !== "boolean" || !oneOf(value.status, contract.contracts.tab_statuses)
      || !oneOf(value.control, contract.contracts.control_states)) return false;
  if (value.kind === "document") return value.resource !== null && value.browser_url === null && value.control === "none";
  if (value.kind === "browser") return value.resource === null && value.browser_url !== null && value.dirty === false && value.control !== "none";
  return value.resource === null && value.browser_url === null && value.dirty === false && value.control === "none";
}

function validCommand(value: unknown): boolean {
  if (!exact(value, ["command_id", "action", "arguments"]) || !uuid(value.command_id)
      || value.arguments === null || typeof value.arguments !== "object" || Array.isArray(value.arguments)) return false;
  const args = value.arguments as Obj;
  switch (value.action) {
    case "open_launcher": case "open_files": case "reopen_closed": return exact(args, []);
    case "open_browser": return exact(args, ["url"]) && (args.url === null || ordinaryUrl(args.url));
    case "activate_tab": case "close_tab": return exact(args, ["tab_id"]) && token(args.tab_id);
    case "reorder_tab": return exact(args, ["tab_id", "before_tab_id"]) && token(args.tab_id) && (args.before_tab_id === null || token(args.before_tab_id));
    case "open_resource": return exact(args, ["resource_ref_id"]) && token(args.resource_ref_id);
    default: return false;
  }
}

function validIntent(value: unknown): boolean {
  if (!exact(value, ["intent_id", "capability", "input_ref_id", "parameters"]) || !uuid(value.intent_id)
      || !oneOf(value.capability, contract.contracts.intent_capabilities)
      || !(value.input_ref_id === null || token(value.input_ref_id)) || value.parameters === null || typeof value.parameters !== "object" || Array.isArray(value.parameters)) return false;
  const parameters = value.parameters as Obj;
  if (value.capability === "presentation.open_resource") {
    return value.input_ref_id !== null && exact(parameters, ["focus"]) && typeof parameters.focus === "boolean";
  }
  if (value.capability === "browser.open") {
    return value.input_ref_id === null && exact(parameters, ["url", "focus"]) && appHttpsUrl(parameters.url) && typeof parameters.focus === "boolean";
  }
  return value.input_ref_id !== null && exact(parameters, ["adapter_id"])
    && (parameters.adapter_id === null || token(parameters.adapter_id));
}

function validIntentResult(value: unknown): boolean {
  if (!exact(value, ["intent_id", "disposition", "task_id", "error"]) || !uuid(value.intent_id)
      || !oneOf(value.disposition, contract.contracts.intent_dispositions)
      || !(value.task_id === null || token(value.task_id)) || !(value.error === null || validError(value.error))) return false;
  return value.disposition === "denied" ? value.task_id === null && value.error !== null : value.task_id !== null && value.error === null;
}

function validProgress(value: unknown): boolean {
  return exact(value, ["completed", "total"]) && Number.isInteger(value.completed) && Number.isInteger(value.total)
    && value.total >= 1 && value.total <= 1_000_000 && value.completed >= 0 && value.completed <= value.total;
}

function validTaskEvent(value: unknown): boolean {
  if (!exact(value, ["task_id", "intent_id", "state", "stage_code", "progress", "requires_attention", "error"])
      || !token(value.task_id) || !(value.intent_id === null || uuid(value.intent_id))
      || !oneOf(value.state, contract.contracts.task_states) || !cleanText(value.stage_code, 128) || !TOKEN.test(value.stage_code)
      || !(value.progress === null || validProgress(value.progress)) || typeof value.requires_attention !== "boolean"
      || !(value.error === null || validError(value.error))) return false;
  if (value.requires_attention !== (value.state === "WAITING_USER")) return false;
  if (value.state === "FAILED" || value.state === "POLICY_DENIED") return value.error !== null;
  return value.error === null;
}

function uniqueStrings(value: unknown, allowed: string[], validator: (item: unknown) => boolean, maximum: number): value is string[] {
  return Array.isArray(value) && value.length > 0 && value.length <= maximum && new Set(value).size === value.length
    && value.every((item) => typeof item === "string" && validator(item) && allowed.includes(item));
}

function validToolManifest(value: unknown): boolean {
  if (!exact(value, ["adapter_id", "api_version", "display_name", "resource_kinds", "mime_types", "operations", "supports_offline"])
      || !token(value.adapter_id) || typeof value.api_version !== "string" || !VERSION.test(value.api_version)
      || !cleanText(value.display_name, 64) || typeof value.supports_offline !== "boolean") return false;
  return uniqueStrings(value.resource_kinds, contract.contracts.tool_resource_kinds, (item) => cleanText(item, 32), 8)
    && Array.isArray(value.mime_types) && value.mime_types.length > 0 && value.mime_types.length <= 32
    && new Set(value.mime_types).size === value.mime_types.length && value.mime_types.every((item: unknown) => typeof item === "string" && MIME.test(item))
    && uniqueStrings(value.operations, contract.contracts.tool_operations, (item) => cleanText(item, 32), 3)
    && value.operations.includes("open");
}

function validFrame(value: unknown): boolean {
  if (!exact(value, ["profile", "message_id", "direction", "type", "payload"]) || value.profile !== "atum.workspace/1"
      || !uuid(value.message_id) || containsForbiddenAuthority(value)) return false;
  switch (value.type) {
    case "workspace.tab.snapshot": return value.direction === "main_to_renderer" && exact(value.payload, ["tab"]) && validTab(value.payload.tab);
    case "workspace.command": return value.direction === "renderer_to_main" && validCommand(value.payload);
    case "workspace.intent": return value.direction === "app_to_host" && validIntent(value.payload);
    case "workspace.intent.result": return value.direction === "host_to_app" && validIntentResult(value.payload);
    case "workspace.task.event": return value.direction === "main_to_renderer" && validTaskEvent(value.payload);
    case "workspace.error": return value.direction === "main_to_renderer" && validError(value.payload);
    case "tool.adapter.manifest": return value.direction === "adapter_to_host" && validToolManifest(value.payload);
    default: return false;
  }
}

function vector(name: string): Obj {
  const item = (contract.positive_vectors as Obj[]).find((candidate) => candidate.name === name);
  if (!item) fail(`unknown vector ${name}`);
  return item;
}

function mutated(item: Obj): unknown {
  const value = structuredClone(vector(item.source_vector).value) as Obj;
  let target: Obj;
  switch (item.mutation) {
    case "add_payload": case "set_payload": target = value.payload; break;
    case "add_parameters": case "set_parameter": target = value.payload.parameters; break;
    case "add_arguments": target = value.payload.arguments; break;
    case "add_tab": case "set_tab": target = value.payload.tab; break;
    case "add_resource": target = value.payload.tab.resource; break;
    case "set_envelope": target = value; break;
    case "set_progress": target = value.payload.progress; break;
    default: fail(`unknown mutation ${item.mutation}`);
  }
  if (target === null || typeof target !== "object" || Array.isArray(target)) fail(`invalid mutation target ${item.mutation}`);
  target[item.field] = item.value;
  return value;
}

function rawFixture(item: Obj): Buffer | null {
  if (typeof item.raw_utf8 === "string") return Buffer.from(item.raw_utf8, "utf8");
  if (typeof item.raw_base64 === "string") return Buffer.from(item.raw_base64, "base64");
  if (item.raw_repeat && typeof item.raw_repeat.ascii === "string" && Number.isInteger(item.raw_repeat.count)) {
    return Buffer.from(item.raw_repeat.ascii.repeat(item.raw_repeat.count), "ascii");
  }
  return null;
}

function parseFrame(raw: Buffer): unknown {
  const value = strictLoads(raw);
  if (!validFrame(value)) fail("workspace schema");
  return value;
}

function validate(): void {
  const actual = createHash("sha256").update(contractBytes).digest("hex");
  const pin = readFileSync(join(root, "PINNED-SHA256"), "utf8").trim();
  if (actual !== pin) fail("fixture hash");
  if (contract.profile !== "atum.workspace.contract/1" || contract.stage !== "L0") fail("metadata");
  if (contract.wire.profile !== "atum.workspace/1" || contract.wire.maximum_frame_bytes !== MAX_FRAME
      || contract.wire.canonical_json !== "utf8_nfc_sorted_keys_no_bom_no_duplicate_keys_safe_integers_only"
      || JSON.stringify(contract.wire.envelope_fields) !== JSON.stringify(["profile", "message_id", "direction", "type", "payload"])
      || JSON.stringify(contract.wire.directions) !== JSON.stringify(EXPECTED_DIRECTIONS)
      || JSON.stringify(contract.wire.message_types) !== JSON.stringify(EXPECTED_TYPES)
      || JSON.stringify(contract.wire.forbidden_authority_fields) !== JSON.stringify(EXPECTED_FORBIDDEN)) fail("wire metadata");
  if ((contract.positive_vectors as Obj[]).length !== 14 || (contract.negative_vectors as Obj[]).length !== 67) fail("vector count");
  for (const item of contract.positive_vectors as Obj[]) {
    if (!validFrame(item.value)) fail(`${item.name} invalid`);
    const frame = canonicalJson(item.value);
    parseFrame(frame);
    console.log(`PASS ${item.name}`);
  }
  for (const item of contract.negative_vectors as Obj[]) {
    const raw = rawFixture(item);
    let rejected = false;
    if (raw) {
      try { parseFrame(raw); } catch { rejected = true; }
    } else {
      const candidate = mutated(item);
      rejected = !validFrame(candidate);
    }
    if (!rejected) fail(`${item.name} accepted`);
    console.log(`PASS rejects ${item.name}`);
  }
  console.log(`WORKSPACE_V1_TS_OK positive=${contract.positive_vectors.length} negative=${contract.negative_vectors.length} sha256=${actual}`);
}

if (process.argv.includes("--message-stdin")) {
  const incoming = readFileSync(0);
  parseFrame(incoming);
  console.log(`PASS message ${createHash("sha256").update(incoming).digest("hex")}`);
} else if (process.argv.includes("--emit-vector")) {
  const index = process.argv.indexOf("--emit-vector");
  process.stdout.write(canonicalJson(vector(process.argv[index + 1]!).value));
} else validate();
