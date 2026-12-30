import { createHash, generateKeyPairSync, sign } from "node:crypto";

import { canonicalJson } from "@atum/protocol";

import { AppRegistrationSchema, appRegistrationDigest, configuredAppRegistration, type AppRegistration } from "../app-registration";
import {
  APP_REGISTRATION_APPROVAL_PROFILE,
  APP_REGISTRY_TRUST_PROFILE,
  AppVersionDeclarationsSchema,
  appVersionDeclarationsDigest,
  approvalSigningInput,
} from "../app-registry-statement";

/**
 * A fake `service_role` client for listing tests (plug-and-play B4): many synthetic,
 * database-only apps, each with a signed current approval, answered with the exact
 * shapes `atum.app_registry_active()`, `atum.app_registry_resolve()`, the identity
 * table read and the bundled rule's two table reads return (0651, 0012). Every key is
 * a throwaway generated per fixture; nothing here is a real secret.
 */

type Json = Record<string, unknown>;
const sha256 = (value: string) => createHash("sha256").update(value, "utf8").digest("hex");
const PROJECT = "registry-list-project";
const ENVIRONMENT = "atum-nonprod";

export const uuidFor = (kind: number, index: number) =>
  `${String(kind).padStart(8, "0")}-0000-4000-8000-${String(index).padStart(12, "0")}`;

export interface CatalogApp {
  slug: string;
  appId: string;
  registration: AppRegistration;
  app: Json;
  version: Json;
  document: string;
  declarations: Json;
  served: Record<"launch" | "network" | "panel", Json | null>;
  approval: Json | null;
  generations: number;
}

