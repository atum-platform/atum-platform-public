// @vitest-environment node
/**
 * `atum.app-submission/2` meets the platform's registration parser here.
 *
 * The public package freezes the submission; this file proves, with the actual
 * `AppRegistrationSchema` and not a copy, that a submission plus operator fields
 * becomes a registration the Shell serves, for both endpoint shapes. It also
 * holds the trusted import of the six legacy registrations, which are not
 * public submissions and are never forced through `/2`.
 */
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { describe, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));

import {
  APP_SUBMISSION_V2_MEMORY_CATEGORIES,
  AppCatalogSchema,
  AppSubmissionV2Schema,
  CapabilityNameSchema,
  MemoryCategorySchema,
  canonicalJson,
  type AppSubmissionV2,
} from "@atum/protocol";

import legacyImport from "../__fixtures__/legacy-registration-import.json" with { type: "json" };
import operatorFixtures from "../__fixtures__/app-submission-v2-operator-fields.json" with { type: "json" };
import { AppRegistrationSchema, appRegistrationDigest, resolveAppRegistration } from "../app-registration";
import {
  APP_ICON_LOOK_ASSET_PATH_PREFIX,
  AppRegistrationProjectionError,
  projectRegistration,
  projectVersionDeclarations,
} from "../app-registration-projection";
import { matrixAppWorkspace } from "../matrix-app-workspace";
import { matrixDomainHandler } from "../matrix-authority";

// The committed `/2` fixtures are the public package's own vectors, so the SDK
// and the platform test the same bytes.
const vectors = JSON.parse(readFileSync(
  new URL("../../../../../packages/app-protocol/vectors/app-submission-v2.json", import.meta.url), "utf8",
)) as { submissions: Record<"chat_only" | "account_linking", { digest: string; value: AppSubmissionV2 }> };

const submission = (name: "chat_only" | "account_linking") => structuredClone(vectors.submissions[name].value);
const operator = (name: "chat_only" | "account_linking") => structuredClone(operatorFixtures[name]) as Record<string, any>;
const project = (name: "chat_only" | "account_linking") =>
  AppRegistrationSchema.parse(projectRegistration(submission(name), operator(name)));

function refusal(run: () => unknown): AppRegistrationProjectionError {
  try { run(); } catch (error) {
    if (error instanceof AppRegistrationProjectionError) return error;
    throw error;
  }
  throw new Error("expected the projection to refuse");
}

describe("legacy registrations are a trusted import, not public submissions", () => {
  // Plan §2.4: the four active digests, and the two unapproved seed documents.
  const expected: Record<string, { prefix: string; state: string }> = {
    troly: { prefix: "3282892d8d23", state: "active" },
    moon: { prefix: "777e6b97fb25", state: "active" },
    andy: { prefix: "c3a29a413b87", state: "active" },
    skinexa: { prefix: "66af69f35dd6", state: "active" },
    ben: { prefix: "8548ca57f481", state: "unapproved_seed" },
    taylor: { prefix: "80991ec659f7", state: "unapproved_seed" },
  };

  it("holds exactly the six public projections", () => {
    expect(legacyImport.profile).toBe("atum.legacy-registration-import/1");
    expect(legacyImport.entries.map(entry => entry.slug).sort()).toEqual(Object.keys(expected).sort());
    for (const entry of legacyImport.entries) {
      expect(entry.registration.specialist.id).toBe(entry.slug);
      expect(Object.hasOwn(entry.registration, "agentSources"), entry.slug).toBe(false);
      expect(entry.state, entry.slug).toBe(expected[entry.slug]!.state);
    }
  });

  it.each(legacyImport.entries.map(entry => [entry.slug, entry] as const))(
    "%s round-trips through the real parser and its canonical document to the same digest", (slug, entry) => {
      const parsed = AppRegistrationSchema.parse(entry.registration);
      const digest = appRegistrationDigest(parsed);
      expect(digest).toBe(entry.manifest_digest);
      expect(digest.slice(0, 12)).toBe(expected[slug]!.prefix);

      // The stored document is the canonical JSON of the public projection, and its hash is the digest.
      const document = canonicalJson(parsed);
      expect(createHash("sha256").update(document).digest("hex")).toBe(digest);
      const reparsed = AppRegistrationSchema.parse(JSON.parse(document));
      expect(canonicalJson(reparsed)).toBe(document);
      expect(appRegistrationDigest(reparsed)).toBe(digest);
    });

  it("is not weakened into /2: no legacy entry is a submission", () => {
    for (const entry of legacyImport.entries) {
      expect(AppSubmissionV2Schema.safeParse(entry.registration).success, entry.slug).toBe(false);
    }
  });
});

