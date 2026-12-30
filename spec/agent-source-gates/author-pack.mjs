#!/usr/bin/env node
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const family = dirname(fileURLToPath(import.meta.url));
const root = join(family, "v1");
const fixturesRoot = join(root, "fixtures");
mkdirSync(fixturesRoot, { recursive: true });

const writeJson = (relative, value) => {
  const path = join(root, relative);
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, `${JSON.stringify(value, null, 2)}\n`);
};
const uuid = { type: "string", pattern: "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}" };
const revision = { type: "integer", min: 0, max: 9007199254740991 };
const gates = {
  type: "object",
  required: Object.fromEntries(["google", "folders", "messages", "browser", "location", "team_spaces"]
    .map(key => [key, { type: "boolean" }])),
  optional: {},
  additional: false,
};
const snapshot = {
  type: "object",
  required: { profile: { const: "atum.agent-source-gates/1" }, revision: { ref: "revision" }, gates: { ref: "gates" } },
  optional: {}, additional: false, maxEncodedBytes: 4096,
};
const contract = {
  contract_id: "atum.agent-source-gates",
  version: 1,
  status: "frozen",
  protocol_release: "0.7.57",
  row: "Owner 2026-10-29: one account-scoped revisioned snapshot projects the six existing source opt-outs to every host",
  parameters: { maximum_route_bytes: 4096, maximum_revision: 9007199254740991 },
  types: {
    uuid, revision, gates, snapshot,
    write: {
      type: "object",
      required: {
        profile: { const: "atum.agent-source-gates/1" }, requestId: { ref: "uuid" },
        expectedRevision: { ref: "revision" }, gates: { ref: "gates" },
      },
      optional: {}, additional: false, maxEncodedBytes: 4096,
    },
    write_conflict: {
      type: "object",
      required: {
        profile: { const: "atum.agent-source-gates/1" }, error: { const: "revision_conflict" },
        current: { ref: "snapshot" },
      },
      optional: {}, additional: false, maxEncodedBytes: 4096,
    },
  },
  directions: {
    owner_to_platform: { forbidden_fields: ["*credential*", "*password*", "*secret*", "*token*"] },
    platform_to_owner: { forbidden_fields: ["*credential*", "*password*", "*secret*", "*token*"] },
  },
  messages: {
    "gate.snapshot": { direction: "platform_to_owner", schema: { ref: "snapshot" } },
    "gate.write": { direction: "owner_to_platform", schema: { ref: "write" } },
    "gate.write-conflict": { direction: "platform_to_owner", schema: { ref: "write_conflict" } },
  },
  invariants: [],
  state_machines: {},
};

const allOn = { google: true, folders: true, messages: true, browser: true, location: true, team_spaces: true };
const selective = { ...allOn, google: false, messages: false, team_spaces: false };
const fixtures = new Map();
const add = (name, message, expect, body, violation) => {
  const file = `fixtures/${name}.json`;
  fixtures.set(file, body);
  contract.fixtures ??= [];
  contract.fixtures.push({ file, message, expect, ...(violation ? { violation } : {}) });
};

