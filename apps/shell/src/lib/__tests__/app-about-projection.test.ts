// @vitest-environment node
import { describe, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));

const forcedCorruptAbout = { enabled: false };
const forcedCorruptManage = { enabled: false };

vi.mock("../app-registration", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../app-registration")>();
  return {
    ...actual,
    resolveAppRegistration: async (...args: Parameters<typeof actual.resolveAppRegistration>) => {
      const result = await actual.resolveAppRegistration(...args);
      if (forcedCorruptAbout.enabled && result.status === "ready") {
        // Simulate a corrupted post-parse registration to exercise defence-in-depth omission.
        const corrupted = structuredClone(result.registration);
        corrupted.presentation = {
          ...corrupted.presentation,
          about: {
            developer_name: "River Studio",
            website_url: "https://river.example/",
            terms_url: "http://insecure.river.example/terms",
          } as never,
        };
        return { ...result, registration: corrupted };
      }
      if (forcedCorruptManage.enabled && result.status === "ready") {
        // Simulate a post-parse registration whose manage roles collide on the same id.
        const corrupted = structuredClone(result.registration);
        corrupted.surface = {
          ...corrupted.surface!,
          manage: { account_route_id: "home", settings_route_id: "home" },
        };
        return { ...result, registration: corrupted };
      }
      return result;
    },
  };
});

import { AppCatalogSchema } from "@atum/protocol";
import { appRegistrationDigest, configuredAppRegistration } from "../app-registration";
import { matrixAppWorkspace } from "../matrix-app-workspace";
import { matrixDomainHandler } from "../matrix-authority";

const principal = "13800000-0000-4000-8000-000000000001";
const version = "13800000-0000-4000-8000-000000000011";

function setup() {
  const registration = structuredClone(configuredAppRegistration("moon", {})!);
  registration.appId = "13800000-0000-4000-8000-000000000010";
  registration.specialist.id = "river";
  registration.specialist.name = "River";
  registration.specialist.avatarSrc = null;
  registration.presentation = {
    about: {
      developer_name: "River Studio",
      website_url: "https://river.example/",
      terms_url: "https://river.example/terms",
    },
  };
  registration.surface = {
    web_origin: "https://river.example",
    panel_menu: [{ id: "home", label_en: "Home", label_vi: "Trang chính", icon: "house", path: "/embedded" }],
    composer_actions: [],
  };
  const environment: NodeJS.ProcessEnv = {
    NODE_ENV: "test",
    ATUM_MATRIX_APP_WORKSPACE_ENABLED: "true",
    ATUM_APP_LAUNCH_ENABLED: "true",
    ATUM_APP_LAUNCH_ISSUER_ORIGIN: "https://atum.example",
    ATUM_APP_REGISTRATIONS_JSON: JSON.stringify([registration]),
  };
  const digest = appRegistrationDigest(registration);
  const rpc = vi.fn(async (name: string) => {
    if (name === "roster_policy_effective") return { data: { audience: "public", entries: [] }, error: null };
    if (name === "check_rate_limit") return { data: { allowed: true, remaining: 20, retry_after_seconds: 60 }, error: null };
    if (name === "matrix_app_connection_state" || name === "matrix_app_connection_states_batch") {
      const state = { state: "never_linked", readiness: "not_linked", connection_required: true, available: true, installation_id: null, pairwise_subject: null, link_epoch: 0 };
      return { data: name === "matrix_app_connection_state" ? state : { [registration.appId]: state }, error: null };
    }
    if (name === "app_launch_declaration") {
      return {
        data: { app_version_id: version, path: "/atum/launch", profile: "atum.app-launch/2", embed: null, session_route_ids: ["home"] },
        error: null,
      };
    }
    if (name === "app_network_declaration") {
      return { data: { app_version_id: version, network_origins: [] }, error: null };
    }
    if (name === "app_bot_catalog") {
      return { data: [{ slug: "river", transport_mode: "legacy_turn" }], error: null };
    }
    throw new Error(`unexpected RPC ${name}`);
  });
  const service = {
    schema: () => ({
      rpc,
      from: (table: string) => {
        const query = {
          select: () => query,
          eq: () => query,
          maybeSingle: async () => ({
            data: table === "apps"
              ? { id: registration.appId, status: "active", active_version_id: version, room_context_profile: null, verification_tier: "unverified" }
              : { id: version, app_id: registration.appId, runtime_kind: "remote", status: "approved", conformance_status: "passed", manifest_digest: digest },
            error: null,
          }),
        };
        return query;
      },
    }),
  };
  const handle = matrixDomainHandler(
    { issuer: "https://mas.example/", nativeClientId: "native" },
    {
      introspect: async () => ({ active: true, client_id: "native", token_type: "access_token", scope: "openid", sub: "owner", exp: Date.now() / 1000 + 600, nbf: Date.now() / 1000 - 1 }),
      session: vi.fn(),
      agentUser: vi.fn(),
      userStatus: vi.fn(),
    } as never,
    async () => ({ principal, issuer: "https://mas.example/", subject: "owner" }),
    undefined,
    matrixAppWorkspace(() => service as never, () => environment),
  );
  return { handle };
}

describe("catalog About defence-in-depth projection omission", () => {
  it("omits all About fields for an app and logs a payload-free warning when projection safeParse fails", async () => {
    const warnSpy = vi.spyOn(console, "warn").mockImplementation(() => {});
    const { handle } = setup();
    forcedCorruptAbout.enabled = true;
    try {
      const response = await handle(
        new Request("https://untrusted-host.invalid/api/matrix/v1/apps", { headers: { authorization: "Bearer owner" } }),
        "apps",
      );
      expect(response.status).toBe(200);
      const body = await response.json();
      expect(AppCatalogSchema.safeParse(body).success).toBe(true);
      const river = body.apps.find((entry: { app: string }) => entry.app === "river");
      expect(river).toBeDefined();
      for (const key of ["developer_name", "website_url", "privacy_url", "terms_url", "support_url"]) {
        expect(river).not.toHaveProperty(key);
      }
      expect(warnSpy).toHaveBeenCalledWith("[apps] about_invalid app=river");
      // Payload-free: no URL or developer text appears in the warning.
      expect(warnSpy.mock.calls.flat().join(" ")).not.toContain("insecure.river.example");
    } finally {
      forcedCorruptAbout.enabled = false;
    }
  });

  it("omits app_manage and keeps manifest 200 when final appManageSchemaForRoutes fails", async () => {
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {});
    const { handle } = setup();
    forcedCorruptManage.enabled = true;
    try {
      const response = await handle(
        new Request("https://untrusted-host.invalid/api/matrix/v1/apps/river/manifest", {
          headers: { authorization: "Bearer owner", "Atum-App-Manage-Profile": "atum.app-manage/1" },
        }),
        { kind: "app", slug: "river", action: "manifest" },
      );
      expect(response.status).toBe(200);
      const body = await response.json();
      expect(body).not.toHaveProperty("app_manage");
      expect(errorSpy).toHaveBeenCalledWith("app-manifest: app_manage invalid", { app: "river" });
    } finally {
      forcedCorruptManage.enabled = false;
    }
  });
});