describe("both /2 profiles go through the real registration parser", () => {
  it("projects the chat-only fixture field by field, with connection null", () => {
    const source = submission("chat_only");
    const fields = operator("chat_only");
    const registration = project("chat_only");
    expect(registration).toEqual({
      appId: fields.appId,
      presentation: {
        name: { vi: "Sen", en: "Lotus" },
        subtitle: { vi: "Bạn đồng hành thiền mỗi ngày", en: "A daily meditation companion" },
        description: null,
        accent: "#2F7D6B",
        affiliation: "partner",
        roster_default: false,
        about: {
          terms_url: "https://lotus.atum-app.example/terms",
          privacy_url: "https://lotus.atum-app.example/privacy",
        },
      },
      specialist: {
        id: "lotus",
        name: "Lotus",
        subtitle: { vi: "Bạn đồng hành thiền mỗi ngày", en: "A daily meditation companion" },
        status: "live",
        accent: "#2F7D6B",
        verified: false,
        rosterOrder: 60,
        avatar: null,
        avatarSrc: `/api/matrix/v1/look-assets/${fields.iconAssetSha256}`,
        protocolCapabilities: ["response.streaming"],
        sharedMemoryCategories: [],
      },
      artifactAccess: "linked_subject",
      ordinaryProfile: "atum.turn/1",
      memoryContext: "not_supplied",
      connection: null,
      surface: null,
    });
    expect(registration.connection).toBeNull();
    expect(appRegistrationDigest(registration)).toBe("8dafeb22387a2fa1efd3104bd88d9a13c4e5b83119ae04458f16f0eef208c049");
    // The submitted scalar name and locale map stay distinct: neither is reused for the other.
    expect(registration.specialist.name).toBe(source.identity.name);
    expect(registration.presentation!.name).toEqual(source.identity.name_i18n);
    expect(registration.presentation!.name).not.toEqual({ vi: source.identity.name, en: source.identity.name });
  });

  it("projects the account-linking fixture with its authorize URL, surface and a narrower grant", () => {
    const source = submission("account_linking");
    const fields = operator("account_linking");
    const registration = project("account_linking");
    expect(registration.connection).toEqual({ authorizeUrl: "https://harbor.atum-app.example/atum/connect" });
    expect(registration.surface).toEqual({ web_origin: "https://harbor.atum-app.example", ...source.surface });
    expect(registration.specialist.id).toBe("harborapp");
    expect(registration.specialist.id).not.toBe(source.identity.requested_slug);
    expect(registration.specialist.name).toBe("Harbor");
    expect(registration.presentation!.name).toEqual({ vi: "Bến Cảng", en: "Harbor" });
    expect(registration.presentation!.description).toEqual(source.identity.description);
    expect(registration.specialist.accent).toBeNull();
    expect(registration.presentation!.accent).toBeNull();
    expect(registration.presentation!.about).toEqual(source.legal);
    // A request is not a grant: the operator granted one of two capabilities and one of two categories.
    expect(source.requests).toEqual({ capabilities: ["response.streaming", "panel.embed"], memory_categories: ["preference", "fact"] });
    expect(registration.specialist.protocolCapabilities).toEqual(["response.streaming"]);
    expect(registration.specialist.sharedMemoryCategories).toEqual(["preference"]);
    expect(registration.ordinaryProfile).toBe("atum.turn/1");
    expect(registration.memoryContext).toBe("not_supplied");
    expect(registration.artifactAccess).toBe(fields.artifactAccess);
    expect(appRegistrationDigest(registration)).toBe("3455b08d875ccd221f95ac51e4f7e3346ffe69c72d5056992049f178c498a5f0");
  });

  it.each(["chat_only", "account_linking"] as const)("%s: the icon is the operator's re-encoded asset, and new-app fields are absent", (name) => {
    const source = submission(name);
    const fields = operator(name);
    const registration = project(name);
    expect(registration.specialist.avatarSrc).toBe(`${APP_ICON_LOOK_ASSET_PATH_PREFIX}${fields.iconAssetSha256}`);
    expect(registration.specialist.avatarSrc).not.toContain(source.identity.icon.sha256);
    for (const key of ["intake", "bio"]) expect(Object.hasOwn(registration.specialist, key), key).toBe(false);
    for (const key of ["intake_profile", "history", "agentSources"]) expect(Object.hasOwn(registration, key), key).toBe(false);
    // Projection is a pure function of its inputs, and the digest is stable across calls.
    expect(appRegistrationDigest(project(name))).toBe(appRegistrationDigest(registration));
  });

  it("derives the version declarations for the promotion plan, outside the document", () => {
    expect(projectVersionDeclarations(submission("chat_only"))).toEqual({
      return_uris: [],
      lifecycle_delivery_url: null,
      launch: null,
      network_origins: [{ origin: "https://lotus.atum-app.example", kinds: ["connect"] }],
    });
    const linking = submission("account_linking");
    linking.endpoints.return_paths = ["/atum/callback/web", "/atum/callback"];
    expect(projectVersionDeclarations(linking)).toEqual({
      return_uris: ["https://harbor.atum-app.example/atum/callback", "https://harbor.atum-app.example/atum/callback/web"],
      lifecycle_delivery_url: "https://harbor.atum-app.example/atum/lifecycle",
      launch: { audience: "https://harbor.atum-app.example", path: "/atum/launch" },
      network_origins: [{ origin: "https://harbor.atum-app.example", kinds: ["connect"] }],
    });
    const registration = project("account_linking") as Record<string, unknown>;
    for (const key of ["return_uris", "lifecycle", "launch", "network_origins"]) expect(registration).not.toHaveProperty(key);
  });
});

