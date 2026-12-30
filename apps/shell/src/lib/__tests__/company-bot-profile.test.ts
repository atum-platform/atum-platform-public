import { describe, expect, it } from "vitest";
import {
  companyBotDefinitionController,
  companyBotHandleCheckNative,
  companyBotHandleNative,
  companyBotProfileNative,
  companyBotReconcileController,
} from "../company-bot-profile.ts";
import { masAuthority, type MatrixAuthorityConfig } from "../matrix-authority.ts";
import { matrixCompanyWorkspace } from "../matrix-company-workspace.ts";
import { domainRpcError } from "../domain-rpc-error.ts";

const COMPANY = "d6e07954-be2e-42d0-bcda-7b9efe7e02ce";
const OWNER_PRINCIPAL = "5fef881c-ceb5-46bd-b93b-fda7150de381";
const AGENT_PRINCIPAL = "11111111-1111-4111-8111-111111111111";
const PRIV_AGENT_PRINCIPAL = "22222222-2222-4222-8222-222222222222";
const CONTROLLER = "33333333-3333-4333-8333-333333333333";
const EXECUTOR = "44444444-4444-4444-8444-444444444444";
const REQUEST_ID = "55555555-5555-4555-8555-555555555555";
const CHANNEL_ID = "66666666-6666-4666-8666-666666666666";
const CONTROLLER_TOKEN = "A".repeat(43);

const actor = {
  issuer: "https://auth.atumplatform.com/",
  subject: "owner-subject",
  principal: OWNER_PRINCIPAL,
};

const sampleDefinition = {
  schema_version: 1 as const,
  soul: "You are Evelyn for Skinexa.",
  model_alias: "openai/gpt-6-luna" as const,
  reasoning: null,
  skills: [],
};

const ownerProfileView = {
  schemaVersion: 1 as const,
  companyId: COMPANY,
  displayName: "Evelyn",
  customDisplayName: "Evelyn",
  isNamed: true,
  handle: "evelyn_bot",
  handleState: "assigned" as const,
  avatarMxc: "mxc://atumplatform.com/Evelyn01",
  modelAlias: "openai/gpt-6-luna",
  profileRevision: 2,
  definitionRevision: 2,
  canEdit: true as const,
  enabled: true,
  agentState: "ready" as const,
  agentUserId: "@agent-0123456789abcdef0123:atumplatform.com",
  definition: sampleDefinition,
};

const memberProfileView = {
  schemaVersion: 1 as const,
  companyId: COMPANY,
  displayName: "Evelyn",
  customDisplayName: "Evelyn",
  isNamed: true,
  handle: "evelyn_bot",
  handleState: "assigned" as const,
  avatarMxc: "mxc://atumplatform.com/Evelyn01",
  modelAlias: "openai/gpt-6-luna",
  profileRevision: 2,
  definitionRevision: 2,
  canEdit: false as const,
  enabled: true,
  agentState: "ready" as const,
  agentUserId: "@agent-0123456789abcdef0123:atumplatform.com",
};

const jsonReq = (url: string, body: unknown, headers: Record<string, string> = {}) =>
  new Request(url, {
    method: "POST",
    headers: { "content-type": "application/json", ...headers },
    body: JSON.stringify(body),
  });

const controllerHeaders = () => ({
  "x-atum-controller": CONTROLLER,
  authorization: `Bearer ${CONTROLLER_TOKEN}`,
});

