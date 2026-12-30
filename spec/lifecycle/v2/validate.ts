import { createHash, createPublicKey, verify } from "node:crypto";
import { readFileSync } from "node:fs";

type JsonRecord = Record<string, any>;

const here = import.meta.url;
const contractBytes = readFileSync(new URL("./lifecycle-contract.json", here));
const expectedDigest = readFileSync(new URL("./PINNED-SHA256", here), "utf8").trim();
const actualDigest = createHash("sha256").update(contractBytes).digest("hex");
if (actualDigest !== expectedDigest) throw new Error("lifecycle v2 contract pin mismatch");

const contract = JSON.parse(contractBytes.toString("utf8")) as JsonRecord;
if (contract.profile !== "atum.app-lifecycle/2" || contract.protocol_release !== "0.7.12") {
  throw new Error("lifecycle v2 identity drift");
}
if (contract.signing.domain !== "atum.app-lifecycle.v2\0") throw new Error("lifecycle v2 domain drift");
if (contract.predecessor.profile !== "atum.app-lifecycle/1"
  || contract.predecessor.sha256 !== "f2829a22606f3ee5f2f77c5cd19f553360265bf0eb4ca5b974695def55a078d6") {
  throw new Error("lifecycle v1 predecessor pin drift");
}

const operations = new Set(["claim.redeemed", "link.unlinked"]);
const pairwisePattern = /^ps_[A-Za-z0-9_-]{43}$/u;
const digestPattern = /^[A-Za-z0-9_-]{43}$/u;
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

function assertEvent(payload: JsonRecord): void {
  exactKeys(payload, ["app_id", "app_version_id", "audience", "event", "expires_at", "issued_at", "issuer", "key_id", "operation", "profile", "protocol_version", "purpose"]);
  if (payload.profile !== contract.profile || !operations.has(payload.operation)) throw new Error("invalid operation/profile");
  exactKeys(payload.event, ["app_id", "app_version_id", "data", "event_id", "occurred_at", "profile", "type"]);
  if (payload.event?.type !== payload.operation) throw new Error("event operation mismatch");
  if (payload.event.app_id !== payload.app_id || payload.event.app_version_id !== payload.app_version_id) {
    throw new Error("event app binding mismatch");
  }
  assertUuid(payload.app_id);
  assertUuid(payload.app_version_id);
  assertUuid(payload.event.event_id);
  assertTimestamp(payload.event.occurred_at);
  assertTimestamp(payload.issued_at);
  assertTimestamp(payload.expires_at);
  const data = payload.event.data;
  if (!Number.isInteger(data.link_epoch) || data.link_epoch < 1 || data.link_epoch > 2_147_483_647) {
    throw new Error("invalid link_epoch");
  }
  if (!pairwisePattern.test(data.pairwise_subject)) throw new Error("invalid pairwise subject");
  if (!digestPattern.test(data.external_account_ref_hash)) throw new Error("invalid external ref hash");
  assertUuid(data.installation_id);
  if ("link_id" in data) throw new Error("link_id forbidden");

  if (payload.operation === "claim.redeemed") {
    if (payload.event.profile !== "atum.claims/1") throw new Error("wrong claim event profile");
    exactKeys(data, ["claim_id", "external_account_ref_hash", "installation_id", "link_epoch", "pairwise_subject"]);
    assertUuid(data.claim_id);
  } else {
    if (payload.event.profile !== "atum.link/1") throw new Error("wrong unlink event profile");
    exactKeys(data, ["assertions_revoked_at", "data_disposition", "external_account_ref_hash", "installation_id", "link_epoch", "pairwise_subject", "reason"]);
    assertTimestamp(data.assertions_revoked_at);
    if (data.data_disposition !== "app_retains") throw new Error("unlink may not authorize deletion");
    if (!["member_disconnected", "app_requested", "operator", "membership_suspended", "membership_retired"].includes(data.reason)) {
      throw new Error("invalid unlink reason");
    }
  }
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
    throw new Error(`fixture signature failed: ${fixture.operation}`);
  }
  if (verify(null, Buffer.concat([Buffer.from("atum.app-lifecycle.v1\0"), payload]), publicKey, signature)) {
    throw new Error("v1 signing-domain crossover accepted");
  }
  const parsed = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(payload));
  assertEvent(parsed);
  if (parsed.operation !== fixture.operation || parsed.event.event_id !== fixture.event_id) {
    throw new Error("fixture routing binding failed");
  }
}

const claimFixture = JSON.parse(Buffer.from(contract.fixtures[0].payload_base64url, "base64url").toString("utf8"));
const invalidPayloads = [
  { ...structuredClone(claimFixture), operation: "identity.deleted" },
  { ...structuredClone(claimFixture), operation: "link.unlinked" },
  (() => { const value = structuredClone(claimFixture); delete value.event.data.link_epoch; return value; })(),
  (() => { const value = structuredClone(claimFixture); value.event.data.link_epoch = 0; return value; })(),
  (() => { const value = structuredClone(claimFixture); value.event.data.link_epoch = -1; return value; })(),
  (() => { const value = structuredClone(claimFixture); value.event.data.link_epoch = 1.5; return value; })(),
  (() => { const value = structuredClone(claimFixture); value.event.data.link_id = "11111111-1111-4111-8111-111111111111"; return value; })(),
];
for (const value of invalidPayloads) {
  let rejected = false;
  try { assertEvent(value); } catch { rejected = true; }
  if (!rejected) throw new Error("mandatory lifecycle v2 negative vector accepted");
}

const unlinkFixture = JSON.parse(Buffer.from(contract.fixtures[1].payload_base64url, "base64url").toString("utf8"));
unlinkFixture.event.data.data_disposition = "app_deletes";
let deletionRejected = false;
try { assertEvent(unlinkFixture); } catch { deletionRejected = true; }
if (!deletionRejected) throw new Error("unlink deletion inference accepted");

if ((contract.mandatory_negative_vectors as string[]).length !== 32
  || new Set(contract.mandatory_negative_vectors).size !== 32) {
  throw new Error("mandatory negative-vector catalogue drift");
}

console.log("LIFECYCLE_V2_OK implementation=typescript fixtures=2 targeted_negative_vectors=8 catalogue=32");
