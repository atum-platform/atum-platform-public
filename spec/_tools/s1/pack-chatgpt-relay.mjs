// atum.chatgpt-relay/1 — one owner's ChatGPT plan, served by one selected Mac.
// The OAuth session stays in Hermes custody on that Mac. The controller sends one signed,
// short-lived capability over the existing device-service connection and receives only a bounded
// OpenAI-compatible response. Nothing in this pack contains or transports an OAuth credential.
import { arr, constant, enumOf, int, obj, ref, str } from "./lib.mjs";

const PROFILE = "atum.chatgpt-relay/1";
const REQUEST_MAX = 800_000;
const RESPONSE_MAX = 800_000;
const CAPABILITY_MAX_MS = 60_000;

const uuid = "11111111-1111-4111-8111-111111111111";
const device = "22222222-2222-4222-8222-222222222222";
const capability = "33333333-3333-4333-8333-333333333333";
const invocation = "44444444-4444-4444-8444-444444444444";
const agent = "55555555-5555-4555-8555-555555555555";
const kid = "k".repeat(43);
const sig = "s".repeat(86);

export function buildChatGptRelay() {
  const types = {
    uuid: str(undefined, undefined, "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"),
    timestamp_ms: int(0, 9007199254740991),
    model_id: str(1, 200, "^[A-Za-z0-9][A-Za-z0-9._/-]*$"),
    effort: enumOf(["low", "medium", "high"]),
    json_value: {
      anyOf: [
        { type: "object", additional: true },
        { type: "array", items: { ref: "json_value" } },
        { type: "string" }, { type: "integer" }, { type: "boolean" }, { type: "null" },
      ],
    },
    model: obj({
      id: ref("model_id"), displayName: str(1, 120),
      efforts: arr(ref("effort"), { min: 0, max: 3, unique: true }),
      defaultEffort: ref("effort"), contextBudget: int(1, 2_000_000), outputBudget: int(1, 200_000),
    }),
    relay_status: obj({
      profile: constant(PROFILE), revision: int(0, 9007199254740991), state: enumOf(["disabled", "enabled"]),
      models: arr(ref("model"), { min: 0, max: 64, unique: true }),
    }, { deviceServiceId: ref("uuid"), selectedAt: ref("timestamp_ms") }),
    relay_enable: obj({
      profile: constant(PROFILE), requestId: ref("uuid"), deviceServiceId: ref("uuid"),
      models: arr(ref("model"), { min: 1, max: 64, unique: true }),
    }),
    relay_disable: obj({
      profile: constant(PROFILE), requestId: ref("uuid"), expectedRevision: int(1, 9007199254740991),
    }),
    relay_request: obj({
      capabilityId: ref("uuid"), ownerPrincipal: ref("uuid"), agentPrincipal: ref("uuid"),
      invocationId: ref("uuid"), model: ref("model_id"), effort: ref("effort"),
      relayRevision: int(1, 9007199254740991),
      deviceServiceId: ref("uuid"), connectionId: ref("uuid"), connectionEpoch: int(1, 9007199254740991),
      issuedAt: ref("timestamp_ms"), expiresAt: ref("timestamp_ms"), maxResponseBytes: int(1, RESPONSE_MAX),
      requestBytes: int(1, REQUEST_MAX), requestJson: str(1, REQUEST_MAX),
    }),
    relay_response: obj({
      capabilityId: ref("uuid"), state: enumOf(["completed", "refused"]), status: int(100, 599),
    }, { responseJson: str(1, RESPONSE_MAX), code: enumOf([
      "wrong_owner", "wrong_agent", "wrong_device", "stale_connection", "expired", "replayed",
      "relay_disabled", "model_unavailable", "request_too_large", "response_too_large",
      "chatgpt_unavailable", "stopped", "invalid_request",
    ]) }),
    controller_frame: obj({
      v: constant(1), type: constant("ChatGptRelayRequest"), body: ref("relay_request"),
      kid: str(43, 43, "^[A-Za-z0-9_-]+$"), sig: str(86, 86, "^[A-Za-z0-9_-]+$"),
    }),
    device_frame: obj({
      v: constant(1), type: constant("ChatGptRelayResponse"), body: ref("relay_response"),
      kid: str(43, 43, "^[A-Za-z0-9_-]+$"), sig: str(86, 86, "^[A-Za-z0-9_-]+$"),
    }),
    custody_vector: obj({
      material: enumOf(["oauth_session", "refresh_token", "relay_capability", "request_content", "response_content"]),
      platform: enumOf(["absent", "digest_only", "content_transit"]),
      controller: enumOf(["absent", "capability_and_content"]),
      mac: enumOf(["hermes_custody", "capability_and_content"]),
      sandbox: enumOf(["opaque_turn_token", "content_only"]), logs: constant("metadata_only"),
      fallback: constant("none"),
    }),
  };
  const contract = {
    contract_id: "atum.chatgpt-relay", version: 1, status: "frozen",
    row: "Owner 2026-10-27/28 R2: one selected owner Mac relays ChatGPT-plan calls without exporting its OAuth session",
    providers: ["platform migration 0336", "cloud controller device hub", "Atum desktop device service"],
    consumers: ["model-choice/1.5", "cloud-execution/1.14", "desktop Settings and cloud model picker"],
    parameters: { request_max_bytes: REQUEST_MAX, response_max_bytes: RESPONSE_MAX,
      capability_max_ms: CAPABILITY_MAX_MS, capability_uses: 1, active_relays_per_owner: 1 },
    types,
    directions: {
      owner_to_platform: { description: "Owner selects or disables one already-enrolled Mac; model metadata only.",
        forbidden_fields: ["*token*", "*secret*", "*authorization*", "*refresh*", "*access*"] },
      platform_to_owner: { description: "Selection and safe model metadata only.",
        forbidden_fields: ["*token*", "*secret*", "*authorization*", "*refresh*", "*access*"] },
      controller_to_device: { description: "One controller-signed, turn-scoped relay capability and bounded chat content.",
        forbidden_fields: ["oauthSession", "refreshToken", "accessToken", "authorization"] },
      device_to_controller: { description: "One bounded projected answer or a closed refusal code.",
        forbidden_fields: ["oauthSession", "refreshToken", "accessToken", "authorization"] },
      conformance: { description: "Custody vectors only.", forbidden_fields: [] },
    },
    messages: {
      "relay.enable.request": { direction: "owner_to_platform", schema: ref("relay_enable") },
      "relay.disable.request": { direction: "owner_to_platform", schema: ref("relay_disable") },
      "relay.status.response": { direction: "platform_to_owner", schema: ref("relay_status") },
      "frame.ChatGptRelayRequest": { direction: "controller_to_device", schema: ref("controller_frame") },
      "frame.ChatGptRelayResponse": { direction: "device_to_controller", schema: ref("device_frame") },
      "chatgpt-relay.custody.vectors": { direction: "conformance",
        schema: obj({ vectors: arr(ref("custody_vector"), { min: 5, max: 5, unique: true }) }) },
    },
    routes: { owner: {
      "GET /api/matrix/v1/chatgpt-relay": "relay.status.response",
      "POST /api/matrix/v1/chatgpt-relay/enable": "relay.enable.request -> relay.status.response",
      "POST /api/matrix/v1/chatgpt-relay/disable": "relay.disable.request -> relay.status.response",
    } },
    invariants: [],
    state_machines: { relay: { states: ["disabled", "enabled"], initial: ["disabled"], terminal: [], transitions: [
      ["disabled", "enabled", "enable"], ["enabled", "enabled", "transfer"], ["enabled", "disabled", "disable"],
    ] } },
  };
  const model = { id: "gpt-5.6-luna", displayName: "GPT-5.6 Luna", efforts: ["low", "medium", "high"],
    defaultEffort: "medium", contextBudget: 196_608, outputBudget: 16_384 };
  const relayRequest = { capabilityId: capability, ownerPrincipal: uuid, agentPrincipal: agent, invocationId: invocation,
    model: model.id, effort: "medium", relayRevision: 1, deviceServiceId: device, connectionId: uuid, connectionEpoch: 7,
    issuedAt: 1_793_148_000_000, expiresAt: 1_793_148_060_000, maxResponseBytes: RESPONSE_MAX,
    requestBytes: 96, requestJson: JSON.stringify({ model: model.id, messages: [{ role: "user", content: "synthetic" }], stream: false }) };
  relayRequest.requestBytes = Buffer.byteLength(relayRequest.requestJson, "utf8");
  const fixture = (message, value, expect = "accept", violation) => ({ message, value, expect, ...(violation ? { violation } : {}) });
  const fixtures = {
    "fixtures/enable.request.json": fixture("relay.enable.request", { profile: PROFILE, requestId: capability,
      deviceServiceId: device, models: [model] }),
    "fixtures/enable-secret.request.json": fixture("relay.enable.request", { profile: PROFILE, requestId: capability,
      deviceServiceId: device, models: [model], refreshToken: "synthetic" }, "reject", "forbidden_field"),
    "fixtures/disable.request.json": fixture("relay.disable.request", { profile: PROFILE, requestId: capability, expectedRevision: 1 }),
    "fixtures/status-enabled.response.json": fixture("relay.status.response", { profile: PROFILE, revision: 1,
      state: "enabled", deviceServiceId: device, selectedAt: 1_793_148_000_000, models: [model] }),
    "fixtures/status-disabled.response.json": fixture("relay.status.response", { profile: PROFILE, revision: 2,
      state: "disabled", models: [] }),
    "fixtures/relay.request.frame.json": fixture("frame.ChatGptRelayRequest", { v: 1, type: "ChatGptRelayRequest",
      body: relayRequest, kid, sig }),
    "fixtures/relay-expired.request.frame.json": fixture("frame.ChatGptRelayRequest", { v: 1, type: "ChatGptRelayRequest",
      body: { ...relayRequest, expiresAt: relayRequest.issuedAt - 1 }, kid, sig }),
    "fixtures/relay.response.frame.json": fixture("frame.ChatGptRelayResponse", { v: 1, type: "ChatGptRelayResponse",
      body: { capabilityId: capability, state: "completed", status: 200,
        responseJson: JSON.stringify({ id: "synthetic", object: "chat.completion", model: model.id, choices: [] }) }, kid, sig }),
    "fixtures/relay-secret.response.frame.json": fixture("frame.ChatGptRelayResponse", { v: 1, type: "ChatGptRelayResponse",
      body: { capabilityId: capability, state: "completed", status: 200,
        responseJson: JSON.stringify({ authorization: "Bearer synthetic" }), authorization: "Bearer synthetic" }, kid, sig }, "reject", "forbidden_field"),
    "fixtures/custody.vectors.json": fixture("chatgpt-relay.custody.vectors", { vectors: [
      { material: "oauth_session", platform: "absent", controller: "absent", mac: "hermes_custody", sandbox: "opaque_turn_token", logs: "metadata_only", fallback: "none" },
      { material: "refresh_token", platform: "absent", controller: "absent", mac: "hermes_custody", sandbox: "opaque_turn_token", logs: "metadata_only", fallback: "none" },
      { material: "relay_capability", platform: "digest_only", controller: "capability_and_content", mac: "capability_and_content", sandbox: "opaque_turn_token", logs: "metadata_only", fallback: "none" },
      { material: "request_content", platform: "content_transit", controller: "capability_and_content", mac: "capability_and_content", sandbox: "content_only", logs: "metadata_only", fallback: "none" },
      { material: "response_content", platform: "content_transit", controller: "capability_and_content", mac: "capability_and_content", sandbox: "content_only", logs: "metadata_only", fallback: "none" },
    ] }),
    "fixtures/relay.sequence.json": { machine: "relay", expect: "accept", value: { steps: [
      { from: "disabled", to: "enabled", event: "enable" },
      { from: "enabled", to: "enabled", event: "transfer" },
      { from: "enabled", to: "disabled", event: "disable" },
    ] } },
  };
  return { dir: "spec/chatgpt-relay/v1", contract, fixtures, readme: `# \`${PROFILE}\`: ChatGPT plan through one owner Mac\n\nThe owner selects one enrolled Mac. ChatGPT OAuth and refresh material remain in Hermes custody on that Mac. Each cloud model call is a controller-signed, single-use capability bound to owner, agent, invocation, model, device and connection for at most ${CAPABILITY_MAX_MS / 1000} seconds. Requests and responses are capped at ${REQUEST_MAX} and ${RESPONSE_MAX} bytes. Disable, transfer, sign-out and disconnect refuse new calls; the Mac aborts its local in-flight calls. Logs contain identifiers, closed codes, sizes and timings only—never content or credentials. There is no Atum-billed fallback.\n` };
}
