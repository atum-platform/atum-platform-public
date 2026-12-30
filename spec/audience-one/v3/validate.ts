import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

import {
  AppIframeBridgeMessageSchema,
  HostFsEntrySchema,
  HostFsMessageSchema,
  parseAppIframeBridgeMessage,
  parseHostFsMessage,
  serializeAppIframeBridgeMessage,
  serializeHostFsMessage,
  workspaceToolsForContext,
} from "../../../packages/protocol/src/host-fs.ts";
import type { HostPairingSnapshot } from "../../../packages/protocol/src/host-fs.ts";

type JsonObject = Record<string, unknown>;

const root = dirname(fileURLToPath(import.meta.url));
const contractPath = join(root, "host-fs-contract.json");
const bytes = readFileSync(contractPath);
const contract = JSON.parse(bytes.toString("utf8")) as JsonObject;

function fail(message: string): never { throw new Error(message); }
function object(value: unknown, label: string): JsonObject {
  if (value === null || typeof value !== "object" || Array.isArray(value)) fail(`${label} must be an object`);
  return value as JsonObject;
}
function array(value: unknown, label: string): unknown[] {
  if (!Array.isArray(value)) fail(`${label} must be an array`);
  return value;
}
function strings(value: unknown, label: string): string[] {
  const result = array(value, label);
  if (!result.every((entry) => typeof entry === "string")) fail(`${label} must contain strings`);
  return result as string[];
}

function pairingSnapshot(state: unknown): HostPairingSnapshot {
  switch (state) {
    case "paired_online": return { pairing: "paired", availability: "online" };
    case "paired_offline": return { pairing: "paired", availability: "offline" };
    case "unpaired": return { pairing: "unpaired", availability: "offline" };
    case "revoked": return { pairing: "revoked", availability: "offline" };
    default: fail(`unknown HT-1 pairing state: ${String(state)}`);
  }
}

