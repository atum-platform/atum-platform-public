// atum.google-connection/2 — the truthful custody of the owner's Google account after 0290:
// the Shell keeps the sealed refresh token, and a turn's sandbox receives exactly one one-hour
// access token as `google_token.json` (0600) through the hydrate `credentials` header.
//
// 2 is a major version, not a minor one: /1's `google.custody.vectors` says the sandbox receives
// no access credential (true before full power, false since 0290), and no widening can make that
// row true. Every /1 route, message name, direction and state machine is kept; only the custody
// statement, the scope set and the sandbox fact are corrected, and the turn-file/hydrate facts
// are added. /1 stays byte-identical for consumers that validate it.
import { arr, constant, enumOf, int, obj, oneOf, ref, str } from "./lib.mjs";
import { ID, T0 } from "./fixtures.mjs";
import { buildGoogleConnection } from "./pack-google-connection.mjs";

const BASE_DIR = "spec/google-connection/v1";
const DOC = "atum.google-connection/2";
// The wire profile is unchanged: 0290 kept the frozen labels and changed only the scope set, so
// the Shell, the platform and the controller still speak /1. The document version is 2.
const PROFILE = "atum.google-connection/1";
const SCOPES = [
  "openid",
  "https://www.googleapis.com/auth/userinfo.email",
  "https://www.googleapis.com/auth/gmail.readonly",
  "https://www.googleapis.com/auth/gmail.send",
  "https://www.googleapis.com/auth/calendar.calendarlist.readonly",
  "https://www.googleapis.com/auth/calendar.events",
  "https://www.googleapis.com/auth/drive.readonly",
  "https://www.googleapis.com/auth/gmail.modify",
  "https://www.googleapis.com/auth/calendar",
  "https://www.googleapis.com/auth/drive",
  "https://www.googleapis.com/auth/contacts.readonly",
  "https://www.googleapis.com/auth/spreadsheets",
  "https://www.googleapis.com/auth/documents",
];
const TOKEN = "ya29.SYNTHETIC_ACCESS_TOKEN_NOT_REAL_0123456789";
const PLACEHOLDER = "atum-cloud-managed";
const TOKEN_URI = "https://oauth2.googleapis.com/token";
const TOKEN_FILE = "google_token.json";
const CLIENT_FILE = "google_client_secret.json";
const MAX_CREDENTIAL_BYTES = 16_384;
const ONE_HOUR_MS = 3_600_000;
const READY = T0 + 600_000;

