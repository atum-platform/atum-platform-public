import { createHash, createPublicKey, verify } from "node:crypto";
import { readFileSync } from "node:fs";

type JsonRecord = Record<string, any>;

const here = import.meta.url;
const contractBytes = readFileSync(new URL("./app-launch-contract.json", here));
const expectedDigest = readFileSync(new URL("./PINNED-SHA256", here), "utf8").trim();
const actualDigest = createHash("sha256").update(contractBytes).digest("hex");
if (actualDigest !== expectedDigest) throw new Error("app launch contract pin mismatch");

const contract = JSON.parse(contractBytes.toString("utf8")) as JsonRecord;
if (contract.profile !== "atum.app-launch/1" || contract.protocol_release !== "0.7.13") {
  throw new Error("app launch identity drift");
}
if (contract.signing.domain !== "atum.app-launch.v1\0") throw new Error("app launch domain drift");
const lifecyclePin = readFileSync(new URL("../../lifecycle/v2/PINNED-SHA256", here), "utf8").trim();
if (contract.related_contracts["atum.app-lifecycle/2"] !== lifecyclePin) throw new Error("lifecycle v2 cross-pin drift");

const pairwisePattern = /^ps_[A-Za-z0-9_-]{43}$/u;
const routePattern = /^[a-z][a-z0-9_-]{0,63}$/u;
const keyIdPattern = /^[!-~]{1,128}$/u;
const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/u;
const utcMillisPattern = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/u;
const exactKeys = (value: JsonRecord, expected: string[]) => {
  const actual = Object.keys(value).sort();
  if (JSON.stringify(actual) !== JSON.stringify([...expected].sort())) throw new Error(`unexpected keys: ${actual.join(",")}`);
};
const assertUuid = (value: unknown) => {
  if (typeof value !== "string" || !uuidPattern.test(value)) throw new Error("invalid uuid");
};
const assertTimestamp = (value: unknown) => {
  if (typeof value !== "string" || !utcMillisPattern.test(value)) throw new Error("invalid timestamp");
  const parsed = new Date(value);
  if (!Number.isFinite(parsed.getTime()) || parsed.toISOString() !== value) throw new Error("invalid timestamp");
};
const originPattern = /^https:\/\/(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)*[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?(?::([1-9][0-9]{0,4}))?\/?$/u;
const assertOrigin = (value: unknown) => {
  if (typeof value !== "string" || value.length > 2048) throw new Error("invalid origin");
  const match = originPattern.exec(value);
  if (!match) throw new Error("invalid origin");
  if (match[1] !== undefined) {
    const port = Number(match[1]);
    if (port < 1 || port > 65_535 || port === 443) throw new Error("invalid origin");
  }
  const url = new URL(value);
  if (url.protocol !== "https:" || url.pathname !== "/" || url.search || url.hash
    || (value !== url.origin && value !== `${url.origin}/`)) throw new Error("invalid origin");
};

function assertPayload(payload: JsonRecord): void {
  exactKeys(payload, ["app_id", "app_version_id", "audience", "expires_at", "issued_at", "issuer", "key_id", "launch", "operation", "profile", "protocol_version", "purpose", "subject"]);
  if (payload.profile !== contract.profile) throw new Error("wrong profile");
  if (payload.purpose !== "app_launch") throw new Error("wrong purpose");
  if (payload.operation !== "session.create") throw new Error("wrong operation");
  if (payload.protocol_version !== 0) throw new Error("wrong protocol_version");
  if (typeof payload.key_id !== "string" || !keyIdPattern.test(payload.key_id)) throw new Error("invalid key_id");
  assertOrigin(payload.issuer);
  assertOrigin(payload.audience);
  assertUuid(payload.app_id);
  assertUuid(payload.app_version_id);
  assertTimestamp(payload.issued_at);
  assertTimestamp(payload.expires_at);
  const ttl = Date.parse(payload.expires_at) - Date.parse(payload.issued_at);
  if (ttl <= 0 || ttl > 60_000) throw new Error("invalid TTL");
  exactKeys(payload.launch, ["launch_id", "route_id"]);
  assertUuid(payload.launch.launch_id);
  if (typeof payload.launch.route_id !== "string" || !routePattern.test(payload.launch.route_id)) throw new Error("invalid route_id");
  const subject = payload.subject;
  if (subject.link_state === "linked") {
    exactKeys(subject, ["installation_id", "link_epoch", "link_state", "pairwise_subject"]);
    if (!Number.isInteger(subject.link_epoch) || subject.link_epoch < 1 || subject.link_epoch > 2_147_483_647) throw new Error("invalid link_epoch");
  } else if (subject.link_state === "shadow") {
    exactKeys(subject, ["installation_id", "link_state", "pairwise_subject"]);
  } else {
    throw new Error("invalid link_state");
  }
  if (!pairwisePattern.test(subject.pairwise_subject)) throw new Error("invalid pairwise subject");
  assertUuid(subject.installation_id);
}

const publicKey = createPublicKey({
  key: Buffer.concat([
    Buffer.from("302a300506032b6570032100", "hex"),
    Buffer.from(contract.fixture_key.public_key_base64url, "base64url"),
  ]),
  format: "der",
  type: "spki",
});

for (const fixture of contract.fixtures as JsonRecord[]) {
  const payload = Buffer.from(fixture.payload_base64url, "base64url");
  if (payload.toString("base64url") !== fixture.payload_base64url) throw new Error("noncanonical fixture base64url");
  const signature = Buffer.from(fixture.signature_base64url, "base64url");
  if (signature.length !== 64) throw new Error("fixture signature length drift");
  if (!verify(null, Buffer.concat([Buffer.from(contract.signing.domain), payload]), publicKey, signature)) {
    throw new Error(`fixture signature failed: ${fixture.subject}`);
  }
  if (verify(null, Buffer.concat([Buffer.from("atum.app-lifecycle.v2\0"), payload]), publicKey, signature)) {
    throw new Error("lifecycle signing-domain crossover accepted");
  }
  const parsed = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(payload));
  assertPayload(parsed);
  if (parsed.operation !== fixture.operation || parsed.launch.launch_id !== fixture.launch_id
    || parsed.subject.link_state !== fixture.subject) {
    throw new Error("fixture routing binding failed");
  }
}