describe("companyBotProfileNative", () => {
  it("reads owner and non-owner views and rejects member views leaking definition", async () => {
    const ownerHandler = companyBotProfileNative(async () => ownerProfileView, () => true);
    const ownerRes = await ownerHandler(actor, new Request(`https://shell.test/api/matrix/v1/companies/${COMPANY}/bot-profile`), COMPANY);
    expect(ownerRes.status).toBe(200);
    expect((await ownerRes.json()).definition.soul).toBe("You are Evelyn for Skinexa.");

    const memberHandler = companyBotProfileNative(async () => memberProfileView, () => true);
    const memberRes = await memberHandler(actor, new Request(`https://shell.test/api/matrix/v1/companies/${COMPANY}/bot-profile`), COMPANY);
    expect(memberRes.status).toBe(200);
    const memberJson = await memberRes.json();
    expect(memberJson.canEdit).toBe(false);
    expect("definition" in memberJson).toBe(false);

    // Fail closed 503 if SQL ever returned a definition on a non-owner view.
    const leakyHandler = companyBotProfileNative(async () => ({ ...memberProfileView, definition: sampleDefinition }), () => true);
    const leakyRes = await leakyHandler(actor, new Request(`https://shell.test/api/matrix/v1/companies/${COMPANY}/bot-profile`), COMPANY);
    expect(leakyRes.status).toBe(503);
  });

  it("enforces homeserver mxc:// restriction, rejects HTTPS URLs, and maps conflict/denied errors", async () => {
    const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
    const handler = companyBotProfileNative(
      async (name, args) => {
        calls.push({ name, args });
        return ownerProfileView;
      },
      () => true,
      { homeserver: () => "atumplatform.com" },
    );

    const ok = await handler(
      actor,
      jsonReq(`https://shell.test/api/matrix/v1/companies/${COMPANY}/bot-profile`, {
        schemaVersion: 1,
        requestId: REQUEST_ID,
        expectedProfileRevision: 1,
        displayName: "Evelyn",
        avatarMxc: "mxc://atumplatform.com/Evelyn01",
        definition: sampleDefinition,
      }),
      COMPANY,
    );
    expect(ok.status).toBe(200);
    expect(calls).toHaveLength(1);
    expect(calls[0]!.name).toBe("company_bot_profile_write");

    // HTTPS avatar rejected before RPC.
    const httpsRes = await handler(
      actor,
      jsonReq(`https://shell.test/api/matrix/v1/companies/${COMPANY}/bot-profile`, {
        schemaVersion: 1,
        requestId: REQUEST_ID,
        expectedProfileRevision: 1,
        avatarMxc: "https://cdn.example/evelyn.png",
      }),
      COMPANY,
    );
    expect(httpsRes.status).toBe(400);
    expect(calls).toHaveLength(1);

    // Foreign homeserver mxc:// rejected before RPC.
    const foreignRes = await handler(
      actor,
      jsonReq(`https://shell.test/api/matrix/v1/companies/${COMPANY}/bot-profile`, {
        schemaVersion: 1,
        requestId: REQUEST_ID,
        expectedProfileRevision: 1,
        avatarMxc: "mxc://elsewhere.invalid/Evelyn01",
      }),
      COMPANY,
    );
    expect(foreignRes.status).toBe(400);
    expect(calls).toHaveLength(1);

    // Maps SQL errors cleanly.
    const conflictRes = await companyBotProfileNative(
      async name => { throw domainRpcError(name, { code: "PT409", message: "revision_conflict" }); },
      () => true,
    )(actor, jsonReq(`https://shell.test/api/matrix/v1/companies/${COMPANY}/bot-profile`, {
      schemaVersion: 1,
      requestId: REQUEST_ID,
      expectedProfileRevision: 1,
      displayName: "Evelyn",
    }), COMPANY);
    expect(conflictRes.status).toBe(409);
    expect((await conflictRes.json()).error.code).toBe("revision_conflict");

    const deniedRes = await companyBotProfileNative(
      async () => { throw { code: "P0001", message: "matrix_denied" }; },
      () => true,
    )(actor, jsonReq(`https://shell.test/api/matrix/v1/companies/${COMPANY}/bot-profile`, {
      schemaVersion: 1,
      requestId: REQUEST_ID,
      expectedProfileRevision: 1,
      displayName: "Evelyn",
    }), COMPANY);
    expect(deniedRes.status).toBe(403);
  });
});

