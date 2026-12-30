// atum.workspace-transactions/1: the workspace grant; the manifest, read, stage and commit
// broker operations; the transaction manifest (S1 build plan section 3.6).
import { COMMON_TYPES, arr, bool, constant, enumOf, int, nullable, obj, oneOf, ref, str } from "./lib.mjs";
import { ID, T0 } from "./fixtures.mjs";

export const WS_OPERATIONS = ["ws_manifest", "ws_read", "ws_stage", "ws_commit", "ws_place"];
export const WS_REASONS = ["invalid", "not_eligible", "stale_term", "grant_revoked", "excluded_name", "too_large",
  "too_many", "depth_exceeded", "not_found", "conflict", "unknown"];
const P = { manifest_max_entries: 5000, manifest_max_depth: 16, outputs_max: 16, output_max_bytes: 33554432,
  total_max_bytes: 67108864, put_timeout_ms: 120000, hydrate_max_bytes: 67108864, hydrate_max_files: 2000 };

const T = {
  ...COMMON_TYPES,
  etag: str(1, 512, "[!-~]+"),
  ws_path: str(1, 1024, "[^\\u0000]+"),
  resource: obj({ storage: str(1, 255, "[!-~]+"), space: str(1, 255, "[!-~]+"), opaque: str(1, 255, "[!-~]+") }),
  local_state: enumOf(["clean", "dirty", "new", "absent"]),
  device_revision: obj({ inode: int(0, 9007199254740991), mtimeNs: str(1, 24, "[0-9]+"), size: int(0, 9007199254740991) }),
  manifest_entry: obj({ path: ref("ws_path"), etag: ref("etag"), size: int(0, P.output_max_bytes), sha256: ref("sha256_hex"),
    kind: enumOf(["file", "container"]) }),
  input: obj({ resource: ref("resource"), path: ref("ws_path"), etag: ref("etag"), size: int(0, P.output_max_bytes),
    sha256: ref("sha256_hex"), source: str(1, 300, "cloud|device:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"),
    localState: ref("local_state") }, { deviceRevision: ref("device_revision") }),
  output: obj({ path: ref("ws_path"), mode: enumOf(["create", "replace"]), baseEtag: nullable(ref("etag")),
    artifact: obj({ sha256: ref("sha256_hex"), size: int(0, P.output_max_bytes), staged: obj({ artifactId: ref("uuid") }) }),
    state: enumOf(["placed", "sibling", "unknown", "not_attempted"]) },
    { placed: nullable(obj({ resource: ref("resource"), etag: ref("etag") })), siblingPath: nullable(ref("ws_path")) }),
};

const brokerRequest = (operation, extra) => obj({ executorId: ref("uuid"), operation: constant(operation), leaseToken: ref("uuid"),
  grantId: ref("uuid"), ...extra });