export function buildGoogleConnection2({ base }) {
  const v1 = buildGoogleConnection();
  const basePin = base(BASE_DIR);
  const scopeSet = arr(ref("google_scope"), { min: SCOPES.length, max: SCOPES.length, unique: true });
  const approvedMain = arr(constant("main"), { min: 1, max: 1, unique: true });

  const disconnected = oneOf(
    obj({ profile: constant(PROFILE), revision: int(0, 9_007_199_254_740_991),
      state: constant("disconnected"), scopes: arr(ref("google_scope"), { max: 0 }), approvedAgents: approvedMain,
      latchState: constant("none"), modelPolicy: constant("none") }),
    obj({ profile: constant(PROFILE), revision: int(1, 9_007_199_254_740_991),
      state: constant("disconnected"), scopes: arr(ref("google_scope"), { max: 0 }), approvedAgents: approvedMain,
      latchState: constant("latched"), modelPolicy: constant("google_protected_only") }),
  );
  const ready = obj({ profile: constant(PROFILE), revision: int(1, 9_007_199_254_740_991), state: constant("ready"),
    scopes: scopeSet, approvedAgents: approvedMain, latchState: enumOf(["none", "latched"]),
    modelPolicy: constant("google_protected_only"), connectedAt: ref("timestamp_ms") });
  const attention = obj({ profile: constant(PROFILE), revision: int(1, 9_007_199_254_740_991), state: constant("attention"),
    scopes: scopeSet, approvedAgents: approvedMain, latchState: enumOf(["none", "latched"]),
    modelPolicy: constant("google_protected_only"), reason: enumOf(["revocation_unknown", "provider_unavailable"]) });

  const tokenFile = obj({
    type: constant("authorized_user"),
    token: str(20, 4096, "[A-Za-z0-9._-]+"),
    expiry: str(20, 20, "[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z"),
    refresh_token: constant(PLACEHOLDER),
    client_id: constant(PLACEHOLDER),
    client_secret: constant(PLACEHOLDER),
    token_uri: constant(TOKEN_URI),
  }, { scopes: arr(ref("google_scope"), { min: 1, max: SCOPES.length, unique: true }) });
  const clientFile = obj({ installed: obj({
    client_id: constant(PLACEHOLDER),
    client_secret: constant(PLACEHOLDER),
    auth_uri: constant("https://accounts.google.com/o/oauth2/auth"),
    token_uri: constant(TOKEN_URI),
    redirect_uris: arr(constant("http://localhost"), { min: 1, max: 1, unique: true }),
  }) });
  const hydrateCredentials = obj({
    [TOKEN_FILE]: ref("google_token_file"),
    [CLIENT_FILE]: ref("google_client_file"),
  });
  const turnCredential = obj({
    name: enumOf([TOKEN_FILE, CLIENT_FILE]),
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
  const wireNegative = oneOf(
    obj({ wire: constant("shell_token_response"), refreshToken: constant("absent"),
      clientSecret: constant("absent"), accessToken: constant("one_hour_bearer") }),
    obj({ wire: constant("controller_hydrate_header"), refreshToken: constant("absent"),
      clientSecret: constant("placeholder_only"), accessToken: constant("one_hour_bearer") }),
    obj({ wire: constant("home_export"), refreshToken: constant("absent"),
      clientSecret: constant("absent"), accessToken: constant("absent") }),
    obj({ wire: constant("model_context"), refreshToken: constant("absent"),
      clientSecret: constant("absent"), accessToken: constant("absent") }),
  );

  const contract = structuredClone(v1.contract);
  contract.version = 2;
  contract.base = {
    contract: "atum.google-connection/1", path: BASE_DIR, sha256: basePin.digest,
    rule: "major: every /1 route, message name, direction and state machine is kept. Fixtures are carried unchanged except those whose body embeds the scope set (status and token, their leak refusals) and the custody vector, which are regenerated for the 13-scope grant and the turn file; token-seven-scopes is added as a refusal. Because 0290 made /1's \"the sandbox receives neither\" false, 2 replaces the custody conformance vector with the turn-file truth. The wire profile stays atum.google-connection/1 because no message name, route or field set changed; only the scope bound widened",
  };
  contract.row = "H-G / CP-P4 account-level Google custody: the Shell-held refresh token, the 13-scope owner grant and the turn-scoped access-token file";
  contract.providers = [...v1.contract.providers, "Cloud controller turn-sandbox hydrate header"];
  contract.consumers = v1.contract.consumers;
  contract.parameters = {
    access_token_max_ms: ONE_HOUR_MS,
    callback_max_ms: 600_000,
    wire_profile: PROFILE,
    refresh_credential_scope: "owner",
    eligible_agent_scope: "owner_active_non_app",
    turn_credential_names: 2,
    turn_credential_max_bytes: MAX_CREDENTIAL_BYTES,
  };

  contract.types = {
    uuid: v1.contract.types.uuid,
    timestamp_ms: v1.contract.types.timestamp_ms,
    google_scope: enumOf(SCOPES),
    scope_set: scopeSet,
    google_status: oneOf(disconnected, ready, attention),
    google_error: v1.contract.types.google_error,
    google_token_file: tokenFile,
    google_client_file: clientFile,
    hydrate_credentials: hydrateCredentials,
    turn_credential_name: enumOf([TOKEN_FILE, CLIENT_FILE]),
    turn_credential: turnCredential,
    wire_negative: wireNegative,
    ready_scopes: obj({ count: constant(SCOPES.length), scopes: scopeSet }),
    custody_vector: oneOf(
      obj({ location: constant("database"), refreshCredential: constant("sealed_ciphertext"),
        accessCredential: constant("absent"), durable: constant("ciphertext_only"), maxTtlMs: constant(0) }),
      obj({ location: constant("shell_memory"), refreshCredential: constant("plaintext_ephemeral"),
        accessCredential: constant("memory_only"), durable: constant("none"), maxTtlMs: constant(ONE_HOUR_MS) }),
      obj({ location: constant("controller_memory"), refreshCredential: constant("absent"),
        accessCredential: constant("memory_only"), durable: constant("none"), maxTtlMs: constant(ONE_HOUR_MS) }),
      obj({ location: constant("turn_sandbox"), refreshCredential: constant("absent"),
        accessCredential: constant("turn_file_0600"), durable: constant("none"), maxTtlMs: constant(ONE_HOUR_MS) }),
    ),
  };

  contract.directions = {
    ...v1.contract.directions,
    controller_to_turn_sandbox: {
      description: "The hydrate header's credentials map, written at the root of the turn's ephemeral HERMES_HOME. The two allowed names; no owner, agent or durable secret.",
      forbidden_fields: ["owner", "ownerPrincipal", "agentPrincipal", "refreshToken", "sealingKey", "ciphertext", "code"],
    },
  };

  const scopeArray = scopeSet;
  contract.messages = {
    ...v1.contract.messages,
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
    "google.custody.vectors": { direction: "conformance", schema: obj({ vectors: arr(ref("custody_vector"), { min: 4, max: 4, unique: true }) }) },
    "google.hydrate.credentials": { direction: "controller_to_turn_sandbox", schema: ref("hydrate_credentials") },
    "google.turn-credential.vectors": { direction: "conformance", schema: obj({
      turnMaxMs: constant(ONE_HOUR_MS), maxLifetimeMs: int(1, ONE_HOUR_MS),
      credentials: arr(ref("turn_credential"), { min: 2, max: 2 }) }) },
    "google.wire-negative.vectors": { direction: "conformance", schema: obj({
      vectors: arr(ref("wire_negative"), { min: 4, max: 4 }) }) },
    "google.ready-scopes.vectors": { direction: "conformance", schema: ref("ready_scopes") },
  };
  contract.invariants = [{
    id: "turn_credential.within_turn", message: "google.turn-credential.vectors", op: "le",
    left: "maxLifetimeMs", right: ["turnMaxMs"], required: true,
  }];
  contract.state_machines = structuredClone(v1.contract.state_machines);

  const fixtures = { ...v1.fixtures };
  const add = (file, message, value, expect = "accept", violation) => {
    const path = `fixtures/${file}`;
    if (path in fixtures) delete fixtures[path];
    fixtures[path] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const operation = "20a315b4-c6d7-4e8f-9a0b-1c2d3e4f5a60";
  const request = "20a315b4-c6d7-4e8f-9a0b-1c2d3e4f5a61";
  const expires = T0 + 600_000;
  const readyStatus = { profile: PROFILE, revision: 1, state: "ready", scopes: SCOPES,
    approvedAgents: ["main"], latchState: "latched", modelPolicy: "google_protected_only", connectedAt: T0 };

  add("status-ready.response.json", "google.status.response", readyStatus);
  add("status-disconnected-latched.response.json", "google.status.response", { profile: PROFILE, revision: 2, state: "disconnected",
    scopes: [], approvedAgents: ["main"], latchState: "latched", modelPolicy: "google_protected_only" });
  add("status-ciphertext-leak.response.json", "google.status.response", { ...readyStatus, ciphertext: "SYNTHETIC" }, "reject", "forbidden_field");
  add("token.response.json", "google.token.response", { profile: PROFILE, state: "active", accessToken: TOKEN,
    expiresAt: T0 + ONE_HOUR_MS, scopes: SCOPES, latchState: "latched", modelPolicy: "google_protected_only" });
  add("token-refresh-leak.response.json", "google.token.response", { profile: PROFILE, state: "active", accessToken: TOKEN,
    refreshToken: "SYNTHETIC_NOT_REAL", expiresAt: T0 + ONE_HOUR_MS, scopes: SCOPES,
    latchState: "latched", modelPolicy: "google_protected_only" }, "reject", "forbidden_field");
  add("token-seven-scopes.response.json", "google.token.response", { profile: PROFILE, state: "active", accessToken: TOKEN,
    expiresAt: T0 + ONE_HOUR_MS, scopes: SCOPES.slice(0, 7), latchState: "latched",
    modelPolicy: "google_protected_only" }, "reject", "bound");
  add("custody.vectors.json", "google.custody.vectors", { vectors: [
    { location: "database", refreshCredential: "sealed_ciphertext", accessCredential: "absent", durable: "ciphertext_only", maxTtlMs: 0 },
    { location: "shell_memory", refreshCredential: "plaintext_ephemeral", accessCredential: "memory_only", durable: "none", maxTtlMs: ONE_HOUR_MS },
    { location: "controller_memory", refreshCredential: "absent", accessCredential: "memory_only", durable: "none", maxTtlMs: ONE_HOUR_MS },
    { location: "turn_sandbox", refreshCredential: "absent", accessCredential: "turn_file_0600", durable: "none", maxTtlMs: ONE_HOUR_MS },
  ] });
  add("custody-sandbox-refresh.vectors.json", "google.custody.vectors", { vectors: [
    { location: "database", refreshCredential: "sealed_ciphertext", accessCredential: "absent", durable: "ciphertext_only", maxTtlMs: 0 },
    { location: "shell_memory", refreshCredential: "plaintext_ephemeral", accessCredential: "memory_only", durable: "none", maxTtlMs: ONE_HOUR_MS },
    { location: "controller_memory", refreshCredential: "absent", accessCredential: "memory_only", durable: "none", maxTtlMs: ONE_HOUR_MS },
    { location: "turn_sandbox", refreshCredential: "plaintext_ephemeral", accessCredential: "turn_file_0600", durable: "none", maxTtlMs: ONE_HOUR_MS },
  ] }, "reject", "variant");

  const tokenJson = {
    type: "authorized_user", token: TOKEN, expiry: "2026-10-04T09:00:00Z",
    refresh_token: PLACEHOLDER, client_id: PLACEHOLDER, client_secret: PLACEHOLDER,
    token_uri: TOKEN_URI, scopes: SCOPES,
  };
  const clientJson = { installed: {
    client_id: PLACEHOLDER, client_secret: PLACEHOLDER,
    auth_uri: "https://accounts.google.com/o/oauth2/auth", token_uri: TOKEN_URI,
    redirect_uris: ["http://localhost"],
  } };
  add("hydrate-credentials.response.json", "google.hydrate.credentials", {
    [TOKEN_FILE]: tokenJson, [CLIENT_FILE]: clientJson,
  });
  add("hydrate-credentials-extra-name.response.json", "google.hydrate.credentials", {
    [TOKEN_FILE]: tokenJson, [CLIENT_FILE]: clientJson, "auth.json": { token: TOKEN },
  }, "reject", "unknown_field");
  add("hydrate-credentials-missing-client.response.json", "google.hydrate.credentials", {
    [TOKEN_FILE]: tokenJson,
  }, "reject", "missing");
  add("hydrate-credentials-refresh-leak.response.json", "google.hydrate.credentials", {
    [TOKEN_FILE]: { ...tokenJson, refresh_token: "1//SYNTHETIC_NOT_THE_PLACEHOLDER" },
    [CLIENT_FILE]: clientJson,
  }, "reject", "const");
  add("turn-credential.vectors.json", "google.turn-credential.vectors", {
    turnMaxMs: ONE_HOUR_MS, maxLifetimeMs: ONE_HOUR_MS,
    credentials: [
      { name: TOKEN_FILE, contents: "access_token_plus_placeholders", path: "hermes_home_root", mode: 384,
        maxBytes: MAX_CREDENTIAL_BYTES, lifetimeMs: ONE_HOUR_MS, durable: "none", inHomeFiles: false,
        inArchiveFiles: false, inExport: false, modelContext: "absent", fileToolRead: "denied",
        toolOutput: "redacted", answer: "redacted" },
      { name: CLIENT_FILE, contents: "placeholders_only", path: "hermes_home_root", mode: 384,
        maxBytes: MAX_CREDENTIAL_BYTES, lifetimeMs: ONE_HOUR_MS, durable: "none", inHomeFiles: false,
        inArchiveFiles: false, inExport: false, modelContext: "absent", fileToolRead: "denied",
        toolOutput: "redacted", answer: "redacted" },
    ],
  });
  add("turn-credential-in-home.vectors.json", "google.turn-credential.vectors", {
    turnMaxMs: ONE_HOUR_MS, maxLifetimeMs: ONE_HOUR_MS,
    credentials: [
      { name: TOKEN_FILE, contents: "access_token_plus_placeholders", path: "hermes_home_root", mode: 384,
        maxBytes: MAX_CREDENTIAL_BYTES, lifetimeMs: ONE_HOUR_MS, durable: "none", inHomeFiles: true,
        inArchiveFiles: false, inExport: false, modelContext: "absent", fileToolRead: "denied",
        toolOutput: "redacted", answer: "redacted" },
      { name: CLIENT_FILE, contents: "placeholders_only", path: "hermes_home_root", mode: 384,
        maxBytes: MAX_CREDENTIAL_BYTES, lifetimeMs: ONE_HOUR_MS, durable: "none", inHomeFiles: false,
        inArchiveFiles: false, inExport: false, modelContext: "absent", fileToolRead: "denied",
        toolOutput: "redacted", answer: "redacted" },
    ],
  }, "reject", "const");
  add("turn-credential-readable.vectors.json", "google.turn-credential.vectors", {
    turnMaxMs: ONE_HOUR_MS, maxLifetimeMs: ONE_HOUR_MS,
    credentials: [
      { name: TOKEN_FILE, contents: "access_token_plus_placeholders", path: "hermes_home_root", mode: 384,
        maxBytes: MAX_CREDENTIAL_BYTES, lifetimeMs: ONE_HOUR_MS, durable: "none", inHomeFiles: false,
        inArchiveFiles: false, inExport: false, modelContext: "absent", fileToolRead: "allowed",
        toolOutput: "redacted", answer: "redacted" },
      { name: CLIENT_FILE, contents: "placeholders_only", path: "hermes_home_root", mode: 384,
        maxBytes: MAX_CREDENTIAL_BYTES, lifetimeMs: ONE_HOUR_MS, durable: "none", inHomeFiles: false,
        inArchiveFiles: false, inExport: false, modelContext: "absent", fileToolRead: "denied",
        toolOutput: "redacted", answer: "redacted" },
    ],
  }, "reject", "const");
  add("turn-credential-extra-name.vectors.json", "google.turn-credential.vectors", {
    turnMaxMs: ONE_HOUR_MS, maxLifetimeMs: ONE_HOUR_MS,
    credentials: [
      { name: "auth.json", contents: "placeholders_only", path: "hermes_home_root", mode: 384,
        maxBytes: MAX_CREDENTIAL_BYTES, lifetimeMs: ONE_HOUR_MS, durable: "none", inHomeFiles: false,
        inArchiveFiles: false, inExport: false, modelContext: "absent", fileToolRead: "denied",
        toolOutput: "redacted", answer: "redacted" },
      { name: CLIENT_FILE, contents: "placeholders_only", path: "hermes_home_root", mode: 384,
        maxBytes: MAX_CREDENTIAL_BYTES, lifetimeMs: ONE_HOUR_MS, durable: "none", inHomeFiles: false,
        inArchiveFiles: false, inExport: false, modelContext: "absent", fileToolRead: "denied",
        toolOutput: "redacted", answer: "redacted" },
    ],
  }, "reject", "enum");
  add("turn-credential-long-lived.vectors.json", "google.turn-credential.vectors", {
    turnMaxMs: ONE_HOUR_MS, maxLifetimeMs: ONE_HOUR_MS,
    credentials: [
      { name: TOKEN_FILE, contents: "access_token_plus_placeholders", path: "hermes_home_root", mode: 384,
        maxBytes: MAX_CREDENTIAL_BYTES, lifetimeMs: ONE_HOUR_MS + 1, durable: "none", inHomeFiles: false,
        inArchiveFiles: false, inExport: false, modelContext: "absent", fileToolRead: "denied",
        toolOutput: "redacted", answer: "redacted" },
      { name: CLIENT_FILE, contents: "placeholders_only", path: "hermes_home_root", mode: 384,
        maxBytes: MAX_CREDENTIAL_BYTES, lifetimeMs: ONE_HOUR_MS, durable: "none", inHomeFiles: false,
        inArchiveFiles: false, inExport: false, modelContext: "absent", fileToolRead: "denied",
        toolOutput: "redacted", answer: "redacted" },
    ],
  }, "reject", "bound");

  add("wire-negative.vectors.json", "google.wire-negative.vectors", { vectors: [
    { wire: "shell_token_response", refreshToken: "absent", clientSecret: "absent", accessToken: "one_hour_bearer" },
    { wire: "controller_hydrate_header", refreshToken: "absent", clientSecret: "placeholder_only", accessToken: "one_hour_bearer" },
    { wire: "home_export", refreshToken: "absent", clientSecret: "absent", accessToken: "absent" },
    { wire: "model_context", refreshToken: "absent", clientSecret: "absent", accessToken: "absent" },
  ] });
  add("wire-negative-refresh-leak.json", "google.wire-negative.vectors", { vectors: [
    { wire: "shell_token_response", refreshToken: "present", clientSecret: "absent", accessToken: "one_hour_bearer" },
    { wire: "controller_hydrate_header", refreshToken: "absent", clientSecret: "placeholder_only", accessToken: "one_hour_bearer" },
    { wire: "home_export", refreshToken: "absent", clientSecret: "absent", accessToken: "absent" },
    { wire: "model_context", refreshToken: "absent", clientSecret: "absent", accessToken: "absent" },
  ] }, "reject", "variant");
  add("wire-negative-export-access.json", "google.wire-negative.vectors", { vectors: [
    { wire: "shell_token_response", refreshToken: "absent", clientSecret: "absent", accessToken: "one_hour_bearer" },
    { wire: "controller_hydrate_header", refreshToken: "absent", clientSecret: "placeholder_only", accessToken: "one_hour_bearer" },
    { wire: "home_export", refreshToken: "absent", clientSecret: "absent", accessToken: "one_hour_bearer" },
    { wire: "model_context", refreshToken: "absent", clientSecret: "absent", accessToken: "absent" },
  ] }, "reject", "variant");
  add("ready-scopes.vectors.json", "google.ready-scopes.vectors", { count: SCOPES.length, scopes: SCOPES });
  add("ready-scopes-seven.vectors.json", "google.ready-scopes.vectors", { count: SCOPES.length, scopes: SCOPES.slice(0, 7) },
    "reject", "bound");
  add("connect.request.json", "google.connect.request", { profile: PROFILE, requestId: request, returnTo: "desktop" });
  add("connect-names-owner.request.json", "google.connect.request", { profile: PROFILE, requestId: request,
    returnTo: "desktop", ownerPrincipal: ID.ownerPrincipal }, "reject", "forbidden_field");
  add("connect.response.json", "google.connect.response", { profile: PROFILE, state: "authorization_required", operationId: operation,
    authorizeUrl: "https://accounts.google.com/o/oauth2/v2/auth?client_id=synthetic&state=synthetic&code_challenge=synthetic", expiresAt: expires });
  add("callback-connected.result.json", "google.callback.result", { profile: PROFILE, state: "connected", operationId: operation });
  add("callback-refused.result.json", "google.callback.result", { profile: PROFILE, state: "refused", operationId: operation, reason: "provider_refused" });
  add("disconnect.request.json", "google.disconnect.request", { profile: PROFILE, requestId: request, expectedRevision: 1 });
  add("disconnect.response.json", "google.disconnect.response", { profile: PROFILE, state: "revoking", operationId: operation, revision: 2 });
  add("owner-token.request.json", "google.owner-token.request", { profile: PROFILE, requestId: request });
  add("controller-token.request.json", "google.controller-token.request", { profile: PROFILE, operation: "mint", requestId: request,
    executorId: ID.executor, leaseToken: ID.leaseToken, invocationId: ID.invocation });
  add("controller-token-names-agent.request.json", "google.controller-token.request", { profile: PROFILE, operation: "mint", requestId: request,
    executorId: ID.executor, leaseToken: ID.leaseToken, invocationId: ID.invocation, agentPrincipal: ID.agentPrincipal }, "reject", "forbidden_field");
  add("latch.request.json", "google.latch.request", { profile: PROFILE, requestId: request });
  add("latch.response.json", "google.latch.response", { profile: PROFILE, state: "latched", latchedAt: T0,
    modelPolicy: "google_protected_only" });
  add("not-eligible.error.json", "google.error", { error: "matrix_403", details: { reason: "not_eligible" } });

  return { dir: "spec/google-connection/v2", contract, fixtures, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.google-connection/2\`: the turn-scoped Google access-token file

- **Row:** ${c.row}. Authored on 2026-10-21.
- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. /1 is frozen and unchanged.
- **Wire profile:** \`${c.parameters.wire_profile}\`. The document is version 2; the messages the Shell, platform and controller exchange still identify as /1.
- **Providers:** ${c.providers.join("; ")}.
- **Consumers:** ${c.consumers.join("; ")}.
- **Boundary:** contract and synthetic fixtures only. No OAuth client, secret, migration, route, controller, sandbox or production data change is included.
- **Status:** unmerged 2 candidate; frozen when merged, and never edited after.
- **Checked by** \`pnpm verify:s1-contracts\`.

## Why 2

\`atum.google-connection/1\` says "the sandbox receives neither" the refresh nor the access
token (README, Authority and custody) and its \`google.custody.vectors\` accepts a \`sandbox\` row
with \`accessCredential: absent\`. That was true before full power. Since migration 0290 the
controller writes the turn's access token into the turn's ephemeral \`HERMES_HOME\` as
\`google_token.json\`; the file is real and the /1 statement is not.

2 is the truthful statement. It is a major version because the custody row is not a shape a
minor version can widen: /1's row is false, not narrow. Every /1 route, message name, direction
and state machine is kept. The scope set is corrected from 7 to the 13 that 0290 holds, and the
custody conformance set is replaced. /1 stays on disk byte-identical for consumers that validate
it; a consumer that validates /2 gets the current truth.

## The two classes

| Class | Value | Where it lives | Lifetime |
| --- | --- | --- | --- |
| Refresh credential | the owner's Google refresh token | sealed ciphertext in \`atum_private.google_connections\`; plaintext only in Shell memory during an exchange | until disconnect or revocation |
| Access capability | a one-hour Google access token | Shell memory, then controller memory, then the turn's \`google_token.json\` (0600) | at most one hour, and never past the turn |

The refresh credential never enters the controller, the database in clear, the sandbox, a home,
a log or a backup. The controller asks the Shell to mint; the Shell opens the sealed refresh
token, exchanges it, and returns only the access token. A provider response that contains a
refresh token is refused (\`apps/shell/src/lib/google-connection-authority.ts\`, the mint's
\`body.refresh_token !== undefined\` check).

## The turn credential

The hydrate archive has one JSON header line, the home's \`files\`, and, beside them, a
\`credentials\` map. The map's allowed names are exactly two:

| Name | Contents | Notes |
| --- | --- | --- |
| \`google_token.json\` | \`token\` (one-hour access token), \`expiry\`, \`scopes\`, and the literal placeholder \`atum-cloud-managed\` at \`refresh_token\`, \`client_id\` and \`client_secret\`; \`type: authorized_user\`, \`token_uri\` | written at the root of \`HERMES_HOME\`, mode 0600 (permission bits 384), at most ${c.parameters.turn_credential_max_bytes} bytes |
| \`google_client_secret.json\` | \`installed\` with the same placeholder and the localhost redirect | the reader the skill's scripts require; it holds no secret |

The placeholders are constants, not credentials: \`atum-cloud-managed\` grants nothing and is
recognised by the Hermes reader as "Atum renews this at the next turn". The real client secret
lives in the Shell's environment and never enters the sandbox.

A turn credential is **never** in a home's file list, never among the hydrate archive's
\`files\`, and never in a persisted archive, an export or a backup. It rides the archive's
separate \`credentials\` header; the home manifest denies both names (\`hydrationDecision\`),
the hydrate helper writes each once at the root with mode 0600 and returns a count, and an
export that carries either name is refused. A credential exists only in the turn's tmpfs and
dies with the sandbox.

The controller never places a credential in the system prompt, a tool schema, a model endpoint
configuration or any other model context; the endpoint gets the opaque model grant, which is a
different capability. The agent's own file tools refuse \`google_token.json\`, and a
credential-shaped value in tool output or the final answer is redacted. Those two guards are the
companion app lane of the same slice; until they land, the pack states the requirement the turn
must meet, not a claim that the current image already meets it.

## The grant and its scope

The connection is **owner-scoped**, per 0290: every active, non-app agent of the account may
mint. The account grant holds exactly these thirteen scopes, in this order:

${SCOPES.map((scope, index) => `${index + 1}. \`${scope}\``).join("\n")}

The first seven are 0241's set; the remaining six are what Hermes' \`google-workspace\` skill
asks for. \`atum_private.google_scopes_valid\` compares the array exactly, so a connection holding
any other set is refused. The token response carries the same ordered array. A \`ready\`
connection therefore always has thirteen scopes; \`google.ready-scopes.vectors\` pins that count.

\`approvedAgents: ["main"]\`, \`latchState\` and \`modelPolicy: google_protected_only\` remain in the
status and token messages because they belong to /1 and consumers validate them. Per 0290 they
are compatibility labels, not a route restriction or an eligibility rule.

## Negative space

\`google.wire-negative.vectors\` states, per channel, what a credential may be:

| Channel | Refresh token | Client secret | Access token |
| --- | --- | --- | --- |
| Shell token response | absent | absent | one-hour bearer |
| Controller hydrate header | absent | placeholder only | one-hour bearer |
| Home export | absent | absent | absent |
| Model context | absent | absent | absent |

A fixture that puts a refresh token on any wire, or an access token in an export or model
context, is rejected. The database row's sealed ciphertext is the only place a refresh credential
is durable, and \`google.custody.vectors\` says so row by row.

## Conformance

Every \`accept\` fixture is a valid message or vector and every \`reject\` fixture names the
violation category its \`contract.json\` entry records. The checkers prove the pack is
self-consistent; a provider or consumer proves the wire in its own tests. \`packages/protocol\`
mirrors the message and vector shapes.
`;
}
