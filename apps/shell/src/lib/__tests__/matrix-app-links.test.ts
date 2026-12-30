// @vitest-environment node
import { afterEach, describe, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));
import { AsyncLocalStorage } from "node:async_hooks";
import type { AppRouteRouteHandlerContext, AppRouteUserlandModule } from "next/dist/server/route-modules/app-route/module";
import { matrixAppLinks } from "../matrix-app-links";
import { registrationFixture } from "./registration-fixture";
import type { AppRegistrationResolution } from "../app-registration";
import { matrixDomainHandler, type MatrixResource } from "../matrix-authority";
import { matrixAppLinkingEnabled } from "../matrix-link-initiation";
import { linkInitiationTokenHash } from "../link-initiation";
import { isMatrixLinkReturnUri, isMatrixLinkReturnUrl } from "../matrix-link-return";

const principal = "13600000-0000-4000-8000-000000000001";
const initiation_id = "13600000-0000-4000-8000-000000000002";
const appId = "00000000-0000-4000-8000-000000000002";
const owner = { principal, issuer: "https://mas.example/", subject: "native-subject" };
const redirect_uri = `http://127.0.0.1:54321/atum/app-link/${"P".repeat(43)}`;
const ios_redirect_uri = `https://api.atumplatform.com/atum/app-link/${"I".repeat(43)}`;
const return_code = "C".repeat(43);
function fixture(enabled = true, ready = true, deliverLifecycleSoon = vi.fn(), transport: "desktop" | "ios" = "desktop") {
  const rpc = vi.fn(async (name: string): Promise<Record<string, unknown>> => {
    if (name === "matrix_resolve_principal") return owner;
    if (name === "matrix_issue_app_link_initiation_v2") return { initiation_id };
    if (name === "matrix_confirm_app_link" || name === "matrix_confirm_app_link_guarded")
      return { installation_id: appId, redeemed_at: new Date().toISOString(), claim_id: "private" };
    if (name === "matrix_app_link_status") return { step: "awaiting_confirmation", initiation_id };
    if (name === "matrix_app_connection_state") return { state: "unlinked", connection_required: true, available: true, readiness: "not_linked", cleanup: "pending" };
    return { state: "unlinked" };
  });
  const resolve = vi.fn(async (): Promise<AppRegistrationResolution> => ready
    ? registrationFixture("moon") as AppRegistrationResolution : { status: "feature_unavailable" });
  const app = matrixAppLinks(rpc, resolve, () => enabled, slug => slug === "moon" ? appId : null, deliverLifecycleSoon);
  const introspect = vi.fn(async () => ({ active: true, client_id: transport === "ios" ? "ios" : "native", token_type: "access_token", scope: "openid",
    sub: owner.subject, exp: Date.now()/1000+600, nbf: Date.now()/1000-1 }));
  const handle = matrixDomainHandler({ issuer: owner.issuer, nativeClientId: "native", iosDomainClientId: "ios" },
    { introspect, session: vi.fn(), agentUser: vi.fn(), userStatus: vi.fn() }, rpc, app);
  const call = (action: "connection" | "connect" | "confirm" | "disconnect", input?: unknown, headers = {}) => handle(new Request("https://atum.example/api/matrix/v1/apps/moon/connect", {
    method: action === "connection" ? "GET" : "POST", headers: { authorization: "Bearer native", "content-type": "application/json", ...headers },
    ...(action === "connection" ? {} : { body: JSON.stringify(input) }),
  }), { kind: "app", slug: "moon", action } as MatrixResource);
  return { rpc, resolve, call, introspect, deliverLifecycleSoon };
}