const MESSAGES = {
  "grant.request": { direction: "owner_to_platform", schema: obj({ agentPrincipal: ref("uuid") }) },
  "grant.response": { direction: "platform_to_owner", schema: obj({ grantId: ref("uuid"), agentPrincipal: ref("uuid"),
    label: str(1, 255, "/[!-~ ]+"), createdAt: ref("timestamp_ms") }) },
  "ws_manifest.request": { direction: "controller_to_platform", schema: brokerRequest("ws_manifest", { taskId: ref("uuid") }) },
  "ws_manifest.response": { direction: "platform_to_controller", schema: obj({ entries: arr(ref("manifest_entry"), { max: P.manifest_max_entries }),
    truncated: bool, excluded: int(0, 1000000) }) },
  "ws_read.request": { direction: "controller_to_platform", schema: brokerRequest("ws_read", { taskId: ref("uuid"),
    resource: ref("resource"), etag: ref("etag") }) },
  "ws_stage.request": { direction: "controller_to_platform", schema: brokerRequest("ws_stage", { taskId: ref("uuid"),
    artifactId: ref("uuid"), sha256: ref("sha256_hex"), size: int(0, P.output_max_bytes) }) },
  "ws_stage.response": { direction: "platform_to_controller", schema: obj({ artifactId: ref("uuid"), staged: bool }) },
  "ws_commit.request": { direction: "controller_to_platform", schema: brokerRequest("ws_commit", { taskId: ref("uuid"),
    inputManifestHash: ref("sha256_hex"),
    dependencies: arr(obj({ resource: ref("resource"), path: ref("ws_path"), etag: ref("etag") }), { max: P.manifest_max_entries }),
    placements: arr(obj({ path: ref("ws_path"), mode: enumOf(["create", "replace"]), baseEtag: nullable(ref("etag")),
      artifactId: ref("uuid"), sha256: ref("sha256_hex") }), { max: P.outputs_max }) }) },
  "ws_commit.response": { direction: "platform_to_controller", schema: obj({
    result: enumOf(["committed", "committed_with_siblings", "stale_inputs", "unknown"]),
    dependencyCheck: obj({ at: ref("timestamp_ms"), changed: arr(obj({ path: ref("ws_path"), expected: ref("etag"),
      actual: oneOf(ref("etag"), constant("absent")) }), { max: P.manifest_max_entries }) }),
    outputs: arr(obj({ path: ref("ws_path"), state: enumOf(["placed", "sibling", "unknown", "not_attempted"]),
      placed: nullable(obj({ resource: ref("resource"), etag: ref("etag") })), siblingPath: nullable(ref("ws_path")) }), { max: P.outputs_max }) }) },
  "ws.error": { direction: "platform_to_client", schema: obj({ error: enumOf(["matrix_400", "matrix_403", "matrix_404", "matrix_409", "matrix_412", "matrix_503"]) },
    { details: obj({ reason: enumOf(WS_REASONS) }) }) },
  "transaction.manifest": { direction: "controller_store", schema: obj({
    v: constant(1), taskId: ref("uuid"), owner: ref("uuid"), agent: ref("uuid"), invocationId: ref("uuid"),
    leaseGeneration: int(1, 9007199254740991),
    workspace: obj({ resource: ref("resource"), label: str(1, 255, "/[!-~ ]+") }),
    inputs: arr(ref("input"), { max: P.hydrate_max_files }), inputManifestHash: ref("sha256_hex"),
    outputs: arr(ref("output"), { max: P.outputs_max }), deletionsProposed: arr(ref("ws_path"), { max: 1000 }),
    dependencyCheck: obj({ at: ref("timestamp_ms"), changed: arr(obj({ path: ref("ws_path"), expected: ref("etag"),
      actual: oneOf(ref("etag"), constant("absent")) }), { max: P.manifest_max_entries }) }),
    result: enumOf(["committed", "committed_with_siblings", "stale_inputs", "unknown"]),
  }) },
  "placement.vectors": { direction: "conformance", schema: obj({ vectors: arr(obj({
    name: str(1, 80), output: obj({ path: ref("ws_path"), mode: enumOf(["create", "replace"]), baseEtag: nullable(ref("etag")) }),
    server: obj({ present: bool }, { etag: ref("etag"), excluded: bool }), inputChanged: bool,
    decision: enumOf(["place", "sibling", "refused", "not_attempted"]),
    siblingPath: nullable(ref("ws_path")), reason: nullable(enumOf(["excluded_name", "input_changed", "etag_conflict"])),
  }), { min: 1, max: 32 }) }) },
};

const inv = (id, message, op, left, right, extra = {}) => ({ id, message, op, left, right, ...extra });
const whenOutcome = (path, value) => ({ when: { path, equals: value } });
const INVARIANTS = [
  // When any input changed, the S1 rule forbids a direct overwrite: a placed output must become a sibling.
  inv("placement.changed_input_is_sibling", "placement.vectors", "same", "vectors", "vectors"),
];
// The placement rule is expressed per-vector by `decision` and asserted by the external test; the
// pack-level invariant here only guards the transaction manifest's generation arithmetic is absent
// (there is none), so we drop the trivial self-same rule.
INVARIANTS.length = 0;

const MACHINES = {
  transaction: {
    states: ["open", "staged", "checking", "committed", "committed_with_siblings", "stale_inputs", "unknown"],
    initial: ["open"], terminal: ["committed", "committed_with_siblings", "stale_inputs", "unknown"],
    transitions: [
      ["open", "staged", "stage"], ["staged", "checking", "recheck_dependencies"],
      ["checking", "committed", "all_clean_placed"], ["checking", "committed_with_siblings", "placed_as_siblings"],
      ["checking", "stale_inputs", "inputs_changed"], ["staged", "unknown", "lost_acknowledgment"],
      ["checking", "unknown", "lost_acknowledgment"],
    ],
  },
};

// ------------------------------------------------------------------ fixtures

const OWNER = ID.ownerPrincipal, AGENT = ID.agentPrincipal, E = ID.executor, L = ID.leaseToken, G = ID.workspaceGrant, TASK = ID.task;
const sha = (n) => n.toString(16).padStart(2, "0").repeat(32);
const resource = { storage: "1284d238-aa14-4f9e-bd3f-1b1f29a95df0", space: "9b5f2c71-0e8d-4a3c-8f21-6c4e2a1b3d5f", opaque: "L2FnZW50cy9UL2JyaWVmLm1k" };
const label = "/Agents/T";
const task8 = TASK.slice(0, 8);

