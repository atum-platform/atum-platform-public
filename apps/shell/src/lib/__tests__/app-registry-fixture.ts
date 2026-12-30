import { createHash, generateKeyPairSync, sign, type KeyObject } from "node:crypto";

import { canonicalJson } from "@atum/protocol";

import { AppRegistrationSchema, appRegistrationDigest, configuredAppRegistration, type AppRegistration } from "../app-registration";
import {
  APP_REGISTRATION_APPROVAL_PROFILE,
  APP_REGISTRY_LEGACY_PROFILE,
  APP_REGISTRY_TRUST_PROFILE,
  AppVersionDeclarationsSchema,
  appVersionDeclarationsDigest,
  approvalSigningInput,
} from "../app-registry-statement";

/**
 * A fake `service_role` client that answers with the exact shape
 * `atum.app_registry_resolve` returns (0651), for one synthetic app. Every key
 * is a throwaway generated for the test; nothing here is a real secret.
 */

export const sha256 = (value: string) => createHash("sha256").update(value, "utf8").digest("hex");

export const RIVER = {
  appId: "11111111-1111-4111-8111-111111111111",
  versionId: "22222222-2222-4222-8222-222222222222",
  approvalId: "33333333-3333-4333-8333-333333333333",
  project: "registry-test-project",
  environment: "atum-nonprod",
} as const;

type Json = Record<string, unknown>;

export function generateRegistryKey(keyId: string) {
  const { publicKey, privateKey } = generateKeyPairSync("ed25519");
  return { keyId, privateKey, publicKey: publicKey.export({ format: "jwk" }).x as string };
}
export type RegistryKey = ReturnType<typeof generateRegistryKey>;

export interface RegistryFixtureOptions {
  /** `true` also lists the app in the bundled override, as the four legacy apps are. Default: database-only. */
  bundled?: boolean;
  mode?: string;
  runtimeKind?: "remote" | "internal";
}