describe("companyBotHandleNative and companyBotHandleCheckNative", () => {
  it("assigns handle, checks availability, and maps PT429 cooldown with Retry-After", async () => {
    const handleRoute = companyBotHandleNative(async () => ({
      schemaVersion: 1,
      handle: "evelyn_bot",
      state: "assigned",
      principal: AGENT_PRINCIPAL,
      generation: 1,
      previous: null,
      profileRevision: 3,
      replayed: false,
    }), () => true);

    const assigned = await handleRoute(
      actor,
      jsonReq(`https://shell.test/api/matrix/v1/companies/${COMPANY}/bot-profile/handle`, {
        schemaVersion: 1,
        requestId: REQUEST_ID,
        handle: "@evelyn_bot",
      }),
      COMPANY,
    );
    expect(assigned.status).toBe(200);
    expect((await assigned.json()).handle).toBe("evelyn_bot");

    const missingBot = await handleRoute(
      actor,
      jsonReq(`https://shell.test/api/matrix/v1/companies/${COMPANY}/bot-profile/handle`, {
        schemaVersion: 1,
        requestId: REQUEST_ID,
        handle: "evelyn",
      }),
      COMPANY,
    );
    expect(missingBot.status).toBe(400);

    const cooldown = await companyBotHandleNative(
      async name => { throw domainRpcError(name, { code: "PT429", message: "alias_rename_too_soon", details: "2592000" }); },
      () => true,
    )(actor, jsonReq(`https://shell.test/api/matrix/v1/companies/${COMPANY}/bot-profile/handle`, {
      schemaVersion: 1,
      requestId: REQUEST_ID,
      handle: "evelyn_two_bot",
    }), COMPANY);
    expect(cooldown.status).toBe(429);
    expect(cooldown.headers.get("Retry-After")).toBe("2592000");
    expect(await cooldown.json()).toEqual({
      schemaVersion: 1,
      error: { code: "rename_too_soon", retryAfterSeconds: 2592000 },
    });

    const checkRoute = companyBotHandleCheckNative(async () => ({
      schemaVersion: 1,
      handle: "evelyn_bot",
      available: true,
      code: null,
    }), () => true);
    const checked = await checkRoute(
      actor,
      new Request(`https://shell.test/api/matrix/v1/companies/${COMPANY}/bot-profile/handle/check?handle=evelyn_bot`),
      COMPANY,
    );
    expect(checked.status).toBe(200);
    expect((await checked.json()).available).toBe(true);
  });

  it.each([["alias_reserved", "handle_reserved"], ["alias_unavailable", "handle_unavailable"]])(
    "keeps the %s refusal through the Shell RPC adapter",
    async (message, code) => {
      const handler = companyBotHandleNative(async name => {
        throw domainRpcError(name, { code: "PT409", message, details: "ignored" });
      }, () => true);
      const response = await handler(actor, jsonReq("https://shell.test/handle", {
        schemaVersion: 1, requestId: REQUEST_ID, handle: "evelyn_bot",
      }), COMPANY);
      expect(response.status).toBe(409);
      expect(await response.json()).toEqual({ schemaVersion: 1, error: { code } });
    },
  );
});

describe("company-workspace/1.12 create-with-bot", () => {
  it("routes Atum-Company-Wire: 1.12 on create to company_workspace_create_v12 and refuses non-create routes", async () => {
    const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
    const workspace = matrixCompanyWorkspace(
      async (name, args) => {
        calls.push({ name, args });
        return {
          schemaVersion: 2,
          company: { id: COMPANY, displayName: "SKINEXA", role: "admin", authorityGeneration: 1 },
          members: [{ memberRef: "A".repeat(43), role: "admin", state: "active", self: true, handle: "minh", displayName: "Minh" }],
          projects: [],
          defaultChannelId: CHANNEL_ID,
          bot: {
            displayName: "Evelyn",
            isNamed: true,
            handle: "evelyn_bot",
            handleStatus: "pending",
            avatarMxc: "mxc://atumplatform.com/Evelyn01",
            profileRevision: 1,
          },
        };
      },
      true,
    );

    const created = await workspace(
      actor,
      jsonReq("https://shell.test/api/matrix/v1/companies", {
        requestId: REQUEST_ID,
        displayName: "SKINEXA",
        bot: { displayName: "Evelyn", handle: "@evelyn_bot", avatarMxc: "mxc://atumplatform.com/Evelyn01" },
      }, { "Atum-Company-Wire": "1.12" }),
      { kind: "company", action: "create" },
    );
    expect(created.status).toBe(200);
    expect(created.headers.get("Vary")).toBe("Atum-Company-Wire");
    expect((await created.json()).bot).toEqual({
      displayName: "Evelyn",
      isNamed: true,
      handle: "evelyn_bot",
      handleStatus: "pending",
      avatarMxc: "mxc://atumplatform.com/Evelyn01",
      profileRevision: 1,
    });
    expect(calls[0]!.name).toBe("company_workspace_create_v12");

    // 1.12 is refused before RPC on non-create routes.
    const refusedRead = await workspace(
      actor,
      new Request(`https://shell.test/api/matrix/v1/companies/${COMPANY}`, {
        headers: { "Atum-Company-Wire": "1.12" },
      }),
      { kind: "company", action: "read", id: COMPANY },
    );
    expect(refusedRead.status).toBe(400);
    expect(calls).toHaveLength(1);
  });
});