describe("the projected registration is what the Shell resolves and lists", () => {
  const principal = "13800000-0000-4000-8000-000000000001";
  const version = "13800000-0000-4000-8000-000000000011";

  function setup(name: "chat_only" | "account_linking") {
    const registration = project(name);
    const digest = appRegistrationDigest(registration);
    const environment: NodeJS.ProcessEnv = {
      NODE_ENV: "test",
      ATUM_MATRIX_APP_WORKSPACE_ENABLED: "true",
      ATUM_APP_LAUNCH_ENABLED: "true",
      ATUM_APP_LAUNCH_ISSUER_ORIGIN: "https://atum.example",
      ATUM_APP_REGISTRATIONS_JSON: JSON.stringify([registration]),
    };
    const rpc = vi.fn(async (rpcName: string) => {
      if (rpcName === "roster_policy_effective") return { data: { audience: "public", entries: [] }, error: null };
      if (rpcName === "check_rate_limit") return { data: { allowed: true, remaining: 20, retry_after_seconds: 60 }, error: null };
      if (rpcName === "matrix_app_connection_state" || rpcName === "matrix_app_connection_states_batch") {
        const state = { state: "never_linked", readiness: "not_linked", connection_required: registration.connection !== null, available: true, installation_id: null, pairwise_subject: null, link_epoch: 0 };
        return { data: rpcName === "matrix_app_connection_state" ? state : { [registration.appId]: state }, error: null };
      }
      throw new Error(`unexpected RPC ${rpcName}`);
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
    const catalog = async () => {
      const response = await handle(
        new Request("https://untrusted-host.invalid/api/matrix/v1/apps", { headers: { authorization: "Bearer owner" } }),
        "apps",
      );
      expect(response.status).toBe(200);
      const body = await response.json();
      expect(AppCatalogSchema.safeParse(body).success).toBe(true);
      return body.apps as Array<Record<string, any>>;
    };
    return { registration, digest, service, environment, catalog };
  }

  it("serves the chat-only app only at its exact digest, as a non-linkable direct app", async () => {
    const state = setup("chat_only");
    const resolved = await resolveAppRegistration("lotus", state.service as never, state.environment);
    expect(resolved).toMatchObject({ status: "ready", appId: state.registration.appId, appVersionId: version });
    expect(resolved.status === "ready" && resolved.registration.connection).toBeNull();

    const [entry, ...rest] = await state.catalog();
    expect(rest).toEqual([]);
    expect(entry).toMatchObject({
      app: "lotus",
      app_id: state.registration.appId,
      name: { vi: "Sen", en: "Lotus" },
      subtitle: { vi: "Bạn đồng hành thiền mỗi ngày", en: "A daily meditation companion" },
      description: null,
      accent: "#2F7D6B",
      affiliation: "partner",
      roster_default: false,
      roster_order: 60,
      verified: false,
      supported_modes: ["direct"],
      link: { mode: "none", state: "never_linked" },
      has_surface: false,
      terms_url: "https://lotus.atum-app.example/terms",
      privacy_url: "https://lotus.atum-app.example/privacy",
    });
    expect(entry).not.toHaveProperty("web_origin");
    expect(entry).not.toHaveProperty("support_url");
  });

  it("serves the account-linking app as linkable, with its surface origin and legal links", async () => {
    const state = setup("account_linking");
    const [entry] = await state.catalog();
    expect(entry).toMatchObject({
      app: "harborapp",
      name: { vi: "Bến Cảng", en: "Harbor" },
      accent: null,
      affiliation: null,
      roster_default: true,
      verified: true,
      supported_modes: ["direct"],
      link: { mode: "external_account", state: "never_linked" },
      has_surface: true,
      web_origin: "https://harbor.atum-app.example",
      terms_url: "https://harbor.atum-app.example/legal/terms",
      privacy_url: "https://harbor.atum-app.example/legal/privacy",
      support_url: "https://harbor.atum-app.example/support",
    });
  });

  it("stops serving when the pinned digest is not the projected registration's", async () => {
    const state = setup("chat_only");
    const edited = submission("chat_only");
    edited.identity.name = "Lotus Pro";
    const changed = AppRegistrationSchema.parse(projectRegistration(edited, operator("chat_only")));
    expect(appRegistrationDigest(changed)).not.toBe(state.digest);
    const environment = { ...state.environment, ATUM_APP_REGISTRATIONS_JSON: JSON.stringify([changed]) };
    vi.spyOn(console, "warn").mockImplementation(() => {});
    vi.spyOn(console, "error").mockImplementation(() => {});
    expect(await resolveAppRegistration("lotus", state.service as never, environment)).toEqual({ status: "feature_unavailable" });
  });
});

describe("what the projection and the parser refuse", () => {
  it("a name supplied only as a locale map", () => {
    const source = submission("chat_only") as Record<string, any>;
    source.identity.name = { vi: "Sen", en: "Lotus" };
    expect(refusal(() => projectRegistration(source, operator("chat_only"))).code).toBe("submission_invalid");
    // The registration parser refuses the same shape on its own.
    const registration = project("chat_only") as Record<string, any>;
    registration.specialist.name = { vi: "Sen", en: "Lotus" };
    expect(AppRegistrationSchema.safeParse(registration).success).toBe(false);
  });

  it("a subtitle with one language", () => {
    const source = submission("chat_only") as Record<string, any>;
    source.identity.subtitle = { en: "A daily meditation companion" };
    expect(refusal(() => projectRegistration(source, operator("chat_only"))).code).toBe("submission_invalid");
    const registration = project("chat_only") as Record<string, any>;
    registration.specialist.subtitle = { en: "A daily meditation companion" };
    expect(AppRegistrationSchema.safeParse(registration).success).toBe(false);
  });

  it("a connection whose authorizeUrl is null, which is never emitted", () => {
    const registration = project("chat_only") as Record<string, any>;
    expect(Object.hasOwn(registration, "connection")).toBe(true);
    expect(registration.connection).toBeNull();
    registration.connection = { authorizeUrl: null };
    expect(AppRegistrationSchema.safeParse(registration).success).toBe(false);
  });

  it("a hyphenated requested slug, and a hyphenated assigned slug", () => {
    const source = submission("chat_only");
    source.identity.requested_slug = "lotus-app";
    expect(refusal(() => projectRegistration(source, operator("chat_only"))).code).toBe("submission_invalid");
    const fields = operator("chat_only");
    fields.specialist.id = "lotus-app";
    expect(refusal(() => projectRegistration(submission("chat_only"), fields)).code).toBe("operator_fields_invalid");
  });

  it.each([
    ["authorize without lifecycle", (source: AppSubmissionV2) => { source.endpoints.lifecycle_path = null; }],
    ["authorize and lifecycle without a return path", (source: AppSubmissionV2) => { source.endpoints.return_paths = []; }],
    ["lifecycle without authorize", (source: AppSubmissionV2) => { source.endpoints.authorize_path = null; }],
    ["path traversal", (source: AppSubmissionV2) => { source.endpoints.authorize_path = "/atum/../admin"; }],
    ["a path that switches host", (source: AppSubmissionV2) => { source.endpoints.authorize_path = "//evil.example/atum/connect"; }],
    ["an absolute URL on another origin", (source: AppSubmissionV2) => { source.endpoints.lifecycle_path = "https://evil.example/atum/lifecycle"; }],
  ])("hybrid or off-origin endpoints: %s", (_name, mutate) => {
    const source = submission("account_linking");
    mutate(source);
    expect(refusal(() => projectRegistration(source, operator("account_linking"))).code).toBe("submission_invalid");
    expect(refusal(() => projectVersionDeclarations(source)).code).toBe("submission_invalid");
  });

  it("an operator grant exceeding what was requested", () => {
    const capabilities = operator("chat_only");
    capabilities.specialist.protocolCapabilities = ["response.streaming", "panel.embed"];
    const first = refusal(() => projectRegistration(submission("chat_only"), capabilities));
    expect(first.code).toBe("grant_exceeds_request");
    expect(first.field).toBe("specialist.protocolCapabilities");
    expect(first.message).toContain("panel.embed");

    const categories = operator("account_linking");
    categories.specialist.sharedMemoryCategories = ["preference", "health"];
    const second = refusal(() => projectRegistration(submission("account_linking"), categories));
    expect(second.code).toBe("grant_exceeds_request");
    expect(second.field).toBe("specialist.sharedMemoryCategories");
  });

  it.each([
    ["specialist.name", (fields: Record<string, any>) => { fields.specialist.name = "Lotus"; }],
    ["specialist.subtitle", (fields: Record<string, any>) => { fields.specialist.subtitle = null; }],
    ["specialist.accent", (fields: Record<string, any>) => { fields.specialist.accent = "#000000"; }],
    ["specialist.avatarSrc", (fields: Record<string, any>) => { fields.specialist.avatarSrc = "/specialists/lotus.png"; }],
    ["presentation.name", (fields: Record<string, any>) => { fields.presentation.name = { vi: "Sen", en: "Lotus" }; }],
    ["presentation.description", (fields: Record<string, any>) => { fields.presentation.description = null; }],
    ["presentation.about", (fields: Record<string, any>) => { fields.presentation.about = { terms_url: "https://lotus.atum-app.example/terms" }; }],
    ["connection", (fields: Record<string, any>) => { fields.connection = null; }],
    ["surface", (fields: Record<string, any>) => { fields.surface = null; }],
    ["requests", (fields: Record<string, any>) => { fields.requests = { capabilities: [], memory_categories: [] }; }],
  ])("a field supplied by both inputs: %s", (field, mutate) => {
    const fields = operator("chat_only");
    mutate(fields);
    const error = refusal(() => projectRegistration(submission("chat_only"), fields));
    expect(error.code).toBe("field_supplied_by_both");
    expect(error.field).toBe(field);
  });

  it.each([
    ["ordinaryProfile", (fields: Record<string, any>) => { fields.ordinaryProfile = "atum.turn-memory/1"; }],
    ["memoryContext", (fields: Record<string, any>) => { fields.memoryContext = "consented"; }],
    ["intake_profile", (fields: Record<string, any>) => { fields.intake_profile = {}; }],
    ["history", (fields: Record<string, any>) => { fields.history = null; }],
    ["agentSources", (fields: Record<string, any>) => { fields.agentSources = []; }],
    ["specialist.bio", (fields: Record<string, any>) => { fields.specialist.bio = {}; }],
    ["specialist.intake", (fields: Record<string, any>) => { fields.specialist.intake = { fields: [] }; }],
  ])("a field the platform fixes for a new app: %s", (field, mutate) => {
    const fields = operator("chat_only");
    mutate(fields);
    const error = refusal(() => projectRegistration(submission("chat_only"), fields));
    expect(error.code).toBe("field_fixed_by_platform");
    expect(error.field).toBe(field);
  });

  it.each([
    ["appId"], ["artifactAccess"], ["iconAssetSha256"], ["presentation"], ["specialist"],
    ["specialist.status"], ["specialist.verified"], ["specialist.rosterOrder"], ["specialist.avatar"],
    ["specialist.protocolCapabilities"], ["specialist.sharedMemoryCategories"],
    ["presentation.affiliation"], ["presentation.roster_default"],
  ])("a missing operator field, because nothing is defaulted: %s", (path) => {
    const fields = operator("chat_only");
    const keys = path.split(".");
    const last = keys.pop()!;
    const parent = keys.reduce((value, key) => value[key], fields);
    delete parent[last];
    expect(refusal(() => projectRegistration(submission("chat_only"), fields)).code).toBe("operator_fields_invalid");
  });

  it("an unknown operator key, a duplicate grant, and a platform-owned key in the submission", () => {
    const unknown = operator("chat_only");
    unknown.tier = "official";
    expect(refusal(() => projectRegistration(submission("chat_only"), unknown)).code).toBe("operator_fields_invalid");

    const duplicate = operator("chat_only");
    duplicate.specialist.protocolCapabilities = ["response.streaming", "response.streaming"];
    expect(refusal(() => projectRegistration(submission("chat_only"), duplicate)).code).toBe("operator_fields_invalid");

    for (const [key, value] of [["appId", operator("chat_only").appId], ["grants", {}], ["ordinaryProfile", "atum.turn/1"]] as const) {
      const source = { ...submission("chat_only"), [key]: value };
      expect(refusal(() => projectRegistration(source, operator("chat_only"))).code, key).toBe("submission_invalid");
    }
  });
});

describe("the public request vocabulary matches the platform's", () => {
  it("names exactly the platform's memory categories", () => {
    expect([...APP_SUBMISSION_V2_MEMORY_CATEGORIES]).toEqual([...MemoryCategorySchema.options]);
  });

  it("accepts and refuses the same capability names", () => {
    const withCapability = (name: string) => {
      const source = submission("chat_only");
      source.requests.capabilities = [name];
      return AppSubmissionV2Schema.safeParse(source).success;
    };
    for (const name of ["response.streaming", "panel.embed", "actions.confirm", "streaming", "Response.streaming", "a.b", "panel..embed", `a.${"b".repeat(99)}`]) {
      expect(withCapability(name), name).toBe(CapabilityNameSchema.safeParse(name).success);
    }
  });
});