function placementDecision(output, server, inputChanged) {
  if (server.excluded) return { decision: "refused", siblingPath: null, reason: "excluded_name" };
  const dir = output.path.includes("/") ? output.path.slice(0, output.path.lastIndexOf("/") + 1) : "";
  const base = output.path.slice(dir.length);
  const dot = base.lastIndexOf(".");
  const stem = dot > 0 ? base.slice(0, dot) : base;
  const ext = dot > 0 ? base.slice(dot) : "";
  const sibling = `${dir}${stem} (T 2026-10-04 ${task8})${ext}`;
  if (inputChanged) return { decision: "sibling", siblingPath: sibling, reason: "input_changed" };
  if (output.mode === "create") return server.present ? { decision: "sibling", siblingPath: sibling, reason: "etag_conflict" } : { decision: "place", siblingPath: null, reason: null };
  // replace
  if (!server.present) return { decision: "sibling", siblingPath: sibling, reason: "etag_conflict" };
  if (output.baseEtag !== null && output.baseEtag === server.etag) return { decision: "place", siblingPath: null, reason: null };
  return { decision: "sibling", siblingPath: sibling, reason: "etag_conflict" };
}

export function buildWorkspaceTransactions() {
  const fx = {};
  const add = (file, message, value, expect = "accept", violation) => {
    fx[`fixtures/${file}`] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const machine = (file, name, steps, expect = "accept") => {
    fx[`fixtures/${file}`] = { machine: name, value: { steps }, expect, ...(expect === "reject" ? { violation: "transition" } : {}) };
  };

  add("grant.request.json", "grant.request", { agentPrincipal: AGENT });
  add("grant.response.json", "grant.response", { grantId: G, agentPrincipal: AGENT, label, createdAt: T0 - 86400000 });
  add("grant-names-owner.request.json", "grant.request", { agentPrincipal: AGENT, ownerPrincipal: OWNER }, "reject", "forbidden_field");

  const base = { executorId: E, leaseToken: L, grantId: G };
  add("ws-manifest.request.json", "ws_manifest.request", { ...base, operation: "ws_manifest", taskId: TASK });
  add("ws-manifest.response.json", "ws_manifest.response", { entries: [
    { path: "notes/a.md", etag: "\"etag-a-1\"", size: 1200, sha256: sha(0x1a), kind: "file" },
    { path: "notes/b.md", etag: "\"etag-b-1\"", size: 800, sha256: sha(0x1b), kind: "file" },
    { path: "notes", etag: "\"etag-dir\"", size: 0, sha256: sha(0x00), kind: "container" },
  ], truncated: false, excluded: 3 });
  add("ws-read.request.json", "ws_read.request", { ...base, operation: "ws_read", taskId: TASK, resource, etag: "\"etag-a-1\"" });
  add("ws-stage.request.json", "ws_stage.request", { ...base, operation: "ws_stage", taskId: TASK, artifactId: ID.commands[0], sha256: sha(0x2a), size: 2048 });
  add("ws-stage.response.json", "ws_stage.response", { artifactId: ID.commands[0], staged: true });
  const commitReq = { ...base, operation: "ws_commit", taskId: TASK, inputManifestHash: sha(0x9c),
    dependencies: [{ resource, path: "notes/a.md", etag: "\"etag-a-1\"" }],
    placements: [{ path: "brief.md", mode: "create", baseEtag: null, artifactId: ID.commands[0], sha256: sha(0x2a) }] };
  add("ws-commit.request.json", "ws_commit.request", commitReq);
  add("ws-commit-committed.response.json", "ws_commit.response", { result: "committed", dependencyCheck: { at: T0 + 30000, changed: [] },
    outputs: [{ path: "brief.md", state: "placed", placed: { resource, etag: "\"etag-brief-1\"" }, siblingPath: null }] });
  add("ws-commit-siblings.response.json", "ws_commit.response", { result: "committed_with_siblings",
    dependencyCheck: { at: T0 + 30000, changed: [{ path: "notes/a.md", expected: "\"etag-a-1\"", actual: "\"etag-a-2\"" }] },
    outputs: [{ path: "brief.md", state: "sibling", placed: null, siblingPath: `brief (T 2026-10-04 ${task8}).md` }] });
  add("ws-commit-stale.response.json", "ws_commit.response", { result: "stale_inputs",
    dependencyCheck: { at: T0 + 30000, changed: [{ path: "notes/a.md", expected: "\"etag-a-1\"", actual: "absent" }] },
    outputs: [{ path: "brief.md", state: "sibling", placed: null, siblingPath: `brief (T 2026-10-04 ${task8}).md` }] });
  add("ws-commit-unknown.response.json", "ws_commit.response", { result: "unknown", dependencyCheck: { at: T0 + 30000, changed: [] },
    outputs: [{ path: "brief.md", state: "unknown", placed: null, siblingPath: null }] });
  add("ws-commit-names-agent.request.json", "ws_commit.request", { ...commitReq, agentPrincipal: AGENT }, "reject", "forbidden_field");
  add("ws-commit-too-many-outputs.request.json", "ws_commit.request", { ...commitReq,
    placements: Array.from({ length: 17 }, (_x, i) => ({ path: `out-${i}.md`, mode: "create", baseEtag: null, artifactId: ID.commands[0], sha256: sha(0x2a) })) }, "reject", "bound");
  add("excluded-name.error.json", "ws.error", { error: "matrix_403", details: { reason: "excluded_name" } });
  add("etag-conflict.error.json", "ws.error", { error: "matrix_412", details: { reason: "conflict" } });
  add("stale-term.error.json", "ws.error", { error: "matrix_403", details: { reason: "stale_term" } });

  const manifest = { v: 1, taskId: TASK, owner: OWNER, agent: AGENT, invocationId: ID.invocation, leaseGeneration: 41,
    workspace: { resource, label }, inputManifestHash: sha(0x9c),
    inputs: [
      { resource, path: "notes/a.md", etag: "\"etag-a-1\"", size: 1200, sha256: sha(0x1a), source: "cloud", localState: "clean" },
      { resource, path: "notes/b.md", etag: "\"etag-b-1\"", size: 800, sha256: sha(0x1b), source: `device:${ID.macbook}`, localState: "dirty",
        deviceRevision: { inode: 884210, mtimeNs: "1759564800000000000", size: 800 } },
    ],
    outputs: [{ path: "brief.md", mode: "create", baseEtag: null, artifact: { sha256: sha(0x2a), size: 2048, staged: { artifactId: ID.commands[0] } },
      state: "placed", placed: { resource, etag: "\"etag-brief-1\"" }, siblingPath: null }],
    deletionsProposed: ["old.md"], dependencyCheck: { at: T0 + 30000, changed: [] }, result: "committed" };
  add("transaction.manifest.json", "transaction.manifest", manifest);
  add("transaction-sibling.manifest.json", "transaction.manifest", { ...manifest, result: "committed_with_siblings",
    dependencyCheck: { at: T0 + 30000, changed: [{ path: "notes/a.md", expected: "\"etag-a-1\"", actual: "\"etag-a-2\"" }] },
    outputs: [{ path: "brief.md", mode: "create", baseEtag: null, artifact: { sha256: sha(0x2a), size: 2048, staged: { artifactId: ID.commands[0] } },
      state: "sibling", placed: null, siblingPath: `brief (T 2026-10-04 ${task8}).md` }] });
  add("transaction-leaks-etag-as-token.manifest.json", "transaction.manifest", { ...manifest, leaseToken: L }, "reject", "forbidden_field");

  machine("transaction-committed.sequence.json", "transaction", [{ from: "open", to: "staged", event: "stage" }, { from: "staged", to: "checking", event: "recheck_dependencies" }, { from: "checking", to: "committed", event: "all_clean_placed" }]);
  machine("transaction-siblings.sequence.json", "transaction", [{ from: "open", to: "staged", event: "stage" }, { from: "staged", to: "checking", event: "recheck_dependencies" }, { from: "checking", to: "committed_with_siblings", event: "placed_as_siblings" }]);
  machine("transaction-stale.sequence.json", "transaction", [{ from: "open", to: "staged", event: "stage" }, { from: "staged", to: "checking", event: "recheck_dependencies" }, { from: "checking", to: "stale_inputs", event: "inputs_changed" }]);
  machine("transaction-unknown.sequence.json", "transaction", [{ from: "open", to: "staged", event: "stage" }, { from: "staged", to: "unknown", event: "lost_acknowledgment" }]);
  machine("transaction-retry-unknown.sequence.json", "transaction", [{ from: "open", to: "staged", event: "stage" }, { from: "staged", to: "unknown", event: "lost_acknowledgment" }, { from: "unknown", to: "checking", event: "recheck_dependencies" }], "reject");

  const vectors = [
    ["create, no server file, inputs clean", { path: "brief.md", mode: "create", baseEtag: null }, { present: false }, false],
    ["create, server file exists, inputs clean", { path: "brief.md", mode: "create", baseEtag: null }, { present: true, etag: "\"srv-1\"" }, false],
    ["replace, matching base ETag, inputs clean", { path: "brief.md", mode: "replace", baseEtag: "\"srv-1\"" }, { present: true, etag: "\"srv-1\"" }, false],
    ["replace, server changed under us", { path: "brief.md", mode: "replace", baseEtag: "\"srv-1\"" }, { present: true, etag: "\"srv-2\"" }, false],
    ["replace, server file deleted", { path: "brief.md", mode: "replace", baseEtag: "\"srv-1\"" }, { present: false }, false],
    ["create, input changed mid-task", { path: "brief.md", mode: "create", baseEtag: null }, { present: false }, true],
    ["replace with a clean base, input changed mid-task", { path: "brief.md", mode: "replace", baseEtag: "\"srv-1\"" }, { present: true, etag: "\"srv-1\"" }, true],
    ["write to an excluded name is refused", { path: ".hermes/state.db", mode: "replace", baseEtag: null }, { present: true, etag: "\"srv-1\"", excluded: true }, false],
    ["nested path create", { path: "reports/2026/brief.md", mode: "create", baseEtag: null }, { present: true, etag: "\"srv-1\"" }, false],
    ["no extension sibling", { path: "NOTES", mode: "create", baseEtag: null }, { present: true, etag: "\"srv-1\"" }, false],
  ].map(([name, output, server, inputChanged]) => ({ name, output, server, inputChanged, ...placementDecision(output, server, inputChanged) }));
  add("placement.vectors.json", "placement.vectors", { vectors });

  return {
    dir: "spec/workspace-transactions/v1",
    contract: {
      contract_id: "atum.workspace-transactions", version: 1, status: "frozen", row: "S1 C0 (one agent everywhere)",
      providers: ["DA SQL and the Drive broker (WS-5p): cloud_workspace_grants, cloud_workspace_tasks, the ws_* operations"],
      consumers: ["CX controller (WS-5a): WorkspaceSession", "Desktop device (WS-5a): WorkspaceCopies"],
      routes: { owner: { native_base: "/api/matrix/v1", operations: { "POST /cloud/workspaces": ["grant.request", "grant.response"] } },
        controller: { base: "/api/matrix/v1/cloud/controller", operations: { "POST /executors/{executorId}/files": WS_OPERATIONS } } },
      s1_rule: "Every hydrated input is a read dependency. If any input changed, outputs are placed as siblings, never overwrites. There is never a retry; unknown is terminal. Deletions and renames are proposed and reported, not applied.",
      sibling_naming: "\"<name> (T <yyyy-mm-dd> <task8>)<.ext>\", written if_not_exist",
      exclusions: "The engine's setAtumRootExclusions list (csync_exclude.cpp): .hermes/, .env*, keys and databases never hydrate and can never be written.",
      parameters: P,
      migrations: { reserved: { "0178": "WS-5p: cloud_workspace_grants, cloud_workspace_tasks, the ws_* SQL operations gated by the live lease" } },
      types: T,
      directions: {
        owner_to_platform: { description: "The owner's native client to DA. The owner is the introspected principal.", forbidden_fields: ["owner", "ownerPrincipal", "principal", "payer", "accessToken", "credential", "token", "leaseToken"] },
        platform_to_owner: { description: "DA to the owner's client.", forbidden_fields: ["accessToken", "credential", "token", "leaseToken"] },
        controller_to_platform: { description: "The controller to DA with its credential; DA derives owner and agent from the executor.", forbidden_fields: ["owner", "ownerPrincipal", "principal", "agentPrincipal", "payer", "accessToken", "credential", "token"] },
        platform_to_controller: { description: "DA and the Drive broker to the controller.", forbidden_fields: ["credential", "recoveryKey", "machineAuthKey"] },
        platform_to_client: { description: "DA's error envelope.", forbidden_fields: ["accessToken", "credential", "token", "leaseToken"] },
        controller_store: { description: "The transaction manifest the controller keeps and also writes under <ws>/.atum/tasks/.", forbidden_fields: ["leaseToken", "credential", "accessToken", "machineAuthKey"] },
        conformance: { description: "Typed placement vectors; not wire payloads.", forbidden_fields: [] },
      },
      messages: MESSAGES,
      invariants: INVARIANTS,
      state_machines: MACHINES,
    },
    fixtures: fx,
  };
}
