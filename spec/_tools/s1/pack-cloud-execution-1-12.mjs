// atum.cloud-execution/1.12 — which derived capabilities may enter a turn sandbox.
//
// 1.11 is the frozen daily-cap pack. 1.12 is additive over it: every 1.11 type, message,
// invariant and fixture is carried unchanged. It adds the turn-scoped Google access-token file
// as the second capability channel beside the model grant, and states that the closed sandbox
// environment gains no name. Text only for the wire; the two new messages are conformance
// vectors, not a route or an environment variable.
import { arr, constant, enumOf, int, obj, oneOf, ref } from "./lib.mjs";
import { buildCloudExecution111 } from "./pack-cloud-execution-1-11.mjs";

const BASE_DIR = "spec/cloud-execution/v1.11";
const GOOGLE_DIR = "spec/google-connection/v2";
const ONE_HOUR_MS = 3_600_000;
const MAX_CREDENTIAL_BYTES = 16_384;

const turnCredential = obj({
  name: enumOf(["google_token.json", "google_client_secret.json"]),
  contents: enumOf(["access_token_plus_placeholders", "placeholders_only"]),
  path: constant("hermes_home_root"),
  mode: constant(0o600),
  maxBytes: constant(MAX_CREDENTIAL_BYTES),
  lifetimeMs: int(1, ONE_HOUR_MS),
  durable: constant("none"),
  inHomeFiles: constant(false),
  inArchiveFiles: constant(false),
  inExport: constant(false),
  modelContext: constant("absent"),
  fileToolRead: constant("denied"),
  toolOutput: constant("redacted"),
  answer: constant("redacted"),
});
const capability = oneOf(
  obj({ capability: constant("model_grant"), channel: constant("closed_environment"),
    durable: constant("none"), boundToTurn: constant(true), inModelContext: constant(false) }),
  obj({ capability: constant("google_access_token_file"), channel: constant("hydrate_credentials_header"),
    durable: constant("none"), boundToTurn: constant(true), inModelContext: constant(false) }),
);