const linked = JSON.parse(Buffer.from(contract.fixtures[0].payload_base64url, "base64url").toString("utf8"));
const invalidPayloads = [
  { ...structuredClone(linked), operation: "session.refresh" },
  { ...structuredClone(linked), purpose: "app_lifecycle" },
  { ...structuredClone(linked), protocol_version: 1 },
  (() => { const value = structuredClone(linked); value.launch = { launch_id: value.launch.launch_id, path: "/readings" }; return value; })(),
  (() => { const value = structuredClone(linked); value.launch.route_id = "/readings"; return value; })(),
  (() => { const value = structuredClone(linked); delete value.subject.link_epoch; return value; })(),
  (() => { const value = structuredClone(linked); value.subject.link_state = "shadow"; return value; })(),
  (() => { const value = structuredClone(linked); value.subject.user_id = "11111111-1111-4111-8111-111111111111"; return value; })(),
  (() => { const value = structuredClone(linked); value.subject.email = "person@example.com"; return value; })(),
  (() => { const value = structuredClone(linked); value.display_name = "Minh"; return value; })(),
  (() => { const value = structuredClone(linked); value.subject.pairwise_subject = "77777777-7777-4777-8777-777777777777"; return value; })(),
  (() => { const value = structuredClone(linked); value.expires_at = "2026-09-02T10:01:00.001Z"; return value; })(),
  (() => { const value = structuredClone(linked); value.key_id = "k\u00e9y"; return value; })(),
  (() => { const value = structuredClone(linked); value.key_id = "k".repeat(129); return value; })(),
  (() => { const value = structuredClone(linked); value.issuer = "https://"; return value; })(),
  (() => { const value = structuredClone(linked); value.audience = "https://user@moon.example"; return value; })(),
  (() => { const value = structuredClone(linked); value.issuer = "https://atum.example:0"; return value; })(),
  (() => { const value = structuredClone(linked); value.issuer = "https://atum.example:65536"; return value; })(),
  (() => { const value = structuredClone(linked); value.issuer = "https://atum.example:443"; return value; })(),
  (() => { const value = structuredClone(linked); value.issuer = "https://Atum.example"; return value; })(),
  (() => { const value = structuredClone(linked); value.issuer = "https://\u00e9.example"; return value; })(),
  (() => { const value = structuredClone(linked); value.issuer = "https://[::1]"; return value; })(),
  (() => { const value = structuredClone(linked); value.issuer = "https://127.0.0.1"; return value; })(),
  (() => { const value = structuredClone(linked); value.issuer = "https://0x7f.1"; return value; })(),
  (() => { const value = structuredClone(linked); value.issuer = "https://atum.example:08443"; return value; })(),
  (() => { const value = structuredClone(linked); value.issuer = "https://x:8\u0660"; return value; })(),
];
for (const accepted of ["https://atum.example:8443/", "https://atum.example/", "https://a.b-c.example:65535", "https://1.a1.example"]) {
  const value = structuredClone(linked);
  value.issuer = accepted;
  assertPayload(value);
}
for (const value of invalidPayloads) {
  let rejected = false;
  try { assertPayload(value); } catch { rejected = true; }
  if (!rejected) throw new Error("mandatory app launch negative vector accepted");
}

if ((contract.mandatory_negative_vectors as string[]).length !== 38
  || new Set(contract.mandatory_negative_vectors).size !== 38) {
  throw new Error("mandatory negative-vector catalogue drift");
}
if (Object.keys(contract.integration_obligations).sort().join(",") !== "IO-1,IO-2,IO-3,IO-4") {
  throw new Error("integration obligation catalogue drift");
}

console.log("APP_LAUNCH_V1_OK implementation=typescript fixtures=2 targeted_negative_vectors=26 catalogue=38");