add("snapshot-default-on", "gate.snapshot", "accept", {
  profile: "atum.agent-source-gates/1", revision: 0, gates: allOn,
});
add("snapshot-selective-off", "gate.snapshot", "accept", {
  profile: "atum.agent-source-gates/1", revision: 7, gates: selective,
});
add("snapshot-max-revision", "gate.snapshot", "accept", {
  profile: "atum.agent-source-gates/1", revision: 9007199254740991, gates: allOn,
});
add("write-disable", "gate.write", "accept", {
  profile: "atum.agent-source-gates/1", requestId: "35700000-0000-4000-8000-000000000001",
  expectedRevision: 0, gates: selective,
});
add("write-reenable", "gate.write", "accept", {
  profile: "atum.agent-source-gates/1", requestId: "35700000-0000-4000-8000-000000000002",
  expectedRevision: 7, gates: allOn,
});
add("write-stale-revision-conflict", "gate.write-conflict", "accept", {
  profile: "atum.agent-source-gates/1", error: "revision_conflict",
  current: { profile: "atum.agent-source-gates/1", revision: 8, gates: selective },
});
add("snapshot-unknown-gate-rejected", "gate.snapshot", "reject", {
  profile: "atum.agent-source-gates/1", revision: 1, gates: { ...allOn, future_source: true },
}, "unknown_field");
add("write-unknown-gate-rejected", "gate.write", "reject", {
  profile: "atum.agent-source-gates/1", requestId: "35700000-0000-4000-8000-000000000003",
  expectedRevision: 0, gates: { ...allOn, future_source: false },
}, "unknown_field");
add("write-missing-gate-rejected", "gate.write", "reject", {
  profile: "atum.agent-source-gates/1", requestId: "35700000-0000-4000-8000-000000000004",
  expectedRevision: 0, gates: Object.fromEntries(Object.entries(allOn).filter(([key]) => key !== "location")),
}, "missing");
add("write-gate-type-rejected", "gate.write", "reject", {
  profile: "atum.agent-source-gates/1", requestId: "35700000-0000-4000-8000-000000000005",
  expectedRevision: 0, gates: { ...allOn, browser: "yes" },
}, "type");
add("write-negative-revision-rejected", "gate.write", "reject", {
  profile: "atum.agent-source-gates/1", requestId: "35700000-0000-4000-8000-000000000006",
  expectedRevision: -1, gates: allOn,
}, "bound");
add("write-extra-field-rejected", "gate.write", "reject", {
  profile: "atum.agent-source-gates/1", requestId: "35700000-0000-4000-8000-000000000007",
  expectedRevision: 0, gates: allOn, assistantId: "35700000-0000-4000-8000-000000000099",
}, "unknown_field");
add("write-malformed-request-id-rejected", "gate.write", "reject", {
  profile: "atum.agent-source-gates/1", requestId: "not-a-uuid", expectedRevision: 0, gates: allOn,
}, "pattern");

contract.pack_files = ["README.md", "contract.json", ...fixtures.keys()].sort();
contract.fixtures.sort((left, right) => left.file.localeCompare(right.file));
const readme = `# Agent source gates v1

\`atum.agent-source-gates/1\` is the private owner-to-platform synchronization contract for the six existing source opt-outs: \`google\`, \`folders\`, \`messages\`, \`browser\`, \`location\`, and \`team_spaces\`. It creates no per-source enrollment or permission grant. An absent platform row projects revision zero with every gate ON; an explicit false wins for every descriptor that names that gate.

The owner reads one complete snapshot and writes one complete snapshot with an exact expected revision and idempotent request ID. A stale \`expectedRevision\` returns HTTP 409 with the frozen \`gate.write-conflict\` body and current snapshot. Unknown, missing, or non-boolean gate keys are rejected rather than ignored. Revisions are safe nonnegative integers and every request/response is bounded to 4,096 encoded bytes.

Gate revision is private authority data. Runtimes continue consuming the unchanged \`atum.agent-sources/1\` access snapshot and \`atum.agent-sweep/2\` occurrence messages.

Protocol release: \`@atum/protocol\` 0.7.57.
`;
writeFileSync(join(root, "README.md"), readme);
writeJson("contract.json", contract);
for (const [relative, body] of fixtures) writeJson(relative, body);

const digest = createHash("sha256");
for (const relative of contract.pack_files) {
  const path = Buffer.from(relative, "utf8");
  const body = readFileSync(join(root, relative));
  const pathLength = Buffer.alloc(4); pathLength.writeUInt32BE(path.length);
  const bodyLength = Buffer.alloc(8); bodyLength.writeBigUInt64BE(BigInt(body.length));
  digest.update(pathLength).update(path).update(bodyLength).update(body);
}
writeFileSync(join(root, "PINNED-SHA256"), `${digest.digest("hex")}\n`);
console.log(`authored ${root}`);