export function catalogFixture(options: { mode?: string; bundled?: AppRegistration[] } = {}) {
  const { publicKey, privateKey } = generateKeyPairSync("ed25519");
  const keyId = "reg-list-a";
  const template = structuredClone(configuredAppRegistration("moon", {})!) as AppRegistration;
  delete template.agentSources;
  const apps = new Map<string, CatalogApp>();

  const tupleOf = (entry: CatalogApp) => ({
    slug: entry.slug, app_id: entry.appId, app_version_id: entry.version.id as string,
    manifest_digest: entry.version.manifest_digest as string, runtime_kind: "remote" as const,
    runtime_base_url: entry.version.runtime_base_url as string, protocol_version: 0,
    config_digest: entry.version.config_digest as string,
    declarations_digest: appVersionDeclarationsDigest(AppVersionDeclarationsSchema.parse(entry.declarations)),
    evidence_digest: entry.version.conformance_evidence_digest as string,
  });

  function approve(slug: string, approvalIndex = apps.get(slug)!.generations + 1) {
    const entry = apps.get(slug)!;
    const statement = {
      profile: APP_REGISTRATION_APPROVAL_PROFILE, environment: ENVIRONMENT, project: PROJECT,
      approval_id: uuidFor(30_000 + approvalIndex, Number(entry.appId.slice(-12))),
      generation: entry.generations + 1, supersedes: (entry.approval?.approval_id as string | undefined) ?? null,
      key_id: keyId, signer: "operator@atum.test", origin: "operator", ...tupleOf(entry),
      review_digest: sha256(`${slug} review`), issued_at: "2026-12-14T00:00:00Z",
    };
    const text = canonicalJson(statement);
    entry.approval = {
      approval_id: statement.approval_id, operation_id: uuidFor(40_000, Number(entry.appId.slice(-12))),
      app_id: statement.app_id, app_version_id: statement.app_version_id, generation: statement.generation,
      supersedes: statement.supersedes, manifest_digest: statement.manifest_digest, statement: text,
      statement_sha256: sha256(text), key_id: keyId,
      signature: sign(null, approvalSigningInput(text), privateKey).toString("base64url"),
      signer: statement.signer, authenticated_actor: "registry_operator", operator_label: "registry list test",
      created_at: "2026-12-14T00:00:00+00:00", withdrawal: null,
    };
    entry.generations = statement.generation;
  }

  /** Adds a database-only app with a signed current approval. */
  function add(slug: string, input: { rosterOrder?: number; index?: number; avatarSrc?: string | null; status?: string;
    /** `null` removes the connection lane (a feature-removed version). */
    connection?: null } = {}) {
    const index = input.index ?? apps.size + 1;
    const appId = uuidFor(10_000, index);
    const versionId = uuidFor(20_000, index);
    const registration = structuredClone(template);
    registration.appId = appId;
    registration.specialist.id = slug;
    registration.specialist.name = `App ${slug}`;
    registration.specialist.avatarSrc = input.avatarSrc ?? null;
    registration.specialist.rosterOrder = input.rosterOrder ?? index;
    if (input.connection === null) {
      // Intake and history require a connection lane (AppRegistrationSchema).
      registration.connection = null;
      delete registration.intake_profile;
      registration.history = null;
    }
    registration.surface = { web_origin: `https://${slug}.example`, panel_menu: [
      { id: "home", label_en: "Home", label_vi: "Trang chính", icon: "future-icon", path: "/embedded" },
    ], composer_actions: [] };
    const panel = null;
    const entry: CatalogApp = {
      slug, appId, registration,
      app: { id: appId, slug, display_name: `App ${slug}`, status: input.status ?? "active", active_version_id: versionId,
        room_context_profile: null, advisory_context_profile: null, verification_tier: "verified" },
      version: { id: versionId, app_id: appId, version: "1.0.0", status: "approved", conformance_status: "passed",
        manifest_digest: appRegistrationDigest(registration), runtime_kind: "remote", runtime_base_url: `https://${slug}.example`,
        protocol_version: 0, config_digest: sha256(`${slug} config`), conformance_evidence_digest: sha256(`${slug} evidence`) },
      document: canonicalJson(AppRegistrationSchema.parse(registration)),
      declarations: { app_version_id: versionId, return_uris: [], lifecycle: null,
        launch: { profile: "atum.app-launch/1", path: "/atum/launch", session_route_ids: ["home"], audience: null, embed: false },
        network_origins: [], action_capabilities: [], panel },
      served: {
        launch: { endpoint_id: uuidFor(50_000, index), app_version_id: versionId, profile: "atum.app-launch/1",
          path: "/atum/launch", session_route_ids: ["home"], declaration_digest: sha256("launch"), embed: null },
        network: { app_version_id: versionId, network_origins: [] },
        panel: null,
      },
      approval: null,
      generations: 0,
    };
    apps.set(slug, entry);
    approve(slug);
    return entry;
  }

  /** Withdraws the current generation, as `app_registry_approval_withdraw` records it. */
  function withdraw(slug: string) {
    const entry = apps.get(slug)!;
    entry.approval = { ...entry.approval!, withdrawal: { withdrawn_at: "2026-12-14T00:01:00+00:00", reason: "test" } };
  }

  const projection = (entry: CatalogApp) => structuredClone({
    app: entry.app, version: entry.version, document: entry.document, declarations: entry.declarations,
    served: entry.served, approval: entry.approval, approval_generations: entry.generations,
  });

  const state = {
    activeError: null as unknown,
    activeThrows: false,
    identityError: null as unknown,
    /** RPC answers by name, beyond the registry reads. */
    rpc: {} as Record<string, (args: Json) => { data: unknown; error: unknown }>,
  };
  const calls: { name: string; args: Json }[] = [];
  const tableReads: { table: string; filters: Json }[] = [];
  const service = { schema: () => ({
    rpc: async (name: string, args: Json = {}) => {
      calls.push({ name, args });
      if (name === "app_registry_active") {
        if (state.activeThrows) throw new Error("network down");
        if (state.activeError) return { data: null, error: state.activeError };
        const rows = [...apps.values()].filter(entry => entry.app.status === "active" && entry.app.active_version_id)
          .sort((left, right) => (left.slug < right.slug ? -1 : left.slug > right.slug ? 1 : 0)).slice(0, 101);
        return { data: rows.map(projection), error: null };
      }
      if (name === "app_registry_resolve") {
        const entry = apps.get(String(args.p_slug));
        return { data: entry ? projection(entry) : null, error: null };
      }
      const answer = state.rpc[name];
      if (answer) return answer(args);
      return { data: null, error: { message: `unexpected rpc ${name}` } };
    },
    from: (table: string) => {
      const filters: Json = {};
      const query = {
        select: () => query,
        in: (_column: string, ids: string[]) => state.identityError ? { data: null, error: state.identityError }
          : { data: [...apps.values()].filter(app => ids.includes(app.appId)).map(entry => entry.app), error: null },
        eq: (column: string, value: unknown) => { filters[column] = value; return query; },
        maybeSingle: async () => {
          tableReads.push({ table, filters: { ...filters } });
          if (table === "apps") {
            if (state.identityError) return { data: null, error: state.identityError };
            const entry = [...apps.values()].find(candidate =>
              Object.entries(filters).every(([column, value]) => candidate.app[column] === value));
            return { data: entry ? structuredClone(entry.app) : null, error: null };
          }
          if (table === "app_versions") {
            const entry = [...apps.values()].find(candidate => candidate.version.id === filters.id);
            return { data: entry ? structuredClone(entry.version) : null, error: null };
          }
          return { data: null, error: { message: `unexpected table ${table}` } };
        },
      };
      return query;
    },
  }) };

  const environment: Record<string, string | undefined> = {
    NODE_ENV: "test",
    ATUM_APP_REGISTRY_MODE: options.mode ?? "enforce",
    ATUM_APP_REGISTRY_TRUST: JSON.stringify({
      profile: APP_REGISTRY_TRUST_PROFILE, environment: ENVIRONMENT, project: PROJECT,
      keys: [{ key_id: keyId, public_key: publicKey.export({ format: "jwk" }).x, state: "signing" }],
      revoked_approvals: [],
    }),
    ATUM_APP_REGISTRATIONS_JSON: JSON.stringify(options.bundled ?? []),
  };

  return {
    apps, add, approve, withdraw, state, calls, tableReads, service: service as never, environment,
    rpcNames: () => calls.map(call => call.name),
    activeReads: () => calls.filter(call => call.name === "app_registry_active").length,
  };
}
export type CatalogFixture = ReturnType<typeof catalogFixture>;
