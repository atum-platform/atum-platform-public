import { describe, expect, it } from "vitest";
import { matrixCompanyWorkspace } from "@/lib/matrix-company-workspace";

const OWNER = {
  principal: "77000000-0000-4000-8000-000000000008",
  issuer: "https://auth.atum.test/",
  subject: "mas-owner",
  matrixUser: "@alice:s4.test",
};
const COMPANY_ID = "77000000-0000-4000-8000-000000000004";
const REQUEST_ID = "77000000-0000-4000-8000-000000000011";
const CHANNEL_ID = "77000000-0000-4000-8000-000000000005";
const MEMBER_REF = "A".repeat(43);

describe("S4 company onboarding workspace integration & frozen create wire compatibility", () => {
  it("routes onboarding-status GET and onboarding-retry POST cleanly through matrixCompanyWorkspace", async () => {
    const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
    const statusBody = {
      schemaVersion: 1,
      companyId: COMPANY_ID,
      eligible: true,
      held: false,
      isOwner: true,
      convergenceState: "preparing",
      intentState: "pending",
      adoptionState: "unplanned",
      dmState: "uncreated",
      roomId: null,
      agentUserId: "@cos_acme:s4.test",
      agentDisplayName: "Evelyn",
      greetingState: "pending",
      firstRunCompleted: false,
      canRetry: false,
      setupHints: { memberCount: 1, needsInvites: true, baseMacReady: false, funded: false },
    };
    const workspace = matrixCompanyWorkspace(
      async (name, args) => {
        calls.push({ name, args: args ?? {} });
        return statusBody;
      },
      true,
      false,
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      undefined,
      { enabled: () => true },
    );

    const getRes = await workspace(
      OWNER,
      new Request(`https://api.atum.test/api/matrix/v1/companies/${COMPANY_ID}/onboarding`, { method: "GET" }),
      { kind: "company", action: "onboarding-status", id: COMPANY_ID },
    );
    expect(getRes.status).toBe(200);
    expect(await getRes.json()).toEqual(statusBody);

    const postRes = await workspace(
      OWNER,
      new Request(`https://api.atum.test/api/matrix/v1/companies/${COMPANY_ID}/onboarding`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ schemaVersion: 1, requestId: REQUEST_ID, action: "retry" }),
      }),
      { kind: "company", action: "onboarding-retry", id: COMPANY_ID },
    );
    expect(postRes.status).toBe(200);
    expect(calls.map(c => c.name)).toEqual([
      "company_owner_dm_onboarding_status",
      "company_owner_dm_onboarding_retry",
    ]);
  });

  it("preserves exact unversioned, 1.1, and 1.12 create wire responses unchanged", async () => {
    const workspace = matrixCompanyWorkspace(
      async (name) => {
        if (name === "company_workspace_command") {
          return {
            schemaVersion: 1,
            company: { id: COMPANY_ID, displayName: "Acme Labs", role: "admin", authorityGeneration: 1 },
            members: [{ principal: OWNER.principal, role: "admin", state: "active" }],
            projects: [],
          };
        }
        if (name === "company_workspace_command_v11") {
          return {
            schemaVersion: 2,
            company: { id: COMPANY_ID, displayName: "Acme Labs", role: "admin", authorityGeneration: 1 },
            members: [{ memberRef: MEMBER_REF, role: "admin", state: "active", self: true, handle: "alice", displayName: "Alice" }],
            projects: [],
            defaultChannelId: CHANNEL_ID,
          };
        }
        if (name === "company_workspace_create_v12") {
          return {
            schemaVersion: 2,
            company: { id: COMPANY_ID, displayName: "Acme Labs", role: "admin", authorityGeneration: 1 },
            members: [{ memberRef: MEMBER_REF, role: "admin", state: "active", self: true, handle: "alice", displayName: "Alice" }],
            projects: [],
            defaultChannelId: CHANNEL_ID,
            bot: {
              displayName: "Evelyn",
              isNamed: true,
              handle: "evelyn_bot",
              handleStatus: "pending",
              avatarMxc: null,
              profileRevision: 1,
            },
          };
        }
        throw new Error(`unexpected rpc ${name}`);
      },
      true,
    );

    const unversioned = await workspace(
      OWNER,
      new Request("https://api.atum.test/api/matrix/v1/companies", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ requestId: REQUEST_ID, displayName: "Acme Labs" }),
      }),
      { kind: "company", action: "create" },
    );
    expect(unversioned.status).toBe(200);
    expect(Object.keys(await unversioned.json()).sort()).toEqual(["company", "members", "projects", "schemaVersion"]);

    const v11 = await workspace(
      OWNER,
      new Request("https://api.atum.test/api/matrix/v1/companies", {
        method: "POST",
        headers: { "content-type": "application/json", "Atum-Company-Wire": "1.1" },
        body: JSON.stringify({ requestId: REQUEST_ID, displayName: "Acme Labs" }),
      }),
      { kind: "company", action: "create" },
    );
    expect(v11.status).toBe(200);
    expect(Object.keys(await v11.json()).sort()).toEqual([
      "company", "defaultChannelId", "members", "projects", "schemaVersion",
    ]);

    const v112 = await workspace(
      OWNER,
      new Request("https://api.atum.test/api/matrix/v1/companies", {
        method: "POST",
        headers: { "content-type": "application/json", "Atum-Company-Wire": "1.12" },
        body: JSON.stringify({ requestId: REQUEST_ID, displayName: "Acme Labs", bot: { displayName: "Evelyn" } }),
      }),
      { kind: "company", action: "create" },
    );
    expect(v112.status).toBe(200);
    expect(Object.keys(await v112.json()).sort()).toEqual([
      "bot", "company", "defaultChannelId", "members", "projects", "schemaVersion",
    ]);
  });
});
