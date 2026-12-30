// DR-3: owner screen RPCs and device-bound native RFB.
import { bool, COMMON_TYPES, constant, enumOf, obj, oneOf, ref, str } from "./lib.mjs";

export function buildCloudExecution23({ base }) {
  const dir = "spec/cloud-execution/v2.3";
  const parent = "spec/cloud-execution/v2.2";
  const uuid = ref("uuid"), epoch = ref("timestamp_ms"), ticket = ref("b64u_sha256");
  const id = { ownerPrincipal: uuid, agentPrincipal: uuid, accessToken: str(1, 4096) };
  const session = { ...id, sessionId: uuid, expectedControlRevision: epoch };
  const ask = str(2, 512, "[$][^\\s]+");
  const types = {
    ...COMMON_TYPES,
    binding: obj({ ownerUserId: ref("user_id"), agentPrincipal: uuid, computerId: uuid }),
    status: obj({ running: bool, holder: enumOf(["agent", "human"]), controlRevision: epoch, viewerHasControl: bool }),
    ticket: obj({ ticket, sessionId: uuid, mode: enumOf(["watch", "control"]), binding: ref("binding"),
      viewerDeviceId: str(1, 255), issuedAt: epoch, expiresAt: epoch }),
  };
  const shapes = {
    "screen.route": obj({ display: constant("hermes_bot_desktop_v1"), stream: constant("rfb"),
      transport: constant("authenticated_device_hub_tunnel"), publicEndpoint: constant(false) }),
    "screen.open": oneOf(
      obj({ op: constant("open"), ...id, mode: constant("watch") }, { sessionId: uuid }),
      obj({ op: constant("open"), ...session, mode: constant("control") })),
    "screen.status.request": obj({ op: constant("status"), ...id }, { sessionId: uuid }),
    "screen.status": ref("status"),
    "screen.open.result": obj({ viewer: ref("ticket"), status: ref("status") }),
    "screen.release": oneOf(
      obj({ op: constant("release"), ...session }),
      obj({ op: constant("handback"), ...session, askEventId: ask }),
      obj({ op: constant("force_release"), ...id, expectedControlRevision: epoch })),
    "screen.release.result": obj({ released: constant(true), status: ref("status") },
      { continuation: obj({ askEventId: ask, roomId: str(2, 512, "![^\\s]+"), transactionId: ticket }) }),
    "screen.redeem": obj({ op: constant("redeem"), accessToken: id.accessToken, ticket }),
    "screen.ticket.vector": obj({ viewer: ref("ticket"),
      context: obj({ ...types.binding.required, viewerDeviceId: str(1, 255), now: epoch, used: bool }),
      admission: enumOf(["accepted", "wrong_owner", "wrong_agent", "wrong_computer", "wrong_device", "reused", "expired"]) }),
  };
  const fixtures = {};
  const add = (file, message, value) => { fixtures[`fixtures/${file}.json`] = { message, value, expect: "accept" }; };
  const ids = Object.fromEntries(["ownerPrincipal", "agentPrincipal", "computerId", "sessionId"].map((field, index) =>
    [field, String(index + 1).repeat(8) + "-1111-4111-8111-111111111111"]));
  const binding = { ownerUserId: "@owner:example.test", agentPrincipal: ids.agentPrincipal, computerId: ids.computerId };
  const viewer = { ticket: "T".repeat(43), sessionId: ids.sessionId, mode: "watch", binding,
    viewerDeviceId: "PHONE1", issuedAt: 10_000, expiresAt: 40_000 };
  const status = { running: true, holder: "agent", controlRevision: 0, viewerHasControl: false };
  const open = { op: "open", accessToken: "synthetic", ownerPrincipal: ids.ownerPrincipal, agentPrincipal: ids.agentPrincipal };
  add("screen.route", "screen.route", { display: "hermes_bot_desktop_v1", stream: "rfb",
    transport: "authenticated_device_hub_tunnel", publicEndpoint: false });
  add("screen.watch", "screen.open", { ...open, mode: "watch" });
  add("screen.takeover", "screen.open", { ...open, mode: "control", sessionId: ids.sessionId, expectedControlRevision: 0 });
  add("screen.status.request", "screen.status.request", { op: "status", accessToken: open.accessToken, ownerPrincipal: ids.ownerPrincipal, agentPrincipal: ids.agentPrincipal, sessionId: ids.sessionId });
  add("screen.status", "screen.status", status);
  add("screen.open.result", "screen.open.result", { viewer, status });
  add("screen.handback", "screen.release", { ...open, op: "handback", sessionId: ids.sessionId,
    expectedControlRevision: 1, askEventId: "$login-ask" });
  add("screen.handback.result", "screen.release.result", { released: true, status: { ...status, controlRevision: 2 },
    continuation: { askEventId: "$login-ask", roomId: "!private:example.test", transactionId: "R".repeat(43) } });
  add("screen.redeem", "screen.redeem", { op: "redeem", accessToken: open.accessToken, ticket: viewer.ticket });
  const context = { ...binding, viewerDeviceId: viewer.viewerDeviceId, now: 10_001, used: false };
  for (const [name, overrides, admission] of [
    ["accepted", {}, "accepted"],
    ["non-owner", { ownerUserId: "@stranger:example.test" }, "wrong_owner"],
    ["company-member", { ownerUserId: "@company-member:example.test" }, "wrong_owner"],
    ["other-agent", { agentPrincipal: ids.ownerPrincipal }, "wrong_agent"],
    ["reused", { used: true }, "reused"],
    ["expired", { now: viewer.expiresAt }, "expired"],
    ["wrong-device", { viewerDeviceId: "LAPTOP1" }, "wrong_device"],
  ]) add(`screen.ticket.${name}`, "screen.ticket.vector", { viewer, context: { ...context, ...overrides }, admission });
  return { dir, fixtures, readme: `# Atum cloud execution 2.3

DR-3 uses native Hermes Bot Screen. Older frozen packs remain available to their existing consumers.

Open a WebSocket on \`/v1/display\` without query parameters. Send a single text JSON request as the first frame.
The Matrix/MAS access token authenticates a human account and its Matrix device through the homeserver.
` + `The controller resolves the agent, computer and runtime from the authoritative binding.
` + `A company role grants no permission. Access tokens, tickets and RFB bytes are excluded from logs.

- \`open/watch\` calls \`display.observe\`. Pass the returned \`sessionId\` when reconnecting or taking control.
- \`open/control\` reuses the native transport and viewer ID, checks \`expectedControlRevision\`, calls \`display.lease.acquire\`
  and obtains a fresh observation ticket. The native lease epoch is \`controlRevision\`, including zero. Repeated
  acquire by the same holder can return the same epoch. Managed transitions serialize per agent.
- \`status\` reports the native lease and whether the requesting session holds it. Show owner control
  after the confirmed status and an established RFB connection. Use the native RFB filter for input.
- \`redeem\` uses a new authenticated socket. The controller consumes the opaque ticket once, within 30 seconds, for
  the same owner, Matrix device, agent, computer and running gateway instance. After redemption, the socket carries raw binary RFB.
  Native closes include 4000 (control-taken) and 4401 (ticket refused). Link loss preserves the lease.
- \`release\` and \`force_release\` never continue the turn. \`handback\` returns one retry-stable continuation for the
  named ask after a confirmed release. Send the owner's visible follow-up using the returned private room and Matrix
  transaction ID with the same device session. A clean viewer close may release natively and never authors a message.

For control requests, success is a text JSON result then a clean close. Failure uses a closed JSON error code
(\`forbidden\`, \`stale_revision\`, \`invalid_request\`, \`unavailable\`) and closes. A refused stream redemption closes with 4401.
The 30-second TTL is an upper bound on both grants. The native ticket can time out earlier than the outer ticket.
`, contract: {
    contract_id: "atum.cloud-execution", version: "2.3", status: "frozen", types,
    base: { contract: "atum.cloud-execution/2.2", path: parent, sha256: base(parent).digest,
      rule: "DR-3 native screen overlay. Use screen.* for native browser viewing and takeover." },
    row: "2026-11-28 Agent browser S2 contract",
    directions: { conformance: { description: "Viewer request, result or conformance vector" } },
    messages: Object.fromEntries(Object.entries(shapes).map(([name, schema]) => [name, { direction: "conformance", schema }])),
    invariants: [], state_machines: {},
  } };
}