export function buildCloudExecution112({ base }) {
  const v111 = buildCloudExecution111({ base });
  const basePin = base(BASE_DIR);
  const google = base(GOOGLE_DIR);
  const contract = structuredClone(v111.contract);
  contract.version = "1.12";
  contract.base = {
    contract: "atum.cloud-execution/1.11", path: BASE_DIR, sha256: basePin.digest,
    rule: "additive: every 1.11 type, message, invariant and fixture is carried unchanged; 1.12 adds the turn-scoped Google credential file and the closed sandbox capability vectors, and amends only the derived-capability and sandbox-environment text",
  };
  contract.row = "Secrets custody item 20 (D2/D3): the turn-scoped Google access-token file and the closed sandbox capability list";
  contract.dependencies = [
    ...(v111.contract.dependencies ?? []),
    { contract: "atum.google-connection/2", path: GOOGLE_DIR, sha256: google.digest },
  ];
  contract.amendments = [...contract.amendments,
    {
      id: "A15",
      sections: ["§6.3", "§6.4"],
      change: "the turn sandbox may hold exactly one Google credential, and it arrives out of band: the hydrate archive's credentials map, whose only names are google_token.json and google_client_secret.json. google_token.json is written at the root of the turn's ephemeral HERMES_HOME, mode 0600, at most 16384 bytes, and holds the at-most-one-hour access token with the 13 scopes of 0290 plus the literal non-secret placeholder atum-cloud-managed at refresh_token, client_id and client_secret; google_client_secret.json holds only the same placeholder and the localhost redirect. Neither file is in a home's file list, among the archive's files, in a persisted archive or an export; neither is in model context, and neither survives the turn. The real refresh credential never leaves the Shell and no wire carries it. The agent's own file tools refuse google_token.json and credential-shaped values are redacted from tool output and the final answer. Adding a credential name is a contract change. See atum.google-connection/2",
    },
    {
      id: "A16",
      sections: ["§6.4"],
      change: "the closed sandbox environment list is unchanged and gains no Google or credential name. The model grant remains its only credential-shaped value (ATUM_MODEL_BASE_URL, ATUM_MODEL_KEY, ATUM_MODEL_ALIAS): opaque, aliased, ceilinged and lease-bound. 1.8 A8's four optional Google entries are superseded: the full-power controller of 0290 emits ATUM_GOOGLE_FENCE_ROUTE, ATUM_GOOGLE_LATCHED, ATUM_GOOGLE_TOOLS_URL and ATUM_GOOGLE_TOOLS_TOKEN nowhere, and the Google access token travels only in the hydrate credentials header of A15. No durable secret, refresh credential, provider key, recovery key, controller credential, storage or database credential enters by either channel",
    },
  ];
  contract.types = {
    ...contract.types,
    google_turn_credential: turnCredential,
    sandbox_capability: capability,
  };
  contract.messages = {
    ...contract.messages,
    "google.turn-file.vectors": { direction: "conformance", schema: obj({
      turnMaxMs: constant(ONE_HOUR_MS), maxLifetimeMs: int(1, ONE_HOUR_MS),
      credentials: arr(ref("google_turn_credential"), { min: 2, max: 2 }) }) },
    "sandbox.capability.vectors": { direction: "conformance", schema: obj({
      vectors: arr(ref("sandbox_capability"), { min: 2, max: 2, unique: true }) }) },
  };
  contract.invariants = [...contract.invariants,
    { id: "google_turn_file.within_turn", message: "google.turn-file.vectors", op: "le",
      left: "maxLifetimeMs", right: ["turnMaxMs"], required: true },
  ];

  const fixtures = { ...v111.fixtures };
  const add = (file, message, value, expect = "accept", violation) => {
    const path = `fixtures/${file}`;
    if (fixtures[path]) throw new Error(`fixture ${file} already exists in ${BASE_DIR}`);
    fixtures[path] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const token = { name: "google_token.json", contents: "access_token_plus_placeholders", path: "hermes_home_root",
    mode: 384, maxBytes: MAX_CREDENTIAL_BYTES, lifetimeMs: ONE_HOUR_MS, durable: "none", inHomeFiles: false,
    inArchiveFiles: false, inExport: false, modelContext: "absent", fileToolRead: "denied",
    toolOutput: "redacted", answer: "redacted" };
  const client = { name: "google_client_secret.json", contents: "placeholders_only", path: "hermes_home_root",
    mode: 384, maxBytes: MAX_CREDENTIAL_BYTES, lifetimeMs: ONE_HOUR_MS, durable: "none", inHomeFiles: false,
    inArchiveFiles: false, inExport: false, modelContext: "absent", fileToolRead: "denied",
    toolOutput: "redacted", answer: "redacted" };

  add("google-turn-file.vectors.json", "google.turn-file.vectors", {
    turnMaxMs: ONE_HOUR_MS, maxLifetimeMs: ONE_HOUR_MS, credentials: [token, client],
  });
  add("google-turn-file-in-home.vectors.json", "google.turn-file.vectors", {
    turnMaxMs: ONE_HOUR_MS, maxLifetimeMs: ONE_HOUR_MS, credentials: [{ ...token, inHomeFiles: true }, client],
  }, "reject", "const");
  add("google-turn-file-extra-name.vectors.json", "google.turn-file.vectors", {
    turnMaxMs: ONE_HOUR_MS, maxLifetimeMs: ONE_HOUR_MS,
    credentials: [{ ...token, name: "auth.json" }, client],
  }, "reject", "enum");
  add("google-turn-file-long-lived.vectors.json", "google.turn-file.vectors", {
    turnMaxMs: ONE_HOUR_MS, maxLifetimeMs: ONE_HOUR_MS,
    credentials: [{ ...token, lifetimeMs: ONE_HOUR_MS + 1 }, client],
  }, "reject", "bound");

  add("sandbox-capability.vectors.json", "sandbox.capability.vectors", { vectors: [
    { capability: "model_grant", channel: "closed_environment", durable: "none", boundToTurn: true, inModelContext: false },
    { capability: "google_access_token_file", channel: "hydrate_credentials_header", durable: "none", boundToTurn: true, inModelContext: false },
  ] });
  add("sandbox-capability-durable.vectors.json", "sandbox.capability.vectors", { vectors: [
    { capability: "model_grant", channel: "closed_environment", durable: "none", boundToTurn: true, inModelContext: false },
    { capability: "google_access_token_file", channel: "hydrate_credentials_header", durable: "ciphertext", boundToTurn: true, inModelContext: false },
  ] }, "reject", "variant");
  add("sandbox-capability-unknown.vectors.json", "sandbox.capability.vectors", { vectors: [
    { capability: "model_grant", channel: "closed_environment", durable: "none", boundToTurn: true, inModelContext: false },
    { capability: "refresh_token", channel: "hydrate_credentials_header", durable: "none", boundToTurn: true, inModelContext: false },
  ] }, "reject", "variant");

  return { dir: "spec/cloud-execution/v1.12", carriesBase: BASE_DIR, contract, fixtures, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.cloud-execution/1.12\`: the turn sandbox's derived capabilities

- **Row:** ${c.row}. Authored on 2026-10-21.
- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. Every 1.11 type, message, invariant and fixture is carried byte for byte.
- **Dependency:** \`atum.google-connection/2\`, pinned \`${c.dependencies.at(-1).sha256}\`.
- **Boundary:** contract and synthetic fixtures only. It changes no route, environment variable, sandbox template, controller, migration or flag.
- **Status:** unmerged 1.12 candidate; frozen when merged, and never edited after.
- **Checked by** \`pnpm verify:s1-contracts\`.

## Why 1.12

The frozen 1.8 pack says the Google access credential is "memory-only" with
\`sandboxPersistence: none\`, and 1.8 A8 lists four optional Google environment names. The
merged full-power path (0290) ships none of those names: the controller writes the turn's
access token as a 0600 file in the turn's \`HERMES_HOME\`, through the hydrate archive's
\`credentials\` header. 1.12 states that path without rewriting 1.11, which stays byte-identical.

This is not a new secret class. It is the second **derived capability** the sandbox may hold,
beside the model grant. A capability is minted for the turn, bound to it, and dies with it. A
durable secret is never a capability.

## The two capability channels

| Capability | Channel | Shape | Lifetime |
| --- | --- | --- | --- |
| Model grant | the closed environment: \`ATUM_MODEL_BASE_URL\`, \`ATUM_MODEL_KEY\`, \`ATUM_MODEL_ALIAS\` | opaque bearer, stored as a digest, aliased, ceilinged, lease-bound | the turn |
| Google access token | the hydrate archive's \`credentials\` header | \`google_token.json\` at the root of \`HERMES_HOME\`, mode 0600 (permission bits 384), at most ${MAX_CREDENTIAL_BYTES} bytes, and \`google_client_secret.json\` beside it | at most one hour, never past the turn |

The Google file holds the one-hour access token and the literal non-secret placeholder
\`atum-cloud-managed\` at \`refresh_token\`, \`client_id\` and \`client_secret\`. It carries the 13
scopes of 0290. It is not in a home's file list, not among the archive's \`files\`, and not in
an export or a backup; it is never in model context; and the agent's own file tools refuse it,
with credential-shaped values redacted from tool output and the final answer. The real refresh credential never leaves the Shell. The
companion app lane implements the two guards; this pack states the requirement.

## The closed environment (A16)

The environment list does not change. It still has exactly the required and optional names of
§6.4, and the only credential-shaped values are the model grant's three names. The four Google
names of 1.8 A8 are not emitted by the full-power controller. No credential name is added, and
a sandbox that sees any other name refuses it.

## Negative space

The conformance vectors pin that a capability is never durable, never in model context and
never survives the turn; that the credential pair is exactly the two allowed names; and that a
refresh token is on no wire at all. A file in a home, an extra name, a lifetime past one hour
and a credential-shaped sandbox environment value are all refusals.

## Relation to 1.11 and 1.8

1.11's daily-cap refusal is untouched. 1.8's \`google.sandbox-env.vectors\` is carried because
1.12 carries every 1.11 fixture; A16 records that those four names are superseded by the hydrate
header. The dependencies carry \`atum.google-connection/1\` from 1.8 and add
\`atum.google-connection/2\`; A15 is the operative one from 1.12 on. Consumers that validate
1.11 keep validating it; a consumer that validates 1.12 gets the current turn contract.

## Conformance

Every \`accept\` fixture is a valid message and every \`reject\` fixture names the violation
category its \`contract.json\` entry records. The two checkers prove the pack is
self-consistent; a controller or sandbox proves the wire in its own tests.
`;
}
