import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

type Obj = Record<string, any>;
const root = dirname(fileURLToPath(import.meta.url));
const bytes = readFileSync(join(root, "tool-adapter-contract.json"));
const contract = JSON.parse(bytes.toString("utf8")) as Obj;
const MAX = 16_384;
const UUID = /^(?!00000000-0000-0000-0000-000000000000$)[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/u;
const TOKEN = /^[A-Za-z0-9][A-Za-z0-9._:-]{7,127}$/u;
const MIME = "application/vnd.openxmlformats-officedocument.wordprocessingml.document";
const DIGEST = /^[0-9a-f]{64}$/u;
const fail = (message: string): never => { throw new Error(message); };
const exact = (value: unknown, fields: readonly string[]): value is Obj => value !== null && typeof value === "object" && !Array.isArray(value)
  && Object.keys(value as Obj).length === fields.length && fields.every((field) => Object.hasOwn(value as Obj, field));
const token = (value: unknown): value is string => typeof value === "string" && TOKEN.test(value);
const generation = (value: unknown): value is number => Number.isSafeInteger(value) && (value as number) >= 1 && (value as number) <= 1_000_000;

function canonical(value: unknown): Buffer {
  const visit = (child: any): any => {
    if (typeof child === "string") {
      const normalized = child.normalize("NFC");
      if (/\p{Cs}/u.test(normalized)) fail("surrogate");
      return normalized;
    }
    if (child === null || typeof child === "boolean") return child;
    if (typeof child === "number") {
      if (!Number.isSafeInteger(child)) fail("number");
      return child;
    }
    if (Array.isArray(child)) return child.map(visit);
    if (typeof child === "object") {
      const output: Obj = {};
      for (const rawKey of Object.keys(child).sort()) {
        const key = rawKey.normalize("NFC");
        if (Object.hasOwn(output, key)) fail("key collision");
        output[key] = visit(child[rawKey]);
      }
      return output;
    }
    fail("JSON value");
  };
  return Buffer.from(JSON.stringify(visit(value)), "utf8");
}

function strictLoads(raw: Buffer): unknown {
  if (raw.length > MAX) fail("frame bound");
  if (raw.subarray(0, 3).equals(Buffer.from([0xef, 0xbb, 0xbf]))) fail("BOM");
  let text: string;
  try { text = new TextDecoder("utf-8", { fatal: true }).decode(raw); } catch { fail("UTF-8"); }
  let value: unknown;
  try { value = JSON.parse(text!); } catch { fail("JSON"); }
  if (!canonical(value).equals(raw)) fail("canonical JSON");
  return value;
}

function containsForbidden(value: unknown): boolean {
  if (Array.isArray(value)) return value.some(containsForbidden);
  if (value === null || typeof value !== "object") return false;
  return Object.entries(value as Obj).some(([key, child]) => contract.wire.forbidden_authority_fields.includes(key) || containsForbidden(child));
}

function validError(value: unknown): boolean {
  return exact(value, ["correlation_id", "code", "retryable", "stage", "message_key", "next_command"])
    && UUID.test(value.correlation_id) && contract.contracts.error_codes.includes(value.code)
    && typeof value.retryable === "boolean" && contract.contracts.error_stages.includes(value.stage)
    && token(value.message_key) && contract.contracts.next_commands.includes(value.next_command);
}

function sessionGeneration(value: Obj, fields: readonly string[]): boolean {
  return exact(value, fields) && token(value.session_id) && generation(value.generation);
}

function validPayload(type: string, direction: string, value: unknown): boolean {
  if (value === null || typeof value !== "object" || Array.isArray(value)) return false;
  const item = value as Obj;
  switch (type) {
    case "tool.adapter.manifest":
      return direction === "adapter_to_host"
        && exact(item, ["adapter_id", "adapter_version", "formats", "commands", "supports_recovery"])
        && token(item.adapter_id) && item.adapter_version === "1.0.0"
        && JSON.stringify(item.formats) === JSON.stringify([MIME])
        && JSON.stringify(item.commands) === JSON.stringify(contract.contracts.commands)
        && item.supports_recovery === true;
    case "tool.adapter.probe.request":
      return direction === "host_to_adapter" && exact(item, ["request_id", "adapter_id"])
        && token(item.request_id) && token(item.adapter_id);
    case "tool.adapter.probe.result":
      if (direction !== "adapter_to_host" || !exact(item, ["request_id", "adapter_id", "adapter_version", "availability", "error"])
        || !token(item.request_id) || !token(item.adapter_id)) return false;
      return item.availability === "available"
        ? item.adapter_version === "1.0.0" && item.error === null
        : item.availability === "unavailable" && item.adapter_version === null && validError(item.error);
    case "tool.adapter.open.request":
      return direction === "host_to_adapter"
        && sessionGeneration(item, ["request_id", "session_id", "generation", "resource_capability", "source_version", "mime_type", "mode"])
        && token(item.request_id) && token(item.resource_capability) && token(item.source_version)
        && item.mime_type === MIME && ["edit", "read_only"].includes(item.mode);
    case "tool.adapter.open.result":
      if (direction !== "adapter_to_host"
        || !sessionGeneration(item, ["request_id", "session_id", "generation", "state", "revision", "error"])
        || !token(item.request_id)) return false;
      return ["ready_clean", "read_only"].includes(item.state)
        ? token(item.revision) && item.error === null
        : item.state === "failed" && item.revision === null && validError(item.error);
    case "tool.adapter.command.request":
      return direction === "host_to_adapter"
        && sessionGeneration(item, ["operation_id", "session_id", "generation", "expected_revision", "command", "arguments"])
        && token(item.operation_id) && token(item.expected_revision) && contract.contracts.commands.includes(item.command)
        && exact(item.arguments, ["replacement_text"]) && typeof item.arguments.replacement_text === "string"
        && [...item.arguments.replacement_text].length >= 1 && [...item.arguments.replacement_text].length <= 4096
        && item.arguments.replacement_text === item.arguments.replacement_text.normalize("NFC");
    case "tool.adapter.command.result": {
      const shape = direction === "adapter_to_host"
        && sessionGeneration(item, ["operation_id", "session_id", "generation", "disposition", "base_revision", "result_revision", "error"])
        && token(item.operation_id) && token(item.base_revision) && ["applied", "rejected"].includes(item.disposition);
      return Boolean(shape) && (item.disposition === "applied"
        ? token(item.result_revision) && item.error === null && item.result_revision !== item.base_revision
        : item.result_revision === null && validError(item.error));
    }
    case "tool.adapter.save.request":
      return direction === "host_to_adapter"
        && sessionGeneration(item, ["operation_id", "session_id", "generation", "expected_revision", "destination_capability"])
        && token(item.operation_id) && token(item.expected_revision) && token(item.destination_capability);
    case "tool.adapter.save.result": {
      const shape = direction === "adapter_to_host"
        && sessionGeneration(item, ["operation_id", "session_id", "generation", "phase", "state", "committed_revision", "error"])
        && token(item.operation_id);
      return Boolean(shape) && ((item.phase === "working_committed" && item.state === "ready_dirty")
        && token(item.committed_revision) && item.error === null
        || (item.phase === "working_commit_failed" && item.state === "ready_dirty" && item.committed_revision === null
          && validError(item.error) && ["adapter_save_failed", "adapter_rollback_failed"].includes(item.error.code))
        || (item.phase === "destination_synced" && item.state === "ready_clean" && token(item.committed_revision) && item.error === null)
        || (item.phase === "destination_synced" && item.state === "ready_dirty"
          && token(item.committed_revision) && validError(item.error) && item.error.code === "adapter_external_sync_conflict"));
    }
    case "tool.adapter.save.callback":
      return direction === "adapter_to_host"
        && sessionGeneration(item, ["operation_id", "session_id", "generation", "document_key", "lastsave", "forcesave_type", "result_digest"])
        && token(item.operation_id) && token(item.document_key) && token(item.lastsave)
        && item.forcesave_type === 1 && typeof item.result_digest === "string" && DIGEST.test(item.result_digest);
    case "tool.adapter.export.request":
      return direction === "host_to_adapter"
        && sessionGeneration(item, ["operation_id", "session_id", "generation", "expected_revision", "format", "destination_capability"])
        && token(item.operation_id) && token(item.expected_revision) && item.format === "application/pdf"
        && token(item.destination_capability);
    case "tool.adapter.export.result":
      if (direction !== "adapter_to_host"
        || !sessionGeneration(item, ["operation_id", "session_id", "generation", "disposition", "revision", "error"])
        || !token(item.operation_id) || !token(item.revision)) return false;
      return item.disposition === "exported" ? item.error === null
        : item.disposition === "rejected" && validError(item.error);
    case "tool.adapter.event":
      return direction === "adapter_to_host"
        && sessionGeneration(item, ["event_id", "session_id", "generation", "sequence", "code"])
        && token(item.event_id) && Number.isSafeInteger(item.sequence) && item.sequence >= 1
        && contract.contracts.event_codes.includes(item.code);
    case "tool.adapter.recover.request":
      return direction === "host_to_adapter"
        && sessionGeneration(item, ["request_id", "session_id", "generation"]) && token(item.request_id);
    case "tool.adapter.recover.result":
      if (direction !== "adapter_to_host"
        || !sessionGeneration(item, ["request_id", "session_id", "generation", "state", "revision", "error"])
        || !token(item.request_id)) return false;
      return ["ready_clean", "ready_dirty"].includes(item.state) ? token(item.revision) && item.error === null
        : item.state === "failed" && item.revision === null && validError(item.error);
    case "tool.adapter.close.request":
      return direction === "host_to_adapter"
        && sessionGeneration(item, ["request_id", "session_id", "generation"]) && token(item.request_id);
    case "tool.adapter.close.result":
      if (direction !== "adapter_to_host"
        || !sessionGeneration(item, ["request_id", "session_id", "generation", "state", "error"])
        || !token(item.request_id)) return false;
      return item.state === "closed" ? item.error === null : item.state === "failed" && validError(item.error);
    default: return false;
  }
}

function validFrame(value: unknown): boolean {
  if (!exact(value, contract.wire.envelope_fields) || containsForbidden(value)) return false;
  return value.profile === contract.wire.profile && UUID.test(value.message_id)
    && contract.wire.directions.includes(value.direction) && contract.wire.message_types.includes(value.type)
    && validPayload(value.type, value.direction, value.payload);
}

function parseFrame(raw: Buffer): void {
  if (!validFrame(strictLoads(raw))) fail("invalid frame");
}

function vector(name: string): Obj {
  const found = contract.positive_vectors.find((item: Obj) => item.name === name);
  if (!found) fail(`vector ${name}`);
  return found;
}

function negativeBytes(item: Obj): Buffer {
  if (item.raw_utf8) return Buffer.from(item.raw_utf8, "utf8");
  if (item.raw_base64) return Buffer.from(item.raw_base64, "base64");
  const value = structuredClone(vector(item.base).value);
  if (item.set) {
    if (item.set.length === 2) value[item.set[0]] = item.set[1];
    else value[item.set[0]][item.set[1]] = item.set[2];
  } else if (item.delete) delete value[item.delete[0]][item.delete[1]];
  return canonical(value);
}

function validate(): void {
  const expected = readFileSync(join(root, "PINNED-SHA256"), "utf8").trim();
  const actual = createHash("sha256").update(bytes).digest("hex");
  if (actual !== expected) fail("contract digest");
  for (const item of contract.positive_vectors as Obj[]) {
    const raw = canonical(item.value);
    parseFrame(raw);
    console.log(`PASS ${item.name}`);
  }
  for (const item of contract.negative_vectors as Obj[]) {
    const raw = negativeBytes(item);
    let rejected = false;
    try { parseFrame(raw); } catch { rejected = true; }
    if (!rejected) fail(`${item.name} accepted`);
    console.log(`PASS rejects ${item.name}`);
  }
  console.log(`TOOL_ADAPTER_V1_TS_OK positive=${contract.positive_vectors.length} negative=${contract.negative_vectors.length} sha256=${actual}`);
}

if (process.argv.includes("--message-stdin")) parseFrame(readFileSync(0));
else if (process.argv.includes("--emit-vector")) process.stdout.write(canonical(vector(process.argv[process.argv.indexOf("--emit-vector") + 1]!).value));
else if (process.argv.includes("--emit-negative")) {
  const name = process.argv[process.argv.indexOf("--emit-negative") + 1];
  const item = contract.negative_vectors.find((candidate: Obj) => candidate.name === name);
  if (!item) fail(`negative ${name}`);
  process.stdout.write(negativeBytes(item));
}
else validate();
