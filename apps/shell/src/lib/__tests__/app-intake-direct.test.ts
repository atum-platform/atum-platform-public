// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { APP_INTAKE_DIRECT_PROFILE } from "@atum/protocol";
import { POST as verify } from "@/app/api/platform/apps/intake/verify/route";
import { POST as complete } from "@/app/api/platform/apps/intake/complete/route";
import { AppBotError } from "../app-bots/input";
import { appBotsUser } from "../app-bots/user";
import { sha256Hex } from "../app-credentials";
import { appRegistrationDigest, configuredAppRegistration } from "../app-registration";

const state = vi.hoisted(() => ({ rpc: vi.fn(), providerRpc: vi.fn(), from: vi.fn(), upstream: vi.fn(), activeMoonDigest: "" }));
vi.mock("server-only", () => ({}));
vi.mock("@/lib/provider-http", async original => ({
  ...await original<typeof import("@/lib/provider-http")>(), providerFetch: state.upstream,
}));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({ schema: () => ({ from: state.from, rpc: state.providerRpc }) }),
}));

const version = "11111111-1111-4111-8111-111111111111";
const alternateVersion = "11111111-1111-4111-8111-111111111112";
const binding = {
  app_version_id: version,
  initiation_id: "22222222-2222-4222-8222-222222222222",
  link_epoch: 3,
  session_id: "33333333-3333-4333-8333-333333333333",
};
const profile = APP_INTAKE_DIRECT_PROFILE;
const owner = { principal: "55555555-5555-4555-8555-555555555555", subject: "fixture-owner", issuer: "https://mas.test" };
const credentialId = "66666666-6666-4666-8666-666666666666";
const altCredentialId = "66666666-6666-4666-8666-666666666667";
const providerToken = "provider-fixture-credential";
const altProviderToken = "second-provider-fixture-credential";
const intakeToken = "A".repeat(43);
const receipt = { profile, binding, receipt: "B".repeat(42) + "A" };
const origin = "https://intake-moon.example";
const sensitive = "synthetic answer never held by Atum";
const moon = { ...configuredAppRegistration("moon", {})!, intake_profile: profile };
moon.surface = { ...moon.surface!, web_origin: origin };
const alternate = structuredClone(moon);
alternate.appId = "77777777-7777-4777-8777-777777777777";
alternate.specialist.id = "intake-alt-test";
alternate.surface!.web_origin = "https://intake-alt.example";
delete alternate.specialist.intake;
const registrations = [moon, alternate, configuredAppRegistration("andy", {})!, configuredAppRegistration("skinexa", {})!];
const versionFor = new Map(registrations.map((app, i) =>
  [app.appId, i === 0 ? version : i === 1 ? alternateVersion : version.slice(0, -1) + (i + 2)]));
const authorityBody = { profile, app_version_id: version, initiation_id: binding.initiation_id, locale: "vi" };

