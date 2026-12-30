// atum.provider-connections/1 — account-wide subscription provider connections (R1: OpenCode Go).
// The owner connects once; every agent on the account may then select a subscription model. The
// platform holds the provider key as Shell-sealed ciphertext, the renderer and every sandbox never
// see it, revoke is immediate, and a failed subscription never falls back to Atum billing.
import { arr, bool, constant, enumOf, int, obj, oneOf, ref, str } from "./lib.mjs";

const HOST = "atum.provider-connections/1";
const UPSTREAM = "https://opencode.ai/zen/go/v1";
const MAX_REQUEST_BYTES = 400_000;
const MAX_KEY_BYTES = 512;
const REQUEST_TIMEOUT_MS = 120_000;
const MAX_OUTPUT_TOKENS = 16_384;

export function buildProviderConnections() {
  const contract = {
    contract_id: "atum.provider-connections", version: 1, status: "frozen",
    row: "Owner 2026-10-27 account-wide subscriptions, R1: OpenCode Go custody, model offer and subscription edge",
    providers: [
      "Platform Shell POST /api/matrix/v1/provider-connections/connect (sealed custody)",
      "Platform Shell POST /api/provider-connections/opencode-go/v1/chat/completions (subscription edge)",
      "atum.provider_connection_connect/status/revoke/resolve/erase (migration 0335, service_role only)",
    ],
    consumers: ["desktop Settings and model picker", "cloud controller and sandbox", "model-choice/1.4", "cloud-execution/1.13"],
    parameters: {
      upstream: UPSTREAM, max_request_bytes: MAX_REQUEST_BYTES, max_key_bytes: MAX_KEY_BYTES,
      request_timeout_ms: REQUEST_TIMEOUT_MS, max_output_tokens: MAX_OUTPUT_TOKENS, protons: 0,
    },
    types: {
      uuid: str(undefined, undefined, "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"),
      timestamp_ms: int(0, 9007199254740991),
      provider: enumOf(["opencode_go"]),
      model_id: str(1, 200, "^[A-Za-z0-9][A-Za-z0-9._/-]*$"),
      effort: enumOf(["low", "medium", "high"]),
      connection_state: enumOf(["disconnected", "connected"]),
      model_policy: enumOf(["none", "subscription"]),
      model_descriptor: obj({
        id: ref("model_id"),
        displayName: str(1, 120),
        efforts: arr(ref("effort"), { min: 0, max: 3, unique: true }),
        defaultEffort: ref("effort"),
        contextBudget: int(1, 2_000_000),
        outputBudget: int(1, 2_000_000),
      }),
      connection: obj({
        provider: ref("provider"),
        state: ref("connection_state"),
        revision: int(0, 9007199254740991),
        models: arr(ref("model_descriptor"), { min: 0, max: 64, unique: true }),
        modelPolicy: ref("model_policy"),
      }, { connectedAt: ref("timestamp_ms"), keyVersion: int(1, 2_147_483_647) }),
      connection_status: obj({
        profile: constant(HOST),
        revision: int(0, 9007199254740991),
        connections: arr(ref("connection"), { min: 1, max: 1 }),
      }),
      credential: obj({
        kind: constant("api_key"),
        value: str(1, MAX_KEY_BYTES, "^[^\\u0000-\\u001f\\u007f]+$"),
      }),
      connect_request: obj({
        profile: constant(HOST), requestId: ref("uuid"), provider: ref("provider"),
        credential: ref("credential"),
      }),
      disconnect_request: obj({
        profile: constant(HOST), requestId: ref("uuid"), provider: ref("provider"),
        expectedRevision: int(0, 9007199254740991),
      }),
      chat_message: obj({
        role: enumOf(["system", "user", "assistant", "tool"]),
        content: str(0, 200_000),
      }),
      chat_request: obj({
        model: ref("model_id"),
        messages: arr(ref("chat_message"), { min: 1, max: 64 }),
        stream: constant(false),
      }, {
        max_tokens: int(1, MAX_OUTPUT_TOKENS), stop: oneOf(str(0, 200), arr(str(0, 200), { max: 4 })),
      }),
      chat_response: obj({
        id: str(1, 200), object: constant("chat.completion"), created: int(0, 9007199254740991),
        model: ref("model_id"),
        choices: arr(obj({ index: int(0, 64), finish_reason: str(1, 40),
          message: obj({ role: constant("assistant"), content: str(0, 400_000) }) }), { min: 1, max: 16 }),
        usage: obj({ prompt_tokens: int(0, 9007199254740991), completion_tokens: int(0, 9007199254740991),
          total_tokens: int(0, 9007199254740991) }),
      }),
      custody_vector: obj({
        material: enumOf(["provider_key", "connection_ciphertext", "turn_grant_token", "model_choice"]),
        atRest: constant("shell_sealed_or_digest"),
        renderer: constant("absent"),
        sandbox: constant("absent"),
        logs: constant("absent"),
        errors: constant("absent"),
        controller: enumOf(["absent", "opaque_turn_token"]),
        protons: int(0, 0),
        fallback: constant("none"),
      }),
    },
    directions: {
      owner_credential_to_platform: {
        description: "The authenticated owner submits a provider key once, over TLS. The server derives the owner; only the Shell seals it, and SQL never sees plaintext.",
        forbidden_fields: ["owner", "principal", "agent", "ciphertext", "keyVersion", "secretRef"],
      },
      platform_to_owner: {
        description: "Sanitized connection status and model offer for the authenticated owner; the stored key is never returned.",
        forbidden_fields: ["*secret*", "*token*", "*api_key*", "*authorization*", "*password*", "*ciphertext*", "baseUrl", "endpoint", "url"],
      },
      capability_to_platform: {
        description: "A turn-scoped opaque grant token and an OpenAI-compatible chat body from the sandbox. No provider key, URL or account identity may appear.",
        forbidden_fields: ["*secret*", "*token*", "*api_key*", "*authorization*", "*password*", "*ciphertext*", "provider", "baseUrl", "endpoint", "url", "owner", "principal"],
      },
      platform_to_capability: {
        description: "A projected OpenAI-compatible response. The provider key, the connection ciphertext and any upstream error body stay server-side.",
        forbidden_fields: ["*secret*", "*api_key*", "*authorization*", "*password*", "*ciphertext*", "baseUrl", "endpoint", "url"],
      },
      conformance: {
        description: "Custody vectors; never wire or storage.",
        forbidden_fields: [],
      },
    },
    messages: {
      "connection.connect.request": { direction: "owner_credential_to_platform", schema: ref("connect_request") },
      "connection.disconnect.request": { direction: "owner_credential_to_platform", schema: ref("disconnect_request") },
      "connection.status.response": { direction: "platform_to_owner", schema: ref("connection_status") },
      "subscription.chat.request": { direction: "capability_to_platform", schema: ref("chat_request") },
      "subscription.chat.response": { direction: "platform_to_capability", schema: ref("chat_response") },
      "provider-connections.custody.vectors": { direction: "conformance",
        schema: obj({ vectors: arr(ref("custody_vector"), { min: 4, max: 4, unique: true }) }) },
    },
    routes: {
      owner: {
        "GET /api/matrix/v1/provider-connections": "connection.status.response",
        "POST /api/matrix/v1/provider-connections/connect": "connection.connect.request -> connection.status.response",
        "POST /api/matrix/v1/provider-connections/disconnect": "connection.disconnect.request -> connection.status.response",
      },
      capability: {
        "POST /api/provider-connections/opencode-go/v1/chat/completions": "subscription.chat.request -> subscription.chat.response",
      },
    },
    invariants: [],
    state_machines: {
      connection: {
        states: ["disconnected", "connected"], initial: ["disconnected"], terminal: [],
        transitions: [
          ["disconnected", "connected", "connect"],
          ["connected", "connected", "replace_key"],
          ["connected", "disconnected", "revoke"],
          ["disconnected", "disconnected", "revoke_refused"],
        ],
      },
    },
  };

  const models = [
    ["glm-5.2", "GLM-5.2", ["low", "medium", "high"]],
    ["glm-5.1", "GLM-5.1", []],
    ["glm-5", "GLM-5", []],
    ["kimi-k3", "Kimi K3", []],
    ["kimi-k2.7-code", "Kimi K2.7 Code", ["low", "medium", "high"]],
    ["kimi-k2.6", "Kimi K2.6", ["low", "medium", "high"]],
    ["kimi-k2.5", "Kimi K2.5", ["low", "medium", "high"]],
    ["mimo-v2.5-pro", "MiMo v2.5 Pro", []],
    ["mimo-v2.5", "MiMo v2.5", []],
    ["mimo-v2-pro", "MiMo v2 Pro", []],
    ["mimo-v2-omni", "MiMo v2 Omni", []],
    ["deepseek-v4-pro", "DeepSeek V4 Pro", ["low", "medium", "high"]],
    ["deepseek-v4-flash", "DeepSeek V4 Flash", ["low", "medium", "high"]],
  ];
  const descriptors = models.map(([id, displayName, efforts]) => ({
    id, displayName, efforts, defaultEffort: "medium", contextBudget: 131_072, outputBudget: MAX_OUTPUT_TOKENS,
  }));

  const fixtures = {};
  const add = (file, message, value, expect = "accept", violation) => {
    fixtures[`fixtures/${file}`] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const status = (state, revision) => ({
    profile: HOST, revision,
    connections: [{ provider: "opencode_go", state, revision, models: descriptors,
      modelPolicy: state === "connected" ? "subscription" : "none",
      ...(state === "connected" ? { connectedAt: 1_793_148_000_000, keyVersion: 1 } : {}) }],
  });
  const requestId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  add("connect.request.json", "connection.connect.request", {
    profile: HOST, requestId, provider: "opencode_go",
    credential: { kind: "api_key", value: "synthetic-opencode-go-key" },
  });
  add("connect-owner.request.json", "connection.connect.request", {
    profile: HOST, requestId, provider: "opencode_go", owner: "11111111-1111-4111-8111-111111111111",
    credential: { kind: "api_key", value: "synthetic-opencode-go-key" },
  }, "reject", "forbidden_field");
  add("connect-ciphertext.request.json", "connection.connect.request", {
    profile: HOST, requestId, provider: "opencode_go",
    ciphertext: "v1.synthetic", credential: { kind: "api_key", value: "synthetic-opencode-go-key" },
  }, "reject", "forbidden_field");
  add("connect-missing-key.request.json", "connection.connect.request", {
    profile: HOST, requestId, provider: "opencode_go",
  }, "reject", "missing");
  add("connect-long-key.request.json", "connection.connect.request", {
    profile: HOST, requestId, provider: "opencode_go",
    credential: { kind: "api_key", value: "k".repeat(MAX_KEY_BYTES + 1) },
  }, "reject", "bound");
  add("connect-unknown-provider.request.json", "connection.connect.request", {
    profile: HOST, requestId, provider: "chatgpt_plan",
    credential: { kind: "api_key", value: "synthetic-opencode-go-key" },
  }, "reject", "enum");
  add("disconnect.request.json", "connection.disconnect.request", {
    profile: HOST, requestId, provider: "opencode_go", expectedRevision: 1,
  });
  add("disconnect-negative.request.json", "connection.disconnect.request", {
    profile: HOST, requestId, provider: "opencode_go", expectedRevision: -1,
  }, "reject", "bound");
  add("status-disconnected.response.json", "connection.status.response", status("disconnected", 0));
  add("status-connected.response.json", "connection.status.response", status("connected", 1));
  add("status-secret.response.json", "connection.status.response",
    { ...status("connected", 1), secretCiphertext: "v1.synthetic" }, "reject", "forbidden_field");
  add("chat.request.json", "subscription.chat.request", {
    model: "glm-5.2", messages: [{ role: "user", content: "synthetic turn" }], stream: false,
  });
  add("chat-provider.request.json", "subscription.chat.request", {
    model: "glm-5.2", messages: [{ role: "user", content: "synthetic turn" }], stream: false,
    provider: "opencode_go",
  }, "reject", "forbidden_field");
  add("chat-stream.request.json", "subscription.chat.request", {
    model: "glm-5.2", messages: [{ role: "user", content: "synthetic turn" }], stream: true,
  }, "reject", "const");
  add("chat.response.json", "subscription.chat.response", {
    id: "synthetic-completion", object: "chat.completion", created: 1_793_148_000,
    model: "glm-5.2",
    choices: [{ index: 0, finish_reason: "stop", message: { role: "assistant", content: "synthetic answer" } }],
    usage: { prompt_tokens: 8, completion_tokens: 4, total_tokens: 12 },
  });
  add("chat-secret.response.json", "subscription.chat.response", {
    id: "synthetic-completion", object: "chat.completion", created: 1_793_148_000,
    model: "glm-5.2",
    choices: [{ index: 0, finish_reason: "stop", message: { role: "assistant", content: "synthetic answer" } }],
    usage: { prompt_tokens: 8, completion_tokens: 4, total_tokens: 12 }, authorization: "Bearer synthetic",
  }, "reject", "forbidden_field");
  add("custody.vectors.json", "provider-connections.custody.vectors", { vectors: [
    { material: "provider_key", atRest: "shell_sealed_or_digest", renderer: "absent", sandbox: "absent",
      logs: "absent", errors: "absent", controller: "absent", protons: 0, fallback: "none" },
    { material: "turn_grant_token", atRest: "shell_sealed_or_digest", renderer: "absent", sandbox: "absent",
      logs: "absent", errors: "absent", controller: "opaque_turn_token", protons: 0, fallback: "none" },
    { material: "connection_ciphertext", atRest: "shell_sealed_or_digest", renderer: "absent", sandbox: "absent",
      logs: "absent", errors: "absent", controller: "opaque_turn_token", protons: 0, fallback: "none" },
    { material: "model_choice", atRest: "shell_sealed_or_digest", renderer: "absent", sandbox: "absent",
      logs: "absent", errors: "absent", controller: "opaque_turn_token", protons: 0, fallback: "none" },
  ] });
  add("custody-durable.vectors.json", "provider-connections.custody.vectors", { vectors: [
    { material: "provider_key", atRest: "plain", renderer: "absent", sandbox: "absent",
      logs: "absent", errors: "absent", controller: "absent", protons: 0, fallback: "none" },
  ] }, "reject", "const");
  add("custody-fallback.vectors.json", "provider-connections.custody.vectors", { vectors: [
    { material: "provider_key", atRest: "shell_sealed_or_digest", renderer: "absent", sandbox: "absent",
      logs: "absent", errors: "absent", controller: "absent", protons: 0, fallback: "atum_billing" },
  ] }, "reject", "const");
  fixtures["fixtures/connection.sequence.json"] = { machine: "connection", expect: "accept", value: { steps: [
    { from: "disconnected", to: "connected", event: "connect" },
    { from: "connected", to: "connected", event: "replace_key" },
    { from: "connected", to: "disconnected", event: "revoke" },
    { from: "disconnected", to: "disconnected", event: "revoke_refused" },
  ] } };

  return { dir: "spec/provider-connections/v1", contract, fixtures, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.provider-connections/1\`: account-wide subscription connections (R1: OpenCode Go)

- **Row:** ${c.row}. Authored 2026-10-28 on \`feat/subscriptions-r1\`.
- **Providers:** ${c.providers.join("; ")}.
- **Consumers:** ${c.consumers.join("; ")}.
- **Status:** frozen when merged; never edited after. An amendment is a new version directory.
- **Boundary:** contract and synthetic fixtures only. It contains no real key, route activation or production row.
- **Checked by** \`pnpm verify:s1-contracts\` (both \`spec/_tools/contract_pack.*\` checkers).

## One key, every agent

The owner connects OpenCode Go once. The platform stores the key only as an AES-256-GCM envelope
sealed with a Shell-held key that never enters the database, the sandbox, the renderer, a log or
an error. The Shell opens it in memory for exactly one provider call. Every agent on the account
may then select a model from the server-owned catalogue (${c.parameters.protons} Protons).

The connect route carries the key once over TLS. After that the renderer reads only
\`connection.status.response\`, which has no credential-shaped field. A subscription turn reaches
the sandbox as \`ATUM_MODEL_BASE_URL\` (the platform subscription edge), \`ATUM_MODEL_KEY\` (an opaque,
turn-scoped grant token whose digest is stored) and \`ATUM_MODEL_ALIAS\` (the selected model). The
controller never sees the provider key.

## Revoke and failure

Revoke is owner-only, revision-fenced and immediate: it clears the sealed key in the same
transaction, aborts in-flight edge calls, and makes every live turn grant resolve \`revoked\`. A
revoked, disconnected or unavailable subscription is a clear failure. There is no silent Atum
fallback, and the managed Proton gateway refuses a subscription grant before any hold.

In-flight abort is per Shell process. The platform runs several Shell instances, so a call already
admitted by another instance finishes or is cut by the ${c.parameters.request_timeout_ms / 1000} s upstream timeout;
it can never start a new call, because every new call re-runs the grant and connection checks and
fails closed. This bound is accepted for R1; a shared abort channel is a later change.

## Replay bound

The sandbox presents only the opaque turn token, never a controller credential, so the edge cannot
bind a call to a controller. The token is instead counted: one turn may spend no more subscription
calls than its model-iteration budget, and the owner has an hourly edge budget shared by their
agents. The token is scoped to one owner, agent, invocation and model, and it dies with the grant;
a new turn never reuses it.

## R1 transport

The edge is OpenAI-compatible chat completions at \`${c.parameters.upstream}/chat/completions\`,
non-streaming, at most ${c.parameters.max_request_bytes} request bytes and ${c.parameters.max_output_tokens}
output tokens. MiniMax and Qwen models are intentionally absent: OpenCode Go serves them over
Anthropic Messages, which R1 does not implement. Adding them is a later contract version together
with that transport.

## Custody vectors

The conformance fixtures pin the never-defer controls: sealed at rest, absent from the renderer,
sandbox, logs and errors, absent from the controller except as an opaque turn token, zero Protons,
and no fallback. They are synthetic; no real credential is in this pack.
`;
}
