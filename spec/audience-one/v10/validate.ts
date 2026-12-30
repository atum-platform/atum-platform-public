import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

import {
  AppIframeBridgeMessageSchema,
  HOST_STATUS_MAXIMUM_FRAME_BYTES,
  HostStatusMessageSchema,
  canonicalJson,
  parseAppIframeBridgeMessage,
  parseHostStatusMessage,
  serializeHostStatusMessage,
} from "@atum/protocol";

type Obj = Record<string, any>;
const root = dirname(fileURLToPath(import.meta.url));
const bytes = readFileSync(join(root, "host-status-contract.json"));
const contract = JSON.parse(bytes.toString("utf8")) as Obj;
const sha = (value: Uint8Array | string): string => createHash("sha256").update(value).digest("hex");
const fail = (message: string): never => { throw new Error(message); };
const vector = (name: string): Obj => contract.positive_vectors.find((item: Obj) => item.name === name)
  ?? fail(`missing vector ${name}`);
const releaseAtLeast = (current: string, frozen: string): boolean => {
  const left = current.split(".").map(Number), right = frozen.split(".").map(Number);
  return left.length === 3 && right.length === 3
    && [...left, ...right].every((value) => Number.isInteger(value) && value >= 0)
    && (left[0]! > right[0]! || (left[0] === right[0]
      && (left[1]! > right[1]! || (left[1] === right[1] && left[2]! >= right[2]!))));
};

function mutate(fixture: Obj): unknown {
  const prefix = String(fixture.mutation).split("_")[0];
  const sourceName = prefix === "query" ? "status_query_web_to_native"
    : prefix === "changed" ? "revoked_status_changed_native_to_web"
      : "paired_offline_status_native_to_web";
  const value = structuredClone(vector(sourceName).value) as Obj;
  switch (fixture.mutation) {
    case "query_add_payload": case "status_add_payload": case "changed_add_payload":
      value.payload[fixture.field] = fixture.value; break;
    case "query_set_envelope": case "status_set_envelope": case "changed_set_envelope":
      value[fixture.field] = fixture.value; break;
    case "status_set_payload": value.payload[fixture.field] = fixture.value; break;
    case "revision_length": value.payload.status_revision = "r".repeat(fixture.count); break;
    case "status_pairing_availability": case "changed_pairing_availability":
      value.payload.pairing = fixture.pairing; value.payload.availability = fixture.availability; break;
    default: fail(`unknown mutation ${String(fixture.mutation)}`);
  }
  return value;
}

function rawFixture(fixture: Obj): Buffer | null {
  if (typeof fixture.raw_utf8 === "string") return Buffer.from(fixture.raw_utf8, "utf8");
  if (typeof fixture.raw_base64 === "string") return Buffer.from(fixture.raw_base64, "base64");
  return null;
}

function validate(): void {
  const actual = sha(bytes);
  const pin = readFileSync(join(root, "PINNED-SHA256"), "utf8").trim();
  const predecessor = readFileSync(join(root, "../v9/PINNED-SHA256"), "utf8").trim();
  const hostFs = readFileSync(join(root, "../v3/PINNED-SHA256"), "utf8").trim();
  const packageVersion = JSON.parse(readFileSync(join(root, "../../../packages/protocol/package.json"), "utf8")).version;
  if (actual !== pin) fail("hash mismatch");
  if (contract.predecessor.version !== "v9" || contract.predecessor.sha256 !== predecessor
    || contract.reuses.host_fs_vocabulary.version !== "v3"
    || contract.reuses.host_fs_vocabulary.profile !== "atum.audience-one.host-fs/1"
    || contract.reuses.host_fs_vocabulary.sha256 !== hostFs
    || JSON.stringify(contract.reuses.host_fs_vocabulary.rules) !== JSON.stringify([
      "canonical_json", "uuid", "opaque_token", "app_iframe_boundary",
    ])) fail("cross-pin drift");
  if (contract.profile !== "atum.audience-one.host-status/1" || contract.stage !== "S1g"
    || contract.protocol_release !== "0.7.10" || !releaseAtLeast(packageVersion, contract.protocol_release)) fail("metadata drift");
  if (contract.wire.profile !== "atum.host-status/1"
    || contract.wire.maximum_frame_bytes !== HOST_STATUS_MAXIMUM_FRAME_BYTES
    || JSON.stringify(contract.wire.transport) !== JSON.stringify({
      request_prefix: "atum.host-status.request:",
      response_prefix: "atum.host-status.response:",
      fences: ["trusted_main_frame", "same_origin", "dedicated_content_world", "per_launch_nonce"],
    })
    || JSON.stringify(contract.wire.envelope_fields) !== JSON.stringify(["profile", "message_id", "direction", "type", "payload"])
    || JSON.stringify(contract.wire.forbidden_authority_fields) !== JSON.stringify(["path", "handle", "display_name", "installation_id", "timestamp", "free_text"])
    || contract.wire.app_iframe_host_status_types_allowed.length !== 0) fail("wire metadata drift");
  const expectedTypes = ["host.status.query", "host.status", "host.status.changed"];
  if (contract.wire.message_types.map((item: Obj) => item.type).join(",") !== expectedTypes.join(",")) fail("message types drift");
  if (contract.positive_vectors.length !== 4 || contract.negative_vectors.length !== 32) fail("vector count drift");

  for (const item of contract.positive_vectors) {
    const parsed = HostStatusMessageSchema.safeParse(item.value);
    if (!parsed.success) fail(`${item.name}: ${parsed.error.message}`);
    const frame = serializeHostStatusMessage(item.value);
    if (Buffer.byteLength(frame) > HOST_STATUS_MAXIMUM_FRAME_BYTES
      || JSON.stringify(parseHostStatusMessage(frame)) !== JSON.stringify(parsed.data)) fail(`${item.name}: canonical round trip`);
    console.log(`PASS ${item.name}`);
  }

  for (const item of contract.negative_vectors) {
    let rejected: boolean;
    if (item.channel === "app_iframe") {
      const value = vector(item.source_vector).value;
      rejected = !AppIframeBridgeMessageSchema.safeParse(value).success;
      try { parseAppIframeBridgeMessage(canonicalJson(value)); rejected = false; } catch { /* expected */ }
    } else {
      const raw = rawFixture(item);
      if (raw) {
        try { parseHostStatusMessage(raw); rejected = false; } catch { rejected = true; }
      } else rejected = !HostStatusMessageSchema.safeParse(mutate(item)).success;
    }
    if (!rejected) fail(`${item.name} accepted`);
    console.log(`PASS rejects ${item.name}`);
  }
  console.log(`HOST_STATUS_CONTRACT_TS_OK positive=4 negative=32 sha256=${actual}`);
}

if (process.argv.includes("--app-iframe-stdin")) {
  const input = readFileSync(0);
  parseAppIframeBridgeMessage(input);
  console.log(`PASS app message ${sha(input)}`);
} else if (process.argv.includes("--message-stdin")) {
  const input = readFileSync(0);
  parseHostStatusMessage(input);
  console.log(`PASS message ${sha(input)}`);
} else if (process.argv.includes("--emit-vector")) {
  const index = process.argv.indexOf("--emit-vector");
  process.stdout.write(serializeHostStatusMessage(vector(process.argv[index + 1]!).value));
} else validate();