function validateContract(): void {
  const actualHash = createHash("sha256").update(bytes).digest("hex");
  const expectedHash = readFileSync(join(root, "PINNED-SHA256"), "utf8").trim();
  if (actualHash !== expectedHash) fail(`contract hash mismatch: ${actualHash}`);
  if (contract.profile !== "atum.audience-one.host-fs/1" || contract.stage !== "S1a"
    || contract.protocol_release !== "0.7.4") fail("unexpected S1a profile or release");
  const canonical = object(contract.canonical_json, "canonical_json");
  if (canonical.bom_allowed !== false || canonical.duplicate_keys_allowed !== false
    || canonical.strings !== "NFC"
    || canonical.unicode_strings !== "valid Unicode scalar sequences only; unpaired UTF-16 surrogates are forbidden"
    || canonical.insignificant_whitespace_allowed !== false) fail("canonical JSON rules changed");

  const tools = object(contract.workspace_tools, "workspace_tools");
  if (strings(tools.app, "workspace_tools.app").join(",") !== "viewer,files") fail("app tool set changed");
  if (strings(tools.host, "workspace_tools.host").join(",") !== "local_files") fail("host tool set changed");
  if (tools.host_presence_source !== "device_pairing_state_only"
    || tools.app_capability_input_can_change_host_tools !== false) fail("HT-1 authority changed");
  const wire = object(contract.wire, "wire");
  if (wire.profile !== "atum.host-fs/1" || wire.handle_pattern !== "^h_[A-Za-z0-9_-]{8,254}$") {
    fail("wire profile or opaque-handle rule changed");
  }
  const payloadSchemas = object(wire.payload_schemas, "wire.payload_schemas");
  const types = array(wire.message_types, "wire.message_types").map((value) => object(value, "message type"));
  const expectedTypes = [
    "host.fs.enumerate", "host.fs.enumerated", "host.fs.read", "host.fs.content", "host.fs.watch",
    "host.fs.watching", "host.fs.changed", "host.fs.unwatch", "host.fs.unwatched", "host.fs.select",
    "host.fs.selected", "host.fs.error",
  ];
  if (types.map((value) => value.type).join(",") !== expectedTypes.join(",")) fail("message type set changed");
  if (new Set(types.map((value) => String(value.type))).size !== types.length) fail("message types must be unique");
  if (Object.keys(payloadSchemas).join(",") !== expectedTypes.join(",")) fail("payload schema set changed");

  const iframe = object(contract.app_iframe_boundary, "app_iframe_boundary");
  if (array(iframe.host_fs_message_types_allowed, "host_fs_message_types_allowed").length !== 0
    || array(iframe.local_path_fields_allowed, "local_path_fields_allowed").length !== 0
    || iframe.host_handles_allowed !== false || iframe.drag_transfer_allowed !== false
    || iframe.enforcement !== "reject_entire_message") fail("HT-2 bridge fence changed");

  const positives = array(contract.positive_vectors, "positive_vectors").map((value) => object(value, "positive vector"));
  if (positives.length !== 12) fail("positive fixture count must remain 12");
  for (const vector of positives) {
    const schema = vector.channel === "host_fs" ? HostFsMessageSchema : AppIframeBridgeMessageSchema;
    const result = schema.safeParse(vector.value);
    if (!result.success) fail(`${String(vector.name)} failed: ${result.error.message}`);
    console.log(`PASS ${String(vector.name)}`);
  }

  const ht1Vectors = array(contract.ht1_vectors, "ht1_vectors").map((value) => object(value, "HT-1 vector"));
  if (ht1Vectors.length !== 4) fail("HT-1 fixture count must remain 4");
  for (const vector of ht1Vectors) {
    if (Object.keys(vector).sort().join(",") !== "app_tools,expected_tools,name,pairing_state") {
      fail("invalid HT-1 vector fields");
    }
    const expected = strings(vector.expected_tools, "expected_tools");
    const actual = workspaceToolsForContext(
      strings(vector.app_tools, "app_tools"),
      pairingSnapshot(vector.pairing_state),
    );
    if (actual.join(",") !== expected.join(",")) {
      fail(`${String(vector.name)} derived [${actual.join(",")}] instead of [${expected.join(",")}]`);
    }
    console.log(`PASS HT-1 ${String(vector.name)}`);
  }

  const negatives = array(contract.negative_vectors, "negative_vectors").map((value) => object(value, "negative vector"));
  if (negatives.length !== 39) fail("adversarial fixture count must be 39");
  for (const vector of negatives) {
    let rejected: boolean;
    if (typeof vector.raw_utf8 === "string" || typeof vector.raw_base64 === "string") {
      try {
        const raw = typeof vector.raw_base64 === "string"
          ? Buffer.from(vector.raw_base64, "base64") : Buffer.from(String(vector.raw_utf8), "utf8");
        const profile = raw.toString("utf8").replace(/^\uFEFF/u, "").includes('"profile":"atum.app-iframe/1"')
          ? "app_iframe" : "host_fs";
        if (profile === "app_iframe") parseAppIframeBridgeMessage(raw);
        else parseHostFsMessage(raw);
        rejected = false;
      } catch {
        rejected = true;
      }
    } else {
      const value = object(vector.value, "negative value");
      rejected = String(value.profile) === "atum.app-iframe/1"
        ? !AppIframeBridgeMessageSchema.safeParse(value).success
        : !HostFsMessageSchema.safeParse(value).success;
    }
    if (!rejected) fail(`${String(vector.name)} was accepted`);
    console.log(`PASS rejects ${String(vector.name)}`);
  }

  const scalarFixtures = array(contract.unicode_scalar_fixtures, "unicode_scalar_fixtures")
    .map((value) => object(value, "unicode scalar fixture"));
  if (scalarFixtures.length !== 3) fail("NFC, NFD, and astral scalar fixtures are required");
  for (const fixture of scalarFixtures) {
    const unit = String(fixture.unit);
    const scalars = [...unit];
    if (scalars.length !== Number(fixture.unit_scalars)) fail(`${String(fixture.form)} unit scalar count drifted`);
    const makeName = (length: number): string => Array.from({ length }, (_, index) => scalars[index % scalars.length]!).join("");
    const entry = { handle: "h_RmlsZUhhbmRsZTAx", parent_handle: null, kind: "file", size_bytes: 0,
      modified_at: "2026-08-08T12:01:00Z", readable: true };
    if (!HostFsEntrySchema.safeParse({ ...entry, name: makeName(255) }).success
      || HostFsEntrySchema.safeParse({ ...entry, name: makeName(256) }).success) {
      fail(`${String(fixture.form)} Unicode scalar boundary disagreed`);
    }
    console.log(`PASS Unicode scalars ${String(fixture.form)} 255/256`);
  }
  console.log(`HOST_FS_CONTRACT_TS_OK positive=${positives.length} ht1=${ht1Vectors.length} negative=${negatives.length} sha256=${actualHash}`);
}

if (process.argv.includes("--message-stdin")) {
  const input = readFileSync(0);
  const raw = input.toString("utf8");
  if (raw.replace(/^\uFEFF/u, "").includes('"profile":"atum.app-iframe/1"')) parseAppIframeBridgeMessage(input);
  else parseHostFsMessage(input);
  console.log(`PASS message ${createHash("sha256").update(input).digest("hex")}`);
} else if (process.argv.includes("--emit-vector")) {
  const name = process.argv[process.argv.indexOf("--emit-vector") + 1];
  const vector = array(contract.positive_vectors, "positive_vectors")
    .map((value) => object(value, "positive vector"))
    .find((value) => value.name === name);
  if (!vector) fail(`seam vector missing: ${String(name)}`);
  process.stdout.write(vector.channel === "host_fs"
    ? serializeHostFsMessage(vector.value as never)
    : serializeAppIframeBridgeMessage(vector.value as never));
} else {
  validateContract();
}