function request(path: string, body: unknown, bearer = "account-fixture-credential") {
  return new Request(`https://atum.test/${path}`, {
    method: "POST", headers: { authorization: `Bearer ${bearer}`, "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

const native = appBotsUser(state.rpc, {
  enabled: () => true, appId: slug => configuredAppRegistration(slug)?.appId ?? null,
  publicOrigin: () => "https://atum.test", budget: async () => {},
});
type NativeAction = "intake-authority" | "intake-complete" | "intake";
function callNative(action: NativeAction, body: unknown, slug = "moon") {
  return native(owner, request(action, body), { kind: "app-bot", slug, action }, "desktop");
}

beforeEach(() => {
  vi.resetAllMocks();
  state.activeMoonDigest = appRegistrationDigest(moon);
  vi.stubEnv("ATUM_APP_SERVICE_CREDENTIALS", JSON.stringify({ moon: { platform_to_app: ["legacy-fixture-secret"] } }));
  vi.stubEnv("ATUM_APP_BOTS_ENABLED", "true");
  vi.stubEnv("ATUM_APP_REGISTRATIONS_JSON", JSON.stringify(registrations));
  state.from.mockImplementation((table: string) => {
    const filters = new Map<string, string>();
    const query = {
      select: () => query,
      update: () => query,
      eq: (column: string, value: string) => { filters.set(column, value); return query; },
      maybeSingle: async () => {
        let data: unknown = null;
        if (table === "app_service_credentials") {
          const hash = filters.get("secret_hash");
          const first = hash === sha256Hex(providerToken);
          if (first || hash === sha256Hex(altProviderToken)) data = {
            id: first ? credentialId : altCredentialId, app_id: first ? moon.appId : alternate.appId,
            scopes: ["launch.redeem"], not_before: "2020-01-01T00:00:00Z", revoked_at: null,
          };
        } else if (table === "apps") {
          const app = registrations.find(r => r.specialist.id === filters.get("slug") || r.appId === filters.get("id"));
          if (app) data = { id: app.appId, status: "active", slug: app.specialist.id, active_version_id: versionFor.get(app.appId) };
        } else if (table === "app_versions") {
          const id = filters.get("id");
          const app = registrations.find(r => versionFor.get(r.appId) === id);
          if (app) data = { id, app_id: app.appId, runtime_kind: "remote", status: "approved",
            conformance_status: "passed", manifest_digest: app.appId === moon.appId ? state.activeMoonDigest : appRegistrationDigest(app) };
        }
        return { data, error: null };
      },
    };
    return query;
  });
});
afterEach(() => vi.unstubAllEnvs());

describe("native direct intake transport", () => {
  it("offers authenticated setup for a versioned Bot API app without a notice payload", async () => {
    for (const result of [
      { profile, app_version_id: version, state: "connect" },
      { profile, app_version_id: version, state: "waiting" },
      { profile, app_version_id: version, state: "ready", initiation_id: binding.initiation_id },
    ]) {
      state.rpc.mockResolvedValueOnce(result);
      const response = await native(owner, new Request("https://atum.test/intake/setup"),
        { kind: "app-bot", slug: "moon", action: "intake-setup" }, "ios");
      expect(response.status).toBe(200);
      expect(await response.json()).toEqual(result);
      expect(state.rpc).toHaveBeenLastCalledWith("app_bot_intake_setup", {
        p_principal: owner.principal, p_app: moon.appId, p_version: version, p_digest: appRegistrationDigest(moon),
      });
    }
  });

  it("issues the approved origin and serializes only scoped authority metadata", async () => {
    const grant = { profile, binding, origin, token: intakeToken, issued_at: "2026-12-04T02:00:00.000Z",
      expires_at: "2026-12-04T02:05:00.000Z" };
    state.rpc.mockResolvedValue(grant);
    const result = await callNative("intake-authority", authorityBody);
    expect(result.status).toBe(200);
    expect(result.headers.get("cache-control")).toBe("no-store");
    expect(await result.json()).toEqual(grant);
    expect(state.rpc).toHaveBeenCalledExactlyOnceWith("app_bot_intake_issue", {
      p_principal: owner.principal, p_app: moon.appId, p_version: version, p_origin: origin,
      p_digest: appRegistrationDigest(moon), p_initiation: binding.initiation_id, p_locale: "vi",
    });
  });

  it.each(["andy", "skinexa"])("has no direct intake authority for %s", async slug => {
    expect(await (await callNative("intake-authority", authorityBody, slug)).json()).toEqual({ error: "intake_not_declared" });
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("refuses a stale version or answer-shaped calls before any intake RPC", async () => {
    expect((await callNative("intake-authority", { ...authorityBody, app_version_id: alternateVersion })).status).toBe(403);
    expect((await callNative("intake-authority", { ...authorityBody, values: { comment: sensitive } })).status).toBe(400);
    expect((await callNative("intake-complete", { ...receipt, values: { comment: sensitive } })).status).toBe(400);
    const legacy = request("legacy-intake", { comment: sensitive });
    const response = await native(owner, legacy, { kind: "app-bot", slug: "moon", action: "intake" }, "ios");
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ error: "direct_intake_required", action: "upgrade_client" });
    expect(legacy.bodyUsed).toBe(false);
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("keeps legacy intake active until the exact direct declaration is promoted", async () => {
    const { intake_profile: _staged, ...legacy } = moon;
    state.activeMoonDigest = appRegistrationDigest(legacy);
    const direct = await callNative("intake-authority", authorityBody);
    expect(direct.status).toBe(404);
    const link = { state: "linked", readiness: "ready", available: true, link_epoch: 3,
      installation_id: "44444444-4444-4444-8444-444444444444", pairwise_subject: `ps_${intakeToken}` };
    state.rpc.mockResolvedValueOnce({
      profile: "atum.app-bot-status/1", bot: { state: "active" }, consent: { state: "accepted", locale: "vi" },
      link: { state: "linked", ready: true, available: true },
    }).mockResolvedValueOnce(link);
    state.providerRpc.mockResolvedValueOnce({ data: [{
      runtime_kind: "remote", app_id: moon.appId, app_version_id: version, app_slug: "moon",
      runtime_base_url: origin, protocol_version: 0,
    }], error: null });
    state.upstream.mockResolvedValueOnce(Response.json({ complete: true, missing: [] }));
    expect((await callNative("intake", { birth_city: "Fixture City" })).status).toBe(200);
    expect(state.upstream).toHaveBeenCalledOnce();

    state.activeMoonDigest = appRegistrationDigest(moon);
    expect((await callNative("intake", { birth_city: "Fixture City" })).status).toBe(409);
    expect(state.upstream).toHaveBeenCalledOnce();
  });

  it("returns retryable unavailability to native clients and providers during registration contention", async () => {
    state.rpc.mockRejectedValueOnce(new AppBotError(503, "app_intake_busy"));
    const nativeBusy = await callNative("intake-authority", authorityBody);
    state.providerRpc.mockResolvedValueOnce({ data: null, error: { code: "55P03" } });
    const providerBusy = await complete(request("complete", { profile, token: intakeToken }, providerToken));
    for (const response of [nativeBusy, providerBusy]) {
      expect(response.status).toBe(503);
      expect(response.headers.get("retry-after")).toBe("1");
      expect(await response.json()).toEqual({ error: "temporarily_unavailable" });
    }
  });

  it("redeems only a bound receipt via its digest, with a retryable room-pending state", async () => {
    state.rpc.mockResolvedValueOnce({ error: "room_pending" }).mockResolvedValue({ profile, binding, room_id: "!moon:atum.test" });
    const pending = await callNative("intake-complete", receipt);
    expect(pending.status).toBe(409);
    expect(await pending.json()).toEqual({ error: "room_pending" });
    for (let retry = 0; retry < 2; retry++) {
      const response = await callNative("intake-complete", receipt);
      expect(await response.json()).toEqual({ profile, binding, room_id: "!moon:atum.test" });
    }
    expect(state.rpc).toHaveBeenLastCalledWith("app_bot_intake_redeem", {
      p_app: moon.appId, p_version: version, p_origin: origin, p_digest: appRegistrationDigest(moon),
      p_principal: owner.principal, p_initiation: binding.initiation_id, p_epoch: binding.link_epoch,
      p_session: binding.session_id, p_receipt_hash: sha256Hex(receipt.receipt),
    });
  });

  it("verifies or attests only as the authenticated database app and rejects incoming values", async () => {
    const body = { profile, token: intakeToken };
    expect((await verify(request("verify", body))).status).toBe(401);
    expect((await complete(request("complete", { ...body, values: { comment: sensitive } }, providerToken))).status).toBe(400);
    expect(state.providerRpc).not.toHaveBeenCalled();
    const proof = { profile, binding, origin, locale: "vi", installation_id: "44444444-4444-4444-8444-444444444444",
      pairwise_subject: `ps_${intakeToken}`, expires_at: "2026-12-04T02:05:00.000Z" };
    state.providerRpc.mockResolvedValueOnce({ data: proof, error: null }).mockResolvedValueOnce({ data: null, error: null })
      .mockResolvedValueOnce({ data: receipt, error: null });
    const verified = await verify(request("verify", body, providerToken));
    expect(verified.status).toBe(200);
    expect(await verified.json()).toEqual(proof);
    expect(state.providerRpc).toHaveBeenLastCalledWith("app_bot_intake_provider", {
      p_app: moon.appId, p_credential: credentialId, p_version: version, p_digest: appRegistrationDigest(moon),
      p_origin: origin, p_token_hash: sha256Hex(intakeToken), p_attest: false,
    });
    const crossApp = await verify(request("verify", body, altProviderToken));
    expect(crossApp.status).toBe(403);
    expect(await crossApp.json()).toEqual({ error: "intake_authority_invalid" });
    expect(state.providerRpc).toHaveBeenLastCalledWith("app_bot_intake_provider", {
      p_app: alternate.appId, p_credential: altCredentialId, p_version: alternateVersion, p_digest: appRegistrationDigest(alternate),
      p_origin: alternate.surface!.web_origin, p_token_hash: sha256Hex(intakeToken), p_attest: false,
    });
    const attested = await complete(request("complete", body, providerToken));
    expect(attested.status).toBe(200);
    expect(await attested.json()).toEqual(receipt);
  });
});
