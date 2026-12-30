import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { canonicalAudienceDigestInput, type AudienceCardDisplaySchema } from "@atum/protocol";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { z } from "zod";
import { matrixAudience } from "../matrix-audience";
import { audienceMcp } from "../audience-mcp";
import { MatrixAuthorityError, type MasAuthority, type Rpc } from "../matrix-authority";
import { bypassesBrowserSession } from "../browser-session-paths";

const owner = "06120000-0000-4000-8000-000000000001";
const agent = "06120000-0000-4000-8000-000000000002";
const proposalId = "06120000-0000-4000-8000-000000000003";
const issuer = "https://mas.example.test/";
const room = "!owner:example.test", event = "$event";
const operation = { op: "put_intro", target: "friends_context", value: "Mời bạn uống cà phê" } as const;
const display: z.infer<typeof AudienceCardDisplaySchema> = {
  binding: { owner, agent, audience: "friends", channel: "personal_dm" },
  subject: { room, event, generation: 1 },
  base: 0, operations: [operation], selected: [0],
  changes: [{ operation, before: null, warnings: [] }],
};
const digest = createHash("sha256").update(canonicalAudienceDigestInput(display)).digest("hex");

const headers = { authorization: "Bearer fixture", "content-type": "application/json", accept: "application/json, text/event-stream" };
const state = ["@owner:example.test", "@agent:example.test"].map(state_key => ({
  type: "m.room.member", state_key, content: { membership: "join" },
}));
const fixture = () => {
  const mas = {
    introspect: vi.fn(async () => ({
      active: true, sub: "AgentMAS", token_type: "access_token", nbf: Date.now() / 1000 - 10, scope: "urn:matrix:org.matrix.msc2967.client:api:* urn:matrix:org.matrix.msc2967.client:device:TESTDEVICE",
      iss: issuer, exp: Date.now() / 1000 + 300,
    })),
    userStatus: vi.fn(async () => "active"),
    synapseRoomState: vi.fn(async () => ({ state })),
    synapseRoomEvent: vi.fn(async () => ({ state, end: "s123", event: {
      room_id: room, event_id: event, sender: state[0]!.state_key, type: "m.room.message",
      content: { msgtype: "m.text", body: "Please update my context" }, origin_server_ts: Date.now(),
    } })),
  } as unknown as MasAuthority;
  const rpc = vi.fn<Rpc>(async (name) => {
    switch (name) {
      case "owner_chats_agent_binding": return { owner, agent, issuer, masUser: "AgentMAS", ownerMasUser: "OwnerMAS" };
      case "check_rate_limit": return { allowed: true };
      case "google_mcp_owner_facts": return { room, generation: 1, runtimeUpdatedAt: Date.now() - 1000,
        ownerUser: state[0]!.state_key, agentUser: state[1]!.state_key };
      case "audience_agent_read": return { requests: { relay: 1, message: 0 } };
      case "audience_proposal_create": return { proposalId, confirmationRequired: true };
      case "audience_proposal_cards": return [{ proposalId, digest, display, expiresAt: "2026-12-08T00:00:00Z" }];
      case "audience_proposal_decide": return { proposalId, status: "approved" };
      default: return { okay: true };
    }
  });
  const native = (action: "approve" | "reply" | "settings" | "preview" | "proposals", body?: unknown) => matrixAudience(rpc, mas)(
    { issuer, subject: "OwnerMAS", principal: owner },
    new Request(`https://shell.test/api/matrix/v1/agents/${agent}/audience${action === "proposals" ? "/proposals" : ""}`, {
      method: body ? "POST" : "GET", headers, ...(body ? { body: JSON.stringify(body) } : {}),
    }),
    { kind: "audience", id: agent, ...(action === "proposals" ? { action } : { action, cardId: proposalId }) },
  );
  const mcp = (method: string, params?: unknown, fresh = false) => audienceMcp({ issuer, mas, rpc })(new Request(
    "https://shell.test/api/mcp/audience", {
      method: "POST",
      headers: { ...headers, ...(fresh ? { "X-Atum-Owner-Event": `${room} ${event}`, "X-Atum-Stop-After": "none" } : {}) },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
    },
  ));
  return { native, mcp, rpc };
};

beforeEach(() => vi.stubEnv("ATUM_AUDIENCE_SCOPES_ENABLED", "true"));
afterEach(() => vi.unstubAllEnvs());