export function registryFixture(options: RegistryFixtureOptions = {}) {
  const runtimeKind = options.runtimeKind ?? "remote";
  const keys = { a: generateRegistryKey("reg-test-a"), b: generateRegistryKey("reg-test-b") };

  // A complete, valid registration: Moon's reviewed entry under a new identity.
  const registration = structuredClone(configuredAppRegistration("moon", {})!) as AppRegistration;
  delete registration.agentSources;
  registration.appId = RIVER.appId;
  registration.specialist.id = "river";
  registration.specialist.name = "River";
  registration.specialist.avatarSrc = null;
  const documentOf = (entry: AppRegistration) => canonicalJson(AppRegistrationSchema.parse(entry));

  const panel = { profile: "atum.app-panel/1", default_page: "library", pages: [{ route_id: "library", glyph: "article" }] };
  const state = {
    app: {
      id: RIVER.appId, slug: "river", display_name: "River", status: "active", active_version_id: RIVER.versionId,
      room_context_profile: "atum.turn-room/2", advisory_context_profile: null, verification_tier: "verified",
    } as Json,
    version: {
      id: RIVER.versionId, app_id: RIVER.appId, version: "1.0.0", status: "approved", conformance_status: "passed",
      manifest_digest: appRegistrationDigest(registration), runtime_kind: runtimeKind,
      runtime_base_url: runtimeKind === "remote" ? "https://river.example" : null, protocol_version: 0,
      config_digest: sha256("river config"), conformance_evidence_digest: sha256("river evidence"),
    } as Json | null,
    document: documentOf(registration) as string | null,
    declarations: {
      app_version_id: RIVER.versionId,
      return_uris: ["https://river.example/atum/return"],
      lifecycle: null,
      launch: { profile: "atum.app-launch/1", path: "/atum/launch", session_route_ids: ["library"], audience: null, embed: false },
      network_origins: [
        { origin: "https://api.river.example", kinds: ["connect"] },
        { origin: "https://cdn.river.example", kinds: ["connect", "img"] },
      ],
      action_capabilities: [],
      panel,
    } as Json,
    served: {
      launch: {
        endpoint_id: "44444444-4444-4444-8444-444444444444", app_version_id: RIVER.versionId, profile: "atum.app-launch/1",
        path: "/atum/launch", session_route_ids: ["library"], declaration_digest: sha256("launch declaration"), embed: null,
      },
      // The served function does not sort kinds; the verified declaration does.
      network: { app_version_id: RIVER.versionId, network_origins: [
        { origin: "https://api.river.example", kinds: ["connect"] },
        { origin: "https://cdn.river.example", kinds: ["img", "connect"] },
      ] },
      panel: { app_version_id: RIVER.versionId, panel: structuredClone(panel) },
    } as Record<"launch" | "network" | "panel", Json | null>,
    approval: null as Json | null,
    generations: 0,
    /** What the three declaration functions answer on a second read (`off` and `shadow`). */
    second: {} as Partial<Record<"launch" | "network" | "panel", Json | null>>,
    runtime: null as unknown,
    rpcError: null as unknown,
    rpcThrows: false,
    tableErrors: {} as Record<string, unknown>,
  };
  state.second = { launch: state.served.launch, network: state.served.network, panel: state.served.panel };
  state.runtime = [{
    app_id: RIVER.appId, app_slug: "river", app_version_id: RIVER.versionId, protocol_version: 0,
    runtime_kind: runtimeKind, runtime_base_url: state.version!.runtime_base_url,
  }];

  /** The ten fields the live rows bind right now. */
  const tuple = () => ({
    slug: state.app.slug as string,
    app_id: state.app.id as string,
    app_version_id: state.version!.id as string,
    manifest_digest: state.version!.manifest_digest as string,
    runtime_kind: state.version!.runtime_kind as "remote" | "internal",
    runtime_base_url: state.version!.runtime_base_url as string | null,
    protocol_version: state.version!.protocol_version as number,
    config_digest: state.version!.config_digest as string,
    declarations_digest: appVersionDeclarationsDigest(AppVersionDeclarationsSchema.parse(state.declarations)),
    evidence_digest: state.version!.conformance_evidence_digest as string,
  });

  /** Sign the live tuple and bind it as the version's current generation, as `app_registry_approval_bind` stores it. */
  function approve(input: {
    key?: RegistryKey; signingKey?: KeyObject; approvalId?: string; generation?: number; supersedes?: string | null;
    statement?: Json;
  } = {}) {
    const key = input.key ?? keys.a;
    const statement = {
      profile: APP_REGISTRATION_APPROVAL_PROFILE,
      environment: RIVER.environment,
      project: RIVER.project,
      approval_id: input.approvalId ?? RIVER.approvalId,
      generation: input.generation ?? state.generations + 1,
      supersedes: input.supersedes ?? null,
      key_id: key.keyId,
      signer: "operator@atum.test",
      origin: "operator",
      ...tuple(),
      review_digest: sha256("river review"),
      issued_at: "2026-12-14T00:00:00Z",
      ...input.statement,
    };
    const text = canonicalJson(statement);
    state.approval = {
      approval_id: statement.approval_id, operation_id: "55555555-5555-4555-8555-555555555555",
      app_id: statement.app_id, app_version_id: statement.app_version_id, generation: statement.generation,
      supersedes: statement.supersedes, manifest_digest: statement.manifest_digest, statement: text,
      statement_sha256: sha256(text), key_id: statement.key_id,
      signature: sign(null, approvalSigningInput(text), input.signingKey ?? key.privateKey).toString("base64url"),
      signer: statement.signer, authenticated_actor: "registry_operator", operator_label: "registry test",
      created_at: "2026-12-14T00:00:00+00:00", withdrawal: null,
    };
    state.generations = statement.generation as number;
    return state.approval;
  }

  const projection = () => structuredClone({
    app: state.app, version: state.version, document: state.document, declarations: state.declarations,
    served: state.served, approval: state.approval, approval_generations: state.generations,
  });

  const calls: { name: string; args: Json }[] = [];
  const tables: string[] = [];
  const service = { schema: () => ({
    rpc: async (name: string, args: Json = {}) => {
      calls.push({ name, args });
      if (state.rpcThrows) throw new Error("network down");
      if (state.rpcError) return { data: null, error: state.rpcError };
      if (name === "app_registry_resolve") return { data: args.p_slug === state.app.slug ? projection() : null, error: null };
      if (name === "resolve_app_runtime") return { data: structuredClone(state.runtime), error: null };
      if (name === "app_launch_declaration") return { data: structuredClone(state.second.launch ?? null), error: null };
      if (name === "app_network_declaration") return { data: structuredClone(state.second.network ?? null), error: null };
      if (name === "app_panel_declaration") return { data: structuredClone(state.second.panel ?? null), error: null };
      return { data: null, error: null };
    },
    from: (table: string) => {
      tables.push(table);
      const filters: Record<string, unknown> = {};
      const query = {
        select: () => query,
        eq: (column: string, value: unknown) => { filters[column] = value; return query; },
        maybeSingle: async () => {
          if (state.tableErrors[table]) return { data: null, error: state.tableErrors[table] };
          if (table === "app_versions") return { data: state.version, error: null };
          const matches = Object.entries(filters).every(([column, value]) => state.app[column] === value);
          return { data: matches ? state.app : null, error: null };
        },
      };
      return query;
    },
  }) };

  const trust = (overrides: Json = {}) => JSON.stringify({
    profile: APP_REGISTRY_TRUST_PROFILE, environment: RIVER.environment, project: RIVER.project,
    keys: [
      { key_id: keys.a.keyId, public_key: keys.a.publicKey, state: "signing" },
      { key_id: keys.b.keyId, public_key: keys.b.publicKey, state: "verify_only" },
    ],
    revoked_approvals: [],
    ...overrides,
  });
  const environment: Record<string, string | undefined> = {
    NODE_ENV: "test",
    ATUM_APP_REGISTRY_MODE: options.mode ?? "enforce",
    ATUM_APP_REGISTRY_TRUST: trust(),
    // Without an override the bundle would be the six production entries; the synthetic app is
    // database-only unless the test asks for a bundled entry too.
    ATUM_APP_REGISTRATIONS_JSON: JSON.stringify(options.bundled ? [registration] : []),
    ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({ river: { platform_to_app: ["provider-secret"] } }),
  };

  /** A reviewed legacy allowlist naming the live tuple, for the "no approval rows" rule. */
  const legacyAllowlist = (overrides: Json = {}, tupleOverrides: Json = {}) => ({
    profile: APP_REGISTRY_LEGACY_PROFILE, not_after: "2027-03-01T00:00:00Z",
    tuples: { [RIVER.project]: [{ ...tuple(), ...tupleOverrides }] },
    ...overrides,
  });

  return {
    keys, registration, state, service: service as never, environment, calls, tables, tuple, approve, trust,
    legacyAllowlist, documentOf,
    /** Names of the RPCs issued so far. */
    rpcNames: () => calls.map(call => call.name),
  };
}
export type RegistryFixture = ReturnType<typeof registryFixture>;