describe("Matrix native app consent", () => {
  afterEach(() => vi.unstubAllEnvs());
  it("keeps native app consent independently dark until all activation gates are explicitly enabled", () => {
    vi.stubEnv("ATUM_MATRIX_DOMAIN_ENABLED", "true");
    vi.stubEnv("ATUM_LINK_INITIATION_ENABLED", "true");
    vi.stubEnv("ATUM_MATRIX_APP_LINKS_ENABLED", "");
    expect(matrixAppLinkingEnabled()).toBe(false);
    vi.stubEnv("ATUM_MATRIX_APP_LINKS_ENABLED", "true");
    expect(matrixAppLinkingEnabled()).toBe(true);
    for (const flag of ["ATUM_MATRIX_DOMAIN_ENABLED", "ATUM_LINK_INITIATION_ENABLED", "ATUM_MATRIX_APP_LINKS_ENABLED"]) {
      vi.stubEnv(flag,"false"); expect(matrixAppLinkingEnabled()).toBe(false); vi.stubEnv(flag,"true");
    }
  });
  it("starts with separate ticket and attempt, accepting only a native loopback return", async () => {
    vi.stubEnv("ATUM_CLAIM_REDEMPTION_URL", "https://atum.example/link/claim");
    const f=fixture(); const response=await f.call("connect", {redirect_uri});
    expect(response.status, JSON.stringify(f.rpc.mock.calls)).toBe(200);
    const body=await response.json(); const url=new URL(body.authorize_url);
    expect(url.origin+url.pathname).toBe("https://atum.example/link/start");
    expect(url.searchParams.get("t")).toHaveLength(43); expect(url.searchParams.get("a")).toHaveLength(43);
    expect(url.searchParams.get("t")).not.toBe(url.searchParams.get("a"));
    expect(f.rpc).toHaveBeenCalledWith("matrix_issue_app_link_initiation_v2", expect.objectContaining({
      target_principal: principal, target_app_id: appId, candidate_origin: "desktop", ticket_ttl_seconds: 120,
      candidate_redirect_uri: redirect_uri,
    }));
    expect(JSON.stringify(f.rpc.mock.calls)).not.toContain(url.searchParams.get("t"));
    expect(body.initiation_id).toBe(initiation_id);
  });
  it("binds each admitted client to its own stored return transport", async () => {
    vi.stubEnv("ATUM_CLAIM_REDEMPTION_URL", "https://atum.example/link/claim");
    const ios = fixture(true, true, vi.fn(), "ios");
    const iosResponse = await ios.call("connect", { redirect_uri: ios_redirect_uri });
    expect(iosResponse.status, JSON.stringify(ios.rpc.mock.calls)).toBe(200);
    expect(ios.rpc).toHaveBeenCalledWith("matrix_issue_app_link_initiation_v2", expect.objectContaining({
      candidate_origin: "ios", candidate_redirect_uri: ios_redirect_uri,
    }));
    expect((await fixture(true, true, vi.fn(), "ios").call("connect", { redirect_uri })).status).toBe(400);
    expect((await fixture().call("connect", { redirect_uri: ios_redirect_uri })).status).toBe(400);
  });
  it("requires a real MAS bearer and ignores legacy cookies before touching app authority", async () => {
    for (const headers of [{ authorization: "", cookie: "session=legacy" }, { origin: "https://atum.example" }]) {
      const f=fixture(); expect((await f.call("confirm", { initiation_id, confirmation: true }, headers)).status).toBe(headers.authorization === "" ? 401 : 403);
      expect(f.rpc).not.toHaveBeenCalled(); expect(f.introspect).not.toHaveBeenCalled();
    }
  });
  it("confirmation is exact, explicit, principal-owned and never claims provider readiness", async () => {
    const f=fixture(); const response=await f.call("confirm", { initiation_id, return_code, confirmation: true });
    expect(response.status).toBe(200); expect(await response.json()).toEqual({ status: "confirmed" });
    expect(f.rpc).toHaveBeenCalledWith("matrix_confirm_app_link", { target_principal: principal, target_app_id: appId, target_initiation_id: initiation_id,
      candidate_return_code_hash: linkInitiationTokenHash(return_code) });
    expect(JSON.stringify(f.rpc.mock.calls)).not.toContain(return_code);
    expect(f.introspect).toHaveBeenCalledTimes(1);
    for (const input of [{ initiation_id }, { initiation_id, confirmation: false }, { initiation_id, confirmation: true, principal },
      { initiation_id, confirmation: true, claim_id: initiation_id }, { initiation_id: "bad", confirmation: true }]) {
      const denied=fixture(); expect((await denied.call("confirm", input)).status).toBe(400);
      expect(denied.rpc.mock.calls.map(c=>c[0])).toEqual(["matrix_resolve_principal"]);
    }
  });
  it("guarded auto-confirm transports both assertions and lets SQL re-read their authority", async () => {
    const f = fixture(true, true, vi.fn(), "ios");
    const response = await f.call("confirm", {
      initiation_id, return_code, confirmation: true,
      consent_provenance: {
        chat: { state: "accepted", disclosure_version: 3 },
        exact_pair: { state: "accepted", source: "provider_page" },
      },
    });
    expect(response.status).toBe(200);
    expect(f.rpc).toHaveBeenCalledWith("matrix_confirm_app_link_guarded", {
      target_principal: principal, target_app_id: appId, target_initiation_id: initiation_id,
      candidate_return_code_hash: linkInitiationTokenHash(return_code), candidate_origin: "ios",
      candidate_disclosure_version: 3, candidate_exact_pair_source: "provider_page",
    });
    expect(f.rpc.mock.calls.map(call => call[0])).not.toContain("matrix_confirm_app_link");

    for (const consent_provenance of [
      { exact_pair: { state: "accepted", source: "provider_page" } },
      { chat: { state: "accepted", disclosure_version: 3 } },
      { chat: { state: "accepted", disclosure_version: 3 }, exact_pair: { state: "accepted", source: "callback" } },
    ]) {
      const denied = fixture(true, true, vi.fn(), "ios");
      expect((await denied.call("confirm", { initiation_id, return_code, confirmation: true, consent_provenance })).status).toBe(400);
      expect(denied.rpc.mock.calls.map(call => call[0])).toEqual(["matrix_resolve_principal"]);
    }
  });
  it("status remains separate from grant mutation, returns no claim or token, and is not cached", async () => {
    const f=fixture(); const response=await f.call("connection");
    expect(response.status).toBe(200); expect(response.headers.get("cache-control")).toBe("no-store");
    expect(await response.text()).not.toMatch(/claim_id|token|private/);
    expect(f.rpc.mock.calls.map(c=>c[0])).toEqual(["matrix_resolve_principal", "matrix_app_connection_state", "matrix_app_link_status"]);
  });
  it("disabled apps still allow withdrawal, with no active registration or launch prerequisite", async () => {
    const f=fixture(true,false); expect((await f.call("disconnect", {})).status).toBe(200);
    expect(f.resolve).not.toHaveBeenCalled();
    expect(f.rpc).toHaveBeenCalledWith("matrix_member_disconnect_app_account", { target_principal: principal, target_app_id: appId });
  });
  it("rollback stops enrollment but preserves withdrawal and cleanup reads", async () => {
    for (const action of ["disconnect", "connection"] as const) {
      const f=fixture(false,false);
      expect((await f.call(action, {})).status).toBe(200);
      expect(f.resolve).not.toHaveBeenCalled();
    }
    for (const action of ["connect", "confirm"] as const) expect((await fixture(false).call(action, {})).status).toBe(503);
  });
  it("strict empty start/disconnect bodies are enforced", async () => {
    for (const action of ["connect", "disconnect"] as const) expect((await fixture().call(action,{ principal })).status).toBe(400);
  });
  it("projects linked state without internal identities, epochs or reasons", async () => {
    const f=fixture(); const original=f.rpc.getMockImplementation()!;
    f.rpc.mockImplementation(async name => name === "matrix_app_connection_state" ? {
      state: "linked", connection_required: true, available: true, readiness: "ready",
      installation_id: appId, pairwise_subject: "private", link_epoch: 7, reason: "internal",
    } : original(name));
    const response=await f.call("connection");
    expect(response.status).toBe(200);
    expect((await response.json()).connection).toEqual({ state: "linked", connectionRequired: true, available: true, readiness: "ready" });
  });
  it("projects withdrawal and collapses all internal unavailable reasons", async () => {
    for (const action of ["connection", "disconnect"] as const) {
      for (const reason of ["identity_inconsistent", "principal_busy", "authority_transition_failed"]) {
        const f=fixture(); const original=f.rpc.getMockImplementation()!;
        f.rpc.mockImplementation(async name => name === "matrix_resolve_principal" ? original(name) : { state: "unavailable", reason });
        const response=await f.call(action,{});
        expect(response.status).toBe(503); expect(await response.json()).toEqual({error:"matrix_503"});
      }
    }
    const f=fixture(); const original=f.rpc.getMockImplementation()!;
    f.rpc.mockImplementation(async name => name === "matrix_resolve_principal" ? original(name) : { state: "unlinked", reason: "internal", installation_id: appId });
    expect(await (await f.call("disconnect",{})).json()).toEqual({ state: "unlinked" });
  });
  it("rejects ambiguous redirects and preserves exact desktop and iOS return grammar", async () => {
    const invalid = [redirect_uri.replace("127.0.0.1","localhost"),redirect_uri.replace("127.0.0.1","127.0.0.1.evil"),
      redirect_uri.replace("http:","https:"),redirect_uri.replace(":54321",":65536"),redirect_uri.replace(":54321",":1023"),
      redirect_uri.replace(":54321",":054321"),redirect_uri.replace(":54321",""),`${redirect_uri}?x=1`,`${redirect_uri}#code`,
      redirect_uri.replace("127.0.0.1","user@127.0.0.1"),redirect_uri.replace("127.0.0.1","2130706433"),"bad",null];
    for (const uri of invalid) {
      expect(isMatrixLinkReturnUri(uri),String(uri)).toBe(false);
      const f=fixture(); expect((await f.call("connect",{redirect_uri:uri})).status).toBe(400);
      expect(f.rpc.mock.calls.map(c=>c[0])).toEqual(["matrix_resolve_principal"]);
    }
    expect(isMatrixLinkReturnUri(redirect_uri)).toBe(true);
    expect(isMatrixLinkReturnUri(ios_redirect_uri)).toBe(true);
    const url=`${redirect_uri}?code=${return_code}&initiation_id=${initiation_id}`;
    expect(isMatrixLinkReturnUrl(url)).toBe(true);
    for (const bad of [`${url}&code=${return_code}`,`${url}&extra=1`,`${url}#x`,url.replace("127.0.0.1","evil.test"),
      url.replace("127.0.0.1","u@127.0.0.1"),url.replace("127.0.0.1","2130706433"),null])
      expect(isMatrixLinkReturnUrl(bad)).toBe(false);
    const iosUrl = `${ios_redirect_uri}?code=${return_code}&initiation_id=${initiation_id}`;
    expect(isMatrixLinkReturnUrl(iosUrl)).toBe(true);
    expect(isMatrixLinkReturnUrl(`${ios_redirect_uri}?initiation_id=${initiation_id}&code=${return_code}`)).toBe(false);
    expect(isMatrixLinkReturnUrl(iosUrl.replace(initiation_id, "ABCDEF00-0000-4000-8000-000000000002"))).toBe(false);
  });
  it("a committed confirm starts its lifecycle delivery once, after the link is written", async () => {
    const f=fixture(); const response=await f.call("confirm", { initiation_id, return_code, confirmation: true });
    expect(response.status).toBe(200); expect(await response.json()).toEqual({ status: "confirmed" });
    expect(f.deliverLifecycleSoon).toHaveBeenCalledTimes(1);
    const confirmCall=f.rpc.mock.calls.findIndex(c=>c[0]==="matrix_confirm_app_link");
    expect(f.deliverLifecycleSoon.mock.invocationCallOrder[0]).toBeGreaterThan(f.rpc.mock.invocationCallOrder[confirmCall]!);
  });
  it("a refused or unconfirmed link queues nothing to deliver", async () => {
    const denied=fixture(); expect((await denied.call("confirm", { initiation_id, confirmation: true })).status).toBe(400);
    expect(denied.deliverLifecycleSoon).not.toHaveBeenCalled();
    const failed=fixture(); const original=failed.rpc.getMockImplementation()!;
    failed.rpc.mockImplementation(async name => name === "matrix_confirm_app_link" ? {} : original(name));
    expect((await failed.call("confirm", { initiation_id, return_code, confirmation: true })).status).toBe(503);
    expect(failed.deliverLifecycleSoon).not.toHaveBeenCalled();
    for (const action of ["connect", "connection"] as const) {
      const f=fixture(); await f.call(action, action === "connect" ? { redirect_uri } : undefined);
      expect(f.deliverLifecycleSoon).not.toHaveBeenCalled();
    }
  });
  it("withdrawal starts cleanup delivery only when an unlink was recorded", async () => {
    const unlinked=fixture(); expect(await (await unlinked.call("disconnect", {})).json()).toEqual({ state: "unlinked" });
    expect(unlinked.deliverLifecycleSoon).toHaveBeenCalledTimes(1);
    const never=fixture(); const original=never.rpc.getMockImplementation()!;
    never.rpc.mockImplementation(async name => name === "matrix_member_disconnect_app_account" ? { state: "never_linked" } : original(name));
    expect(await (await never.call("disconnect", {})).json()).toEqual({ state: "never_linked" });
    expect(never.deliverLifecycleSoon).not.toHaveBeenCalled();
  });
  it("a delivery that cannot be scheduled never fails the committed confirm or withdrawal", async () => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    const throwing=() => { throw new Error("after() unavailable"); };
    const confirmed=fixture(true, true, vi.fn(throwing));
    const response=await confirmed.call("confirm", { initiation_id, return_code, confirmation: true });
    expect(response.status).toBe(200); expect(await response.json()).toEqual({ status: "confirmed" });
    const withdrawn=fixture(true, true, vi.fn(throwing));
    expect(await (await withdrawn.call("disconnect", {})).json()).toEqual({ state: "unlinked" });
  });

  it("admits iOS domain and combined clients to disconnect and enforces 401/400 refusals", async () => {
    const iosCombined = "01MDQW96M08CJ0D1ZS9C69PAMX";
    const makeHandler = (token: Record<string, unknown>, options: { disconnectState?: "unlinked" | "never_linked"; pending?: unknown } = {}) => {
      const deliverLifecycleSoon = vi.fn();
      const rpc = vi.fn(async (name: string): Promise<Record<string, unknown>> => {
        if (name === "matrix_resolve_principal") return owner;
        if (name === "matrix_member_disconnect_app_account") return { state: options.disconnectState ?? "unlinked" };
        if (name === "matrix_app_proxy_revocations") {
          if (options.pending instanceof Error) throw options.pending;
          return (options.pending ?? { executors: [], knownPending: 0, unknownPending: 0 }) as Record<string, unknown>;
        }
        throw new Error(`unexpected rpc ${name}`);
      });
      const app = matrixAppLinks(rpc, vi.fn(), () => true, slug => slug === "moon" ? appId : null, deliverLifecycleSoon);
      const appProxies = {
        enabled: () => false,
        knownAppId: (slug: string) => slug === "moon" ? appId : null,
        resolveVersion: async () => null,
        turn: async () => { throw new Error("unused"); },
      };
      const handle = matrixDomainHandler(
        { issuer: owner.issuer, nativeClientId: "native", iosDomainClientId: "ios", iosCombinedClientId: iosCombined },
        { introspect: vi.fn(async () => token), session: vi.fn(), agentUser: vi.fn(), userStatus: vi.fn() },
        rpc, app, undefined, appProxies,
      );
      return { handle, rpc, deliverLifecycleSoon };
    };

    const now = Math.floor(Date.now() / 1000);
    const baseClaims = { active: true, token_type: "access_token", sub: owner.subject, exp: now + 600, nbf: now - 1 };
    const iosTokens = [
      { ...baseClaims, client_id: "ios", scope: "openid" },
      { ...baseClaims, client_id: iosCombined, scope: "openid urn:atum:account urn:matrix:client:api:* urn:matrix:client:device:IOSCOMBINED1" },
    ];
    for (const token of iosTokens) {
      const ok = makeHandler(token);
      const res = await ok.handle(new Request("https://atum.example/api/matrix/v1/apps/moon/disconnect", {
        method: "POST", headers: { authorization: "Bearer ios-token", "content-type": "application/json" }, body: "{}",
      }), { kind: "app", slug: "moon", action: "disconnect" });
      expect(res.status).toBe(200);
      expect(res.headers.get("cache-control")).toBe("no-store");
      expect(await res.json()).toEqual({ state: "unlinked", proxyCleanup: "complete" });
      expect(ok.rpc).toHaveBeenCalledWith("matrix_member_disconnect_app_account", { target_principal: principal, target_app_id: appId });
      expect(ok.deliverLifecycleSoon).toHaveBeenCalledTimes(1);

      // Non-empty bodies (including owner/principal) and non-objects are refused 400 (matrix-app-links.ts:32,38).
      for (const badBody of [{ owner: principal }, { principal }, { target_principal: principal }, { force: true }, [], null]) {
        const denied = makeHandler(token);
        const badRes = await denied.handle(new Request("https://atum.example/api/matrix/v1/apps/moon/disconnect", {
          method: "POST", headers: { authorization: "Bearer ios-token", "content-type": "application/json" },
          body: JSON.stringify(badBody),
        }), { kind: "app", slug: "moon", action: "disconnect" });
        expect(badRes.status).toBe(400);
        expect(denied.rpc.mock.calls.map(c => c[0])).toEqual(["matrix_resolve_principal"]);
        expect(denied.deliverLifecycleSoon).not.toHaveBeenCalled();
      }

      // Handler-level defense-in-depth (direct matrixDomainHandler invocation with a
      // pre-selected resource): wrong methods are refused 400 before matrixAppLinks
      // (matrix-authority.ts:3795). At the public HTTP route boundary, Next.js returns 405.
      for (const method of ["GET", "DELETE", "PUT"] as const) {
        const denied = makeHandler(token);
        const badMethod = await denied.handle(new Request("https://atum.example/api/matrix/v1/apps/moon/disconnect", {
          method, headers: { authorization: "Bearer ios-token" },
        }), { kind: "app", slug: "moon", action: "disconnect" });
        expect(badMethod.status).toBe(400);
        expect(denied.rpc.mock.calls.map(c => c[0])).toEqual(["matrix_resolve_principal"]);
      }
    }

    // Unauthorized clients (iOS Matrix, browser, dynamic) get 401 before principal resolution.
    for (const client_id of ["01JPHNMXPQ7R8S9T0V2W3X4Y5Z", "01JWEBCXPQ7R8S9T0V2W3X4Y5Z", "01JDYNAM1CREG1STEREDC11ENT"]) {
      const denied = makeHandler({ ...baseClaims, client_id, scope: "openid" });
      const res = await denied.handle(new Request("https://atum.example/api/matrix/v1/apps/moon/disconnect", {
        method: "POST", headers: { authorization: "Bearer bad", "content-type": "application/json" }, body: "{}",
      }), { kind: "app", slug: "moon", action: "disconnect" });
      expect(res.status).toBe(401);
      expect(denied.rpc).not.toHaveBeenCalled();
    }
  });

  it("projects disconnect result shape with state and proxyCleanup across complete, pending, unconfirmed, and never_linked", async () => {
    const baseClaims = { active: true, client_id: "ios", token_type: "access_token", scope: "openid",
      sub: owner.subject, exp: Date.now() / 1000 + 600, nbf: Date.now() / 1000 - 1 };
    const run = async (disconnectRpc: Record<string, unknown>, revocations: unknown) => {
      const deliverLifecycleSoon = vi.fn();
      const rpc = vi.fn(async (name: string): Promise<Record<string, unknown>> => {
        if (name === "matrix_resolve_principal") return owner;
        if (name === "matrix_member_disconnect_app_account") return disconnectRpc;
        if (name === "matrix_app_proxy_revocations") {
          if (revocations instanceof Error) throw revocations;
          return revocations as Record<string, unknown>;
        }
        throw new Error(`unexpected rpc ${name}`);
      });
      const app = matrixAppLinks(rpc, vi.fn(), () => true, slug => slug === "moon" ? appId : null, deliverLifecycleSoon);
      const appProxies = {
        enabled: () => false,
        knownAppId: (slug: string) => slug === "moon" ? appId : null,
        resolveVersion: async () => null,
        turn: async () => { throw new Error("unused"); },
      };
      const handle = matrixDomainHandler(
        { issuer: owner.issuer, nativeClientId: "native", iosDomainClientId: "ios" },
        { introspect: vi.fn(async () => baseClaims), session: vi.fn(), agentUser: vi.fn(), userStatus: vi.fn() },
        rpc, app, undefined, appProxies,
      );
      const response = await handle(new Request("https://atum.example/api/matrix/v1/apps/moon/disconnect", {
        method: "POST", headers: { authorization: "Bearer ios-token", "content-type": "application/json" }, body: "{}",
      }), { kind: "app", slug: "moon", action: "disconnect" });
      return { response, body: await response.json(), deliverLifecycleSoon };
    };

    const complete = await run(
      { state: "unlinked", installation_id: appId, pairwise_subject: "ps_secret", link_epoch: 3 },
      { executors: [], knownPending: 0, unknownPending: 0 },
    );
    expect(complete.response.status).toBe(200);
    expect(complete.body).toEqual({ state: "unlinked", proxyCleanup: "complete" });
    expect(complete.deliverLifecycleSoon).toHaveBeenCalledTimes(1);

    const pendingUnknown = await run(
      { state: "unlinked" },
      { executors: [], knownPending: 0, unknownPending: 1 },
    );
    expect(pendingUnknown.response.status).toBe(200);
    expect(pendingUnknown.body).toEqual({ state: "unlinked", proxyCleanup: "pending" });

    const pendingMoreKnown = await run(
      { state: "unlinked" },
      { executors: [], knownPending: 2, unknownPending: 0 },
    );
    expect(pendingMoreKnown.response.status).toBe(200);
    expect(pendingMoreKnown.body).toEqual({ state: "unlinked", proxyCleanup: "pending" });

    vi.spyOn(console, "warn").mockImplementation(() => {});
    const unconfirmed = await run({ state: "unlinked" }, new Error("drain_failed"));
    expect(unconfirmed.response.status).toBe(200);
    expect(unconfirmed.body).toEqual({ state: "unlinked", proxyCleanup: "unconfirmed" });
    expect(unconfirmed.deliverLifecycleSoon).toHaveBeenCalledTimes(1);

    const neverLinked = await run(
      { state: "never_linked" },
      { executors: [], knownPending: 0, unknownPending: 0 },
    );
    expect(neverLinked.response.status).toBe(200);
    expect(neverLinked.body).toEqual({ state: "never_linked", proxyCleanup: "complete" });
    expect(neverLinked.deliverLifecycleSoon).not.toHaveBeenCalled();
  });

  it("answers unsupported HTTP methods with 405 at the Next.js disconnect route boundary", async () => {
    (globalThis as typeof globalThis & { AsyncLocalStorage?: typeof AsyncLocalStorage }).AsyncLocalStorage ??= AsyncLocalStorage;
    const disconnectRoute = await import("@/app/api/matrix/v1/apps/[slug]/disconnect/route");
    const exported = disconnectRoute as Record<string, unknown>;
    expect(typeof exported.POST).toBe("function");
    for (const verb of ["GET", "DELETE", "PUT", "PATCH"] as const) {
      expect(exported[verb], `disconnect/route.ts should not export ${verb}`).toBeUndefined();
    }
    const { NextRequest } = await import("next/server");
    const { AppRouteRouteModule } = await import("next/dist/server/route-modules/app-route/module");
    const routeModule = new AppRouteRouteModule({
      definition: {
        kind: "APP_ROUTE" as never,
        page: "/api/matrix/v1/apps/[slug]/disconnect/route",
        pathname: "/api/matrix/v1/apps/[slug]/disconnect",
        filename: "route.ts",
        bundlePath: "app/api/matrix/v1/apps/[slug]/disconnect/route",
      },
      distDir: ".next",
      relativeProjectDir: ".",
      resolvedPagePath: "route.ts",
      nextConfigOutput: undefined,
      userland: () => disconnectRoute as unknown as AppRouteUserlandModule,
    });
    const context = {
      params: { slug: "moon" },
      prerenderManifest: {
        version: 4, routes: {}, dynamicRoutes: {}, notFoundRoutes: [],
        preview: { previewModeId: "1", previewModeSigningKey: "1", previewModeEncryptionKey: "1" },
      },
      renderOpts: { experimental: {} },
      previewProps: { previewModeId: "1", previewModeSigningKey: "1", previewModeEncryptionKey: "1" },
      sharedContext: { buildId: "test", deploymentId: "test" },
    } as unknown as AppRouteRouteHandlerContext;
    for (const method of ["GET", "DELETE", "PUT", "PATCH"] as const) {
      const response = await routeModule.handle(
        new NextRequest("https://atum.example/api/matrix/v1/apps/moon/disconnect", { method }),
        context,
      );
      expect(response.status, `Next.js disconnect ${method}`).toBe(405);
    }
  });
});