describe("Friends owner routes and agent MCP", () => {
  it("defaults off before contacting any authority", async () => {
    vi.stubEnv("ATUM_AUDIENCE_SCOPES_ENABLED", "");
    const f = fixture();
    expect((await f.native("preview")).status).toBe(503);
    expect((await f.mcp("tools/list")).status).toBe(503);
    expect(f.rpc).not.toHaveBeenCalled();
  });

  it("serves a proposal carrying the SQL fixture digest for decomposed Vietnamese", async () => {
    const { nfdProposal } = JSON.parse(readFileSync(resolve(
      process.cwd(), "../../packages/protocol/conformance/audience-turn-v1.json",
    ), "utf8"));
    const f = fixture();
    f.rpc.mockResolvedValueOnce([{ ...nfdProposal, proposalId, expiresAt: "2026-12-08T00:00:00Z" }]);
    const response = await f.native("proposals");
    expect(response.status).toBe(200);
    const { proposals } = await response.json();
    expect(proposals[0]).toMatchObject({ digest: nfdProposal.digest, display: {
      operations: [nfdProposal.display.operations[0], { value: "Cà phê" }],
    } });
  });

  it("approves only the matching owner card and routes recall conflicts to 409", async () => {
    const f = fixture();
    expect((await f.native("approve", { digest: "0".repeat(64) })).status).toBe(409);
    expect(f.rpc.mock.calls.some(([name]) => name === "audience_proposal_decide")).toBe(false);
    expect((await f.native("approve", { digest })).status).toBe(200);
    expect(f.rpc).toHaveBeenCalledWith("audience_proposal_decide", {
      p_owner: owner, p_agent: agent, p_proposal: proposalId, p_digest: digest, p_approve: true,
    });
    f.rpc.mockRejectedValueOnce(new MatrixAuthorityError(409));
    expect((await f.native("reply", { digest, reply: { choice: "Yes" } })).status).toBe(409);
    expect((await f.native("settings", { base: 0, operations: [operation], owner: "spoofed" })).status).toBe(400);
    expect((await f.native("preview", { base: 0, operations: [operation] })).status).toBe(200);
    expect(f.rpc).toHaveBeenCalledWith("audience_owner_edit", {
      p_owner: owner, p_agent: agent, p_base: 0, p_operations: [operation], p_preview: true,
    });
  });

  it("exposes only read and propose and passes metadata through read", async () => {
    const f = fixture();
    const listed = await (await f.mcp("tools/list")).json();
    expect(listed.result.tools.map((tool: { name: string }) => tool.name)).toEqual(["read", "propose"]);
    const read = await (await f.mcp("tools/call", { name: "read" })).json();
    expect(JSON.parse(read.result.content[0].text)).toEqual({ requests: { relay: 1, message: 0 } });
    const denied = await (await f.mcp("tools/call", { name: "approve" })).json();
    expect(denied.error.message).toContain("unsupported_tool_or_arguments");
    expect(f.rpc.mock.calls.some(([name]) => name === "audience_proposal_decide")).toBe(false);
  });

  it("requires fresh verified Matrix owner evidence for conversational drafting", async () => {
    const f = fixture();
    const call = { name: "propose", arguments: { operations: [operation], selected: [0] } };
    const denied = await (await f.mcp("tools/call", call)).json();
    expect(denied.error.message).toContain("owner_turn_required");
    expect(f.rpc.mock.calls.some(([name]) => name === "audience_proposal_create")).toBe(false);
    const proposed = await (await f.mcp("tools/call", call, true)).json();
    expect(JSON.parse(proposed.result.content[0].text)).toEqual({ proposalId, confirmationRequired: true });
    expect(f.rpc).toHaveBeenCalledWith("audience_proposal_create", expect.objectContaining({
      p_owner: owner, p_agent: agent, p_room: room, p_event: event, p_generation: 1, p_selected: [0],
    }));
  });

  it("bypasses browser sessions for Matrix audience routes and only the exact MCP audience path", () => {
    const path = `/api/matrix/v1/agents/${agent}/audience`;
    for (const suffix of ["", "/preview", "/requests", `/proposals/${proposalId}/approve`, `/requests/${proposalId}/reply`]) {
      expect(bypassesBrowserSession(path + suffix)).toBe(true);
    }
    expect(bypassesBrowserSession("/api/matrix")).toBe(false);
    expect(bypassesBrowserSession("/api/matrix/../dashboard")).toBe(false);
    expect(bypassesBrowserSession("/api/mcp/audience")).toBe(true);
    expect(bypassesBrowserSession("/api/mcp/audience/apply")).toBe(false);
  });
});
