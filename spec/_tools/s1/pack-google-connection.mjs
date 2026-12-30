// atum.google-connection/1 — H-G account-level Google custody, token mint and
// one-way Main-agent latch. Every fixture is synthetic; no real credential.
import { arr, constant, enumOf, int, obj, oneOf, ref, str } from "./lib.mjs";
import { ID, T0 } from "./fixtures.mjs";

const PROFILE = "atum.google-connection/1";
const SCOPES = ["openid", "https://www.googleapis.com/auth/userinfo.email", "https://www.googleapis.com/auth/gmail.readonly",
  "https://www.googleapis.com/auth/gmail.send", "https://www.googleapis.com/auth/calendar.calendarlist.readonly",
  "https://www.googleapis.com/auth/calendar.events", "https://www.googleapis.com/auth/drive.readonly"];
const TOKEN = "ya29.SYNTHETIC_ACCESS_TOKEN_NOT_REAL_0123456789";

export function buildGoogleConnection() {
  const scopeArray = arr(enumOf(SCOPES), { min: SCOPES.length, max: SCOPES.length, unique: true });
  const approvedMain = arr(constant("main"), { min: 1, max: 1, unique: true });
  const disconnected = oneOf(
    obj({ profile: constant(PROFILE), revision: int(0, 9_007_199_254_740_991),
      state: constant("disconnected"), scopes: arr(enumOf(SCOPES), { max: 0 }), approvedAgents: approvedMain,
      latchState: constant("none"), modelPolicy: constant("none") }),
    obj({ profile: constant(PROFILE), revision: int(1, 9_007_199_254_740_991),
      state: constant("disconnected"), scopes: arr(enumOf(SCOPES), { max: 0 }), approvedAgents: approvedMain,
      latchState: constant("latched"), modelPolicy: constant("google_protected_only") }),
  );
  const ready = obj({ profile: constant(PROFILE), revision: int(1, 9_007_199_254_740_991), state: constant("ready"),
    scopes: scopeArray, approvedAgents: approvedMain, latchState: enumOf(["none", "latched"]),
    modelPolicy: constant("google_protected_only"), connectedAt: ref("timestamp_ms") });
  const attention = obj({ profile: constant(PROFILE), revision: int(1, 9_007_199_254_740_991), state: constant("attention"),
    scopes: scopeArray, approvedAgents: approvedMain, latchState: enumOf(["none", "latched"]),
    modelPolicy: constant("google_protected_only"), reason: enumOf(["revocation_unknown", "provider_unavailable"]) });

  const contract = {
    contract_id: "atum.google-connection", version: 1, status: "frozen",
    row: "H-G / CP-P4 account-level Google Web OAuth custody and Main-agent cloud parity",
    providers: ["Platform Shell callback and sealed custody", "DA enrollment/turn authority"],
    consumers: ["S-A controller Google broker", "S-B desktop", "mobile"],
    routes: {
      owner: {
        "POST /api/matrix/v1/google/connect": "google.connect.request -> google.connect.response",
        "GET /api/matrix/v1/google/status": "google.status.response",
        "POST /api/matrix/v1/google/disconnect": "google.disconnect.request -> google.disconnect.response",
        "POST /api/matrix/v1/agents/{agent}/google-token": "google.owner-token.request -> google.token.response",
        "POST /api/matrix/v1/agents/{agent}/google-latch": "google.latch.request -> google.latch.response",
      },
      browser: { "GET /api/matrix/v1/google/callback": "google.callback.result" },
      controller: { "POST /api/matrix/v1/cloud/controller/google-token": "google.controller-token.request -> google.token.response" },
    },
    parameters: { access_token_max_ms: 3_600_000, callback_max_ms: 600_000, approved_agent_roles: ["main"] },
    types: {
      uuid: str(undefined, undefined, "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"),
      timestamp_ms: int(0, 9_007_199_254_740_991),
      google_status: oneOf(disconnected, ready, attention),
      google_error: obj({ error: enumOf(["matrix_400", "matrix_403", "matrix_409", "matrix_503"]),
        details: obj({ reason: enumOf(["invalid", "not_connected", "not_eligible", "stale_revision", "provider_unavailable"]) }) }),
      custody_vector: obj({ location: enumOf(["database", "shell_memory", "controller_memory", "sandbox"]),
        refreshCredential: enumOf(["sealed_ciphertext", "plaintext_ephemeral", "absent"]),
        accessCredential: enumOf(["memory_only", "absent"]),
        durable: enumOf(["ciphertext_only", "none"]),
        maxTtlMs: int(0, 3_600_000) }),
    },
    directions: {
      owner_to_platform: { description: "Authenticated owner; owner and agent are derived from bearer and path.",
        forbidden_fields: ["owner", "ownerPrincipal", "agentPrincipal", "refreshToken", "accessToken", "clientSecret", "sealingKey", "code"] },
      platform_to_owner: { description: "Connection metadata only.",
        forbidden_fields: ["refreshToken", "accessToken", "clientSecret", "sealingKey", "ciphertext", "code"] },
      controller_to_platform: { description: "Current controller term; owner and agent are derived.",
        forbidden_fields: ["owner", "ownerPrincipal", "agentPrincipal", "refreshToken", "accessToken", "clientSecret", "sealingKey", "code"] },
      platform_to_token_consumer: { description: "The sole direction allowed to carry a short-lived Google access token.",
        forbidden_fields: ["refreshToken", "clientSecret", "sealingKey", "ciphertext", "authorizationCode"] },
      browser_result: { description: "No-store callback result; the authorization code never enters this JSON.",
        forbidden_fields: ["code", "refreshToken", "accessToken", "clientSecret", "sealingKey", "ciphertext"] },
      conformance: { description: "Synthetic custody/state vectors, never wire or storage.", forbidden_fields: [] },
    },
    messages: {
      "google.connect.request": { direction: "owner_to_platform", schema: obj({ profile: constant(PROFILE), requestId: ref("uuid"),
        returnTo: enumOf(["desktop", "mobile"]) }) },
      "google.connect.response": { direction: "platform_to_owner", schema: obj({ profile: constant(PROFILE),
        state: constant("authorization_required"), operationId: ref("uuid"),
        authorizeUrl: str(20, 4096, "https://accounts[.]google[.]com/o/oauth2/v2/auth[?][!-~]+"), expiresAt: ref("timestamp_ms") }) },
      "google.callback.result": { direction: "browser_result", schema: oneOf(
        obj({ profile: constant(PROFILE), state: constant("connected"), operationId: ref("uuid") }),
        obj({ profile: constant(PROFILE), state: constant("refused"), operationId: ref("uuid"),
          reason: enumOf(["invalid", "expired", "provider_refused", "provider_unavailable"]) }),
      ) },
      "google.status.response": { direction: "platform_to_owner", schema: ref("google_status") },
      "google.disconnect.request": { direction: "owner_to_platform", schema: obj({ profile: constant(PROFILE), requestId: ref("uuid"),
        expectedRevision: int(0, 9_007_199_254_740_991) }) },
      "google.disconnect.response": { direction: "platform_to_owner", schema: obj({ profile: constant(PROFILE),
        state: constant("revoking"), operationId: ref("uuid"), revision: int(1, 9_007_199_254_740_991) }) },
      "google.owner-token.request": { direction: "owner_to_platform", schema: obj({ profile: constant(PROFILE), requestId: ref("uuid") }) },
      "google.controller-token.request": { direction: "controller_to_platform", schema: obj({ profile: constant(PROFILE),
        operation: constant("mint"), requestId: ref("uuid"), executorId: ref("uuid"), leaseToken: ref("uuid"), invocationId: ref("uuid") }) },
      "google.token.response": { direction: "platform_to_token_consumer", schema: obj({ profile: constant(PROFILE), state: constant("active"),
        accessToken: str(20, 4096, "[A-Za-z0-9._-]+"), expiresAt: ref("timestamp_ms"), scopes: scopeArray,
        latchState: constant("latched"), modelPolicy: constant("google_protected_only") }) },
      "google.latch.request": { direction: "owner_to_platform", schema: obj({ profile: constant(PROFILE), requestId: ref("uuid") }) },
      "google.latch.response": { direction: "platform_to_owner", schema: obj({ profile: constant(PROFILE), state: constant("latched"),
        latchedAt: ref("timestamp_ms"), modelPolicy: constant("google_protected_only") }) },
      "google.error": { direction: "platform_to_owner", schema: ref("google_error") },
      "google.custody.vectors": { direction: "conformance", schema: obj({ vectors: arr(ref("custody_vector"), { min: 4, max: 4 }) }) },
    },
    invariants: [],
    state_machines: {
      connection: { states: ["disconnected", "pending", "ready", "revoking", "attention"], initial: ["disconnected"],
        terminal: [], transitions: [["disconnected", "pending", "connect"], ["pending", "ready", "callback"],
          ["pending", "disconnected", "refuse_or_expire"], ["ready", "revoking", "disconnect"],
          ["revoking", "disconnected", "revoke_confirmed"], ["revoking", "attention", "revoke_unknown"],
          ["attention", "revoking", "retry_disconnect"]] },
      latch: { states: ["none", "latched"], initial: ["none"], terminal: [],
        transitions: [["none", "latched", "first_token_or_desktop_report"], ["latched", "latched", "replay_or_disconnect"]] },
    },
  };

  const operation = "20a315b4-c6d7-4e8f-9a0b-1c2d3e4f5a60";
  const request = "20a315b4-c6d7-4e8f-9a0b-1c2d3e4f5a61";
  const expires = T0 + 600_000;
  const readyStatus = { profile: PROFILE, revision: 1, state: "ready", scopes: SCOPES,
    approvedAgents: ["main"], latchState: "latched", modelPolicy: "google_protected_only", connectedAt: T0 };
  const fixtures = {};
  const add = (file, message, value, expect = "accept", violation) => {
    fixtures[`fixtures/${file}`] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const machine = (file, name, steps, expect = "accept") => {
    fixtures[`fixtures/${file}`] = { machine: name,
      value: { steps: steps.map(([from, to, event]) => ({ from, to, event })) }, expect,
      ...(expect === "reject" ? { violation: "transition" } : {}) };
  };
  add("connect.request.json", "google.connect.request", { profile: PROFILE, requestId: request, returnTo: "desktop" });
  add("connect-names-owner.request.json", "google.connect.request", { profile: PROFILE, requestId: request,
    returnTo: "desktop", ownerPrincipal: ID.ownerPrincipal }, "reject", "forbidden_field");
  add("connect.response.json", "google.connect.response", { profile: PROFILE, state: "authorization_required", operationId: operation,
    authorizeUrl: "https://accounts.google.com/o/oauth2/v2/auth?client_id=synthetic&state=synthetic&code_challenge=synthetic", expiresAt: expires });
  add("callback-connected.result.json", "google.callback.result", { profile: PROFILE, state: "connected", operationId: operation });
  add("callback-refused.result.json", "google.callback.result", { profile: PROFILE, state: "refused", operationId: operation, reason: "provider_refused" });
  add("status-ready.response.json", "google.status.response", readyStatus);
  add("status-disconnected-latched.response.json", "google.status.response", { profile: PROFILE, revision: 2, state: "disconnected",
    scopes: [], approvedAgents: ["main"], latchState: "latched", modelPolicy: "google_protected_only" });
  add("status-ciphertext-leak.response.json", "google.status.response", { ...readyStatus, ciphertext: "SYNTHETIC" }, "reject", "forbidden_field");
  add("disconnect.request.json", "google.disconnect.request", { profile: PROFILE, requestId: request, expectedRevision: 1 });
  add("disconnect.response.json", "google.disconnect.response", { profile: PROFILE, state: "revoking", operationId: operation, revision: 2 });
  add("owner-token.request.json", "google.owner-token.request", { profile: PROFILE, requestId: request });
  add("controller-token.request.json", "google.controller-token.request", { profile: PROFILE, operation: "mint", requestId: request,
    executorId: ID.executor, leaseToken: ID.leaseToken, invocationId: ID.invocation });
  add("controller-token-names-agent.request.json", "google.controller-token.request", { profile: PROFILE, operation: "mint", requestId: request,
    executorId: ID.executor, leaseToken: ID.leaseToken, invocationId: ID.invocation, agentPrincipal: ID.agentPrincipal }, "reject", "forbidden_field");
  add("token.response.json", "google.token.response", { profile: PROFILE, state: "active", accessToken: TOKEN,
    expiresAt: T0 + 3_600_000, scopes: SCOPES, latchState: "latched", modelPolicy: "google_protected_only" });
  add("token-refresh-leak.response.json", "google.token.response", { profile: PROFILE, state: "active", accessToken: TOKEN,
    refreshToken: "SYNTHETIC_NOT_REAL", expiresAt: T0 + 3_600_000, scopes: SCOPES,
    latchState: "latched", modelPolicy: "google_protected_only" }, "reject", "forbidden_field");
  add("latch.request.json", "google.latch.request", { profile: PROFILE, requestId: request });
  add("latch.response.json", "google.latch.response", { profile: PROFILE, state: "latched", latchedAt: T0,
    modelPolicy: "google_protected_only" });
  add("not-eligible.error.json", "google.error", { error: "matrix_403", details: { reason: "not_eligible" } });
  add("custody.vectors.json", "google.custody.vectors", { vectors: [
    { location: "database", refreshCredential: "sealed_ciphertext", accessCredential: "absent", durable: "ciphertext_only", maxTtlMs: 0 },
    { location: "shell_memory", refreshCredential: "plaintext_ephemeral", accessCredential: "memory_only", durable: "none", maxTtlMs: 3_600_000 },
    { location: "controller_memory", refreshCredential: "absent", accessCredential: "memory_only", durable: "none", maxTtlMs: 3_600_000 },
    { location: "sandbox", refreshCredential: "absent", accessCredential: "absent", durable: "none", maxTtlMs: 0 },
  ] });
  machine("connection.sequence.json", "connection", [["disconnected", "pending", "connect"], ["pending", "ready", "callback"],
    ["ready", "revoking", "disconnect"], ["revoking", "disconnected", "revoke_confirmed"]]);
  machine("latch.sequence.json", "latch", [["none", "latched", "first_token_or_desktop_report"], ["latched", "latched", "replay_or_disconnect"]]);
  machine("latch-unlatch.sequence.json", "latch", [["none", "latched", "first_token_or_desktop_report"], ["latched", "none", "disconnect"]], "reject");

  return { dir: "spec/google-connection/v1", contract, fixtures, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.google-connection/1\`: account-level Google custody and Main cloud parity

- **Row:** ${c.row}. Authored on 2026-10-15.
- **Providers:** ${c.providers.join("; ")}.
- **Consumers:** ${c.consumers.join("; ")}.
- **Boundary:** contract and synthetic fixtures only. No OAuth client, secret, migration, callback, provider request, route activation or production data change is included.

## Authority and custody

The owner connects once through a Web OAuth client and PKCE in the system browser.
The Shell exchanges the code; the authorization code never enters a JSON message
or log. The refresh credential is durable only as ciphertext sealed with a
Shell-held key that never enters the database. The only plaintext refresh
credential exists ephemerally in Shell memory. A controller or desktop broker
receives at most a one-hour access token in memory; the sandbox receives neither.

Owner and agent identity are derived from the authenticated bearer, route and
current executor/invocation. Requests cannot name them. Controller token minting
requires the current live term and invocation. Disconnect remains \`revoking\`
until Google revocation is confirmed; an unknown result is \`attention\`, never
false success.

## Main-only launch and one-way latch

Until P-D12 is approved, the only eligible agent role is canonical Main. Every
other agent gets \`not_eligible\`; the contract contains no arbitrary allowlist
input. The first token mint or a desktop latch report moves \`none → latched\`.
Disconnect never clears it. A ready connection or durable latch means
\`google_protected_only\`; desktop/mobile must surface that managed-model and
tool consequence rather than silently preserving the ordinary picker.

The cloud grant amendment is \`atum.cloud-execution/1.8\`. It starts an eligible
turn on the protected route before any Google bytes are read, which protects the
first read and every subsequent model call without widening an H-M grant to an
arbitrary alias set.

## Writes and rollback

The connection contract does not authorize a Google side effect. Google writes
retain the existing two-turn rule: first return the exact draft, then execute
only in a later owner-started turn. Rollback turns off token mint/connect routes
and leaves the durable latch. The old local Desktop-client grant remains the
documented two-week fallback; deleting it is a later acceptance step.

Cloud ChatGPT subscription credentials are absent by design. Local ChatGPT is
unchanged.
`;
}