describe("controller bot-definition head/body read and reconcile", () => {
  it("does not report success when Matrix writes have no completion receipt", async () => {
    const reconcile = companyBotReconcileController(async name => {
      if (name === "company_bot_profile_reconcile_complete") return null;
      return {
        schemaVersion: 1, companyId: COMPANY, profileRevision: 2, reconciledProfileRevision: 1,
        needsReconcile: true, displayName: "Evelyn", avatarMxc: null, handle: null,
        targets: [{ kind: "shared", agentPrincipal: AGENT_PRINCIPAL, issuer: actor.issuer,
          masUser: "01MASSHARED000000000000001", matrixUser: "@agent:atumplatform.com" }],
      };
    }, { updateAgentProfile: async () => {} }, () => true);
    const response = await reconcile(jsonReq("https://shell.test/reconcile",
      { schemaVersion: 1, companyId: COMPANY }, controllerHeaders()), "reconcile");
    expect(response.status).toBe(503);
  });
  it("serves cheap head reads and body reads keyed by (companyId, definitionRevision)", async () => {
    const handler = companyBotDefinitionController(async (_name, args) => {
      const base = {
        schemaVersion: 1,
        companyId: COMPANY,
        companyName: "SKINEXA",
        displayName: "Evelyn",
        profileRevision: 3,
        definitionRevision: 2,
        enabled: true,
      };
      return args.p_include_body ? { ...base, definition: sampleDefinition } : base;
    }, () => true);

    const headRes = await handler(
      jsonReq(`https://shell.test/api/matrix/v1/cloud/controller/company-ai/executors/${EXECUTOR}/bot-definition`,
        { schemaVersion: 1, includeBody: false }, controllerHeaders()),
      EXECUTOR,
    );
    expect(headRes.status).toBe(200);
    const head = await headRes.json();
    expect(head.companyId).toBe(COMPANY);
    expect(head.definitionRevision).toBe(2);
    expect("definition" in head).toBe(false);

    const bodyRes = await handler(
      jsonReq(`https://shell.test/api/matrix/v1/cloud/controller/company-ai/executors/${EXECUTOR}/bot-definition`,
        { schemaVersion: 1, includeBody: true }, controllerHeaders()),
      EXECUTOR,
    );
    expect(bodyRes.status).toBe(200);
    const body = await bodyRes.json();
    expect(body.definition.soul).toBe("You are Evelyn for Skinexa.");
  });

  it("reconciles shared and private agent profiles via real Shell -> MAS/Synapse wire bytes and revokes ephemeral sessions", async () => {
    const wireLog: Array<{ url: string; method: string; auth?: string | null; body: string | null }> = [];
    const masConfig: MatrixAuthorityConfig = {
      issuer: "https://auth.atumplatform.com/",
      nativeClientId: "native",
      introspectionClientId: "reader",
      introspectionClientSecret: "reader-secret",
      operatorClientId: "operator",
      operatorClientSecret: "operator-secret",
      adminBaseUrl: "https://auth-service.atumplatform.com/",
      profileBaseUrl: "https://chat.atumplatform.com",
    };

    let sessionSeq = 0;
    const mockFetch: typeof fetch = async (input, init) => {
      const url = String(input);
      const method = init?.method ?? "GET";
      const headers = new Headers(init?.headers);
      const body = typeof init?.body === "string" ? init.body : null;
      wireLog.push({ url, method, auth: headers.get("authorization"), body });

      if (url === "https://auth.atumplatform.com/.well-known/openid-configuration") {
        return new Response(JSON.stringify({
          issuer: "https://auth.atumplatform.com/",
          token_endpoint: "https://auth.atumplatform.com/oauth2/token",
          introspection_endpoint: "https://auth.atumplatform.com/oauth2/introspect",
        }), { status: 200, headers: { "content-type": "application/json" } });
      }
      if (url === "https://auth.atumplatform.com/oauth2/token") {
        return new Response(JSON.stringify({
          access_token: "mas-operator-token",
          token_type: "Bearer",
          expires_in: 300,
        }), { status: 200, headers: { "content-type": "application/json" } });
      }
      if (url === "https://auth-service.atumplatform.com/api/admin/v1/personal-sessions" && method === "POST") {
        sessionSeq += 1;
        return new Response(JSON.stringify({
          data: {
            type: "personal-session",
            id: `SESS0${sessionSeq}`,
            attributes: { access_token: `ephemeral-matrix-token-${sessionSeq}` },
          },
        }), { status: 200, headers: { "content-type": "application/json" } });
      }
      if (url.startsWith("https://auth-service.atumplatform.com/api/admin/v1/personal-sessions/") && url.endsWith("/revoke")) {
        return new Response(JSON.stringify({ data: { type: "personal-session", id: url.split("/").at(-2) } }), {
          status: 200, headers: { "content-type": "application/json" },
        });
      }
      if (url.startsWith("https://chat.atumplatform.com/_matrix/client/v3/profile/") && method === "PUT") {
        return new Response(JSON.stringify({}), { status: 200, headers: { "content-type": "application/json" } });
      }
      return new Response("not found", { status: 404 });
    };

    const mas = masAuthority(masConfig, { pooledFetch: mockFetch, freshFetch: mockFetch, synapseFetch: mockFetch });
    const rpcCalls: string[] = [];
    const reconcile = companyBotReconcileController(
      async (name, args) => {
        rpcCalls.push(name);
        if (name === "company_bot_profile_reconcile_plan") {
          return {
            schemaVersion: 1,
            companyId: COMPANY,
            profileRevision: 4,
            reconciledProfileRevision: 2,
            needsReconcile: true,
            displayName: "Evelyn",
            avatarMxc: "mxc://atumplatform.com/EvelynPortrait01",
            handle: "evelyn_bot",
            targets: [
              {
                kind: "shared",
                agentPrincipal: AGENT_PRINCIPAL,
                issuer: "https://auth.atumplatform.com/",
                masUser: "01MASSHARED000000000000001",
                matrixUser: "@agent-0123456789abcdef0123:atumplatform.com",
              },
              {
                kind: "private",
                agentPrincipal: PRIV_AGENT_PRINCIPAL,
                issuer: "https://auth.atumplatform.com/",
                masUser: "01MASPRIV00000000000000002",
                matrixUser: "@agent-fedcba9876543210fedc:atumplatform.com",
              },
            ],
          };
        }
        if (name === "company_bot_profile_reconcile_complete") {
          expect(args.p_applied_revision).toBe(4);
          expect(args.p_applied_agents).toEqual([AGENT_PRINCIPAL, PRIV_AGENT_PRINCIPAL]);
          return {
            schemaVersion: 1,
            companyId: COMPANY,
            profileRevision: 4,
            reconciledProfileRevision: 4,
            applied: true,
            handle: "evelyn_bot",
          };
        }
        throw new Error(`unexpected rpc ${name}`);
      },
      mas,
      () => true,
    );

    const res = await reconcile(
      jsonReq("https://shell.test/api/matrix/v1/cloud/controller/company-ai/bot-profile-reconcile",
        { schemaVersion: 1, companyId: COMPANY }, controllerHeaders()),
      "reconcile",
    );
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({
      schemaVersion: 1,
      companyId: COMPANY,
      profileRevision: 4,
      reconciledProfileRevision: 4,
      applied: true,
      targetsUpdated: 2,
      handle: "evelyn_bot",
    });
    expect(rpcCalls).toEqual(["company_bot_profile_reconcile_plan", "company_bot_profile_reconcile_complete"]);

    // Verify exact real-bytes HTTP seam calls:
    // Both shared and private agents had personal sessions created, displayname + avatar_url PUT, and sessions revoked!
    const profilePuts = wireLog.filter(entry => entry.url.includes("/_matrix/client/v3/profile/"));
    expect(profilePuts).toEqual([
      {
        url: "https://chat.atumplatform.com/_matrix/client/v3/profile/%40agent-0123456789abcdef0123%3Aatumplatform.com/displayname",
        method: "PUT",
        auth: "Bearer ephemeral-matrix-token-1",
        body: JSON.stringify({ displayname: "Evelyn" }),
      },
      {
        url: "https://chat.atumplatform.com/_matrix/client/v3/profile/%40agent-0123456789abcdef0123%3Aatumplatform.com/avatar_url",
        method: "PUT",
        auth: "Bearer ephemeral-matrix-token-1",
        body: JSON.stringify({ avatar_url: "mxc://atumplatform.com/EvelynPortrait01" }),
      },
      {
        url: "https://chat.atumplatform.com/_matrix/client/v3/profile/%40agent-fedcba9876543210fedc%3Aatumplatform.com/displayname",
        method: "PUT",
        auth: "Bearer ephemeral-matrix-token-2",
        body: JSON.stringify({ displayname: "Evelyn" }),
      },
      {
        url: "https://chat.atumplatform.com/_matrix/client/v3/profile/%40agent-fedcba9876543210fedc%3Aatumplatform.com/avatar_url",
        method: "PUT",
        auth: "Bearer ephemeral-matrix-token-2",
        body: JSON.stringify({ avatar_url: "mxc://atumplatform.com/EvelynPortrait01" }),
      },
    ]);

    const revokes = wireLog.filter(entry => entry.url.endsWith("/revoke"));
    expect(revokes.map(r => r.url)).toEqual([
      "https://auth-service.atumplatform.com/api/admin/v1/personal-sessions/SESS01/revoke",
      "https://auth-service.atumplatform.com/api/admin/v1/personal-sessions/SESS02/revoke",
    ]);
  });

  it("clears a null avatar with the required avatar_url key, then revokes the session", async () => {
    const wire: Array<{ url: string; method: string | undefined; body: string | undefined }> = [];
    const masConfig: MatrixAuthorityConfig = {
      issuer: "https://auth.atumplatform.com/",
      nativeClientId: "native",
      introspectionClientId: "reader",
      introspectionClientSecret: "reader-secret",
      operatorClientId: "operator",
      operatorClientSecret: "operator-secret",
      adminBaseUrl: "https://auth-service.atumplatform.com/",
      profileBaseUrl: "https://chat.atumplatform.com",
    };
    const mockFetch: typeof fetch = async (input, init) => {
      const url = String(input);
      wire.push({ url, method: init?.method, body: typeof init?.body === "string" ? init.body : undefined });
      if (url.endsWith("/.well-known/openid-configuration")) {
        return new Response(JSON.stringify({
          issuer: "https://auth.atumplatform.com/",
          token_endpoint: "https://auth.atumplatform.com/oauth2/token",
          introspection_endpoint: "https://auth.atumplatform.com/oauth2/introspect",
        }), { status: 200, headers: { "content-type": "application/json" } });
      }
      if (url.endsWith("/oauth2/token")) {
        return new Response(JSON.stringify({ access_token: "op", token_type: "Bearer", expires_in: 300 }), {
          status: 200, headers: { "content-type": "application/json" },
        });
      }
      if (url.endsWith("/api/admin/v1/personal-sessions") && init?.method === "POST") {
        return new Response(JSON.stringify({
          data: { type: "personal-session", id: "SESSNULL", attributes: { access_token: "tok" } },
        }), { status: 200, headers: { "content-type": "application/json" } });
      }
      if (url.endsWith("/revoke")) {
        return new Response(JSON.stringify({ data: { type: "personal-session", id: "SESSNULL" } }), {
          status: 200, headers: { "content-type": "application/json" },
        });
      }
      if (url.endsWith("/displayname")) return new Response("{}", { status: 200 });
      if (url.endsWith("/avatar_url")) {
        // Synapse refuses a body without the avatar_url key (M_MISSING_PARAM).
        const body = JSON.parse(String(init?.body ?? "{}")) as Record<string, unknown>;
        return new Response("{}", { status: typeof body.avatar_url === "string" ? 200 : 400 });
      }
      return new Response("not found", { status: 404 });
    };

    const mas = masAuthority(masConfig, { pooledFetch: mockFetch, freshFetch: mockFetch, synapseFetch: mockFetch });
    await expect(mas.updateAgentProfile!({
      issuer: "https://auth.atumplatform.com/",
      masUser: "01MASNULL00000000000000001",
      matrixUser: "@agent-0123456789abcdef0123:atumplatform.com",
      displayName: "Evelyn",
      avatarMxc: null,
    })).resolves.toBeUndefined();
    expect(wire.filter(entry => entry.url.endsWith("/avatar_url")).map(entry => entry.body))
      .toEqual([JSON.stringify({ avatar_url: "" })]);
    expect(wire.filter(entry => entry.url.endsWith("/revoke")).map(entry => entry.url))
      .toEqual(["https://auth-service.atumplatform.com/api/admin/v1/personal-sessions/SESSNULL/revoke"]);
  });

  it("revokes ephemeral MAS session even when Synapse profile PUT fails midway", async () => {
    const revokes: string[] = [];
    const masConfig: MatrixAuthorityConfig = {
      issuer: "https://auth.atumplatform.com/",
      nativeClientId: "native",
      introspectionClientId: "reader",
      introspectionClientSecret: "reader-secret",
      operatorClientId: "operator",
      operatorClientSecret: "operator-secret",
      adminBaseUrl: "https://auth-service.atumplatform.com/",
      profileBaseUrl: "https://chat.atumplatform.com",
    };
    const mockFetch: typeof fetch = async (input, init) => {
      const url = String(input);
      if (url.endsWith("/.well-known/openid-configuration")) {
        return new Response(JSON.stringify({
          issuer: "https://auth.atumplatform.com/",
          token_endpoint: "https://auth.atumplatform.com/oauth2/token",
          introspection_endpoint: "https://auth.atumplatform.com/oauth2/introspect",
        }), { status: 200, headers: { "content-type": "application/json" } });
      }
      if (url.endsWith("/oauth2/token")) {
        return new Response(JSON.stringify({ access_token: "op", token_type: "Bearer", expires_in: 300 }), {
          status: 200, headers: { "content-type": "application/json" },
        });
      }
      if (url.endsWith("/api/admin/v1/personal-sessions") && init?.method === "POST") {
        return new Response(JSON.stringify({
          data: { type: "personal-session", id: "SESSFAIL", attributes: { access_token: "tok" } },
        }), { status: 200, headers: { "content-type": "application/json" } });
      }
      if (url.endsWith("/revoke")) {
        revokes.push(url);
        return new Response(JSON.stringify({ data: { type: "personal-session", id: "SESSFAIL" } }), {
          status: 200, headers: { "content-type": "application/json" },
        });
      }
      if (url.endsWith("/displayname")) return new Response("{}", { status: 200 });
      if (url.endsWith("/avatar_url")) return new Response("boom", { status: 500 });
      return new Response("not found", { status: 404 });
    };

    const mas = masAuthority(masConfig, { pooledFetch: mockFetch, freshFetch: mockFetch, synapseFetch: mockFetch });
    await expect(mas.updateAgentProfile!({
      issuer: "https://auth.atumplatform.com/",
      masUser: "01MASFAIL00000000000000001",
      matrixUser: "@agent-0123456789abcdef0123:atumplatform.com",
      displayName: "Evelyn",
      avatarMxc: null,
    })).rejects.toThrow();
    expect(revokes).toEqual(["https://auth-service.atumplatform.com/api/admin/v1/personal-sessions/SESSFAIL/revoke"]);
  });
});
