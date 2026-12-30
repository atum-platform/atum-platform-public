// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { resetCatalogOmissionLog } from "../app-catalog-omission";
import { AppRegistrationSchema, appRegistrationDigest, configuredAppRegistration, resolveAppRegistration } from "../app-registration";
import {
  appIdentityById,
  appIdentityBySlug,
  appRegistryMode,
  resolveVerifiedApp,
  type ResolveVerifiedAppOptions,
  type VerifiedAppResolution,
} from "../app-registry";
import { flushAppRegistryShadow, resetAppRegistryShadow } from "../app-registry-shadow";
import { RIVER, generateRegistryKey, registryFixture, sha256, type RegistryFixture } from "./app-registry-fixture";

const resolve = (f: RegistryFixture, options?: ResolveVerifiedAppOptions, slug = "river") =>
  resolveVerifiedApp(slug, f.service, f.environment, options);

/** A refusal's status and closed reason. */
async function refusal(f: RegistryFixture, options?: ResolveVerifiedAppOptions) {
  const result = await resolve(f, options);
  if (result.status === "ready") throw new Error("expected a refusal, got ready");
  return [result.status, result.reason];
}

function ready(result: VerifiedAppResolution) {
  if (result.status !== "ready") throw new Error(`expected ready, got ${result.status}:${result.reason}`);
  return result;
}

const lines = (spy: { mock: { calls: unknown[][] } }, prefix: string) =>
  spy.mock.calls.map(([line]) => String(line)).filter(line => line.startsWith(prefix));

let warn: { mock: { calls: unknown[][] } };
beforeEach(() => {
  resetCatalogOmissionLog();
  resetAppRegistryShadow();
  warn = vi.spyOn(console, "warn").mockImplementation(() => {});
});

describe("ATUM_APP_REGISTRY_MODE", () => {
  it("is off when unset and accepts only the three exact values", () => {
    expect(appRegistryMode({})).toBe("off");
    for (const mode of ["off", "shadow", "enforce"]) expect(appRegistryMode({ ATUM_APP_REGISTRY_MODE: mode })).toBe(mode);
    for (const mode of ["", " enforce", "ENFORCE", "enforced", "on", "true"]) {
      expect(appRegistryMode({ ATUM_APP_REGISTRY_MODE: mode })).toBe("invalid");
    }
  });

  it("off is the bundled rule: two table reads and no registry call", async () => {
    const f = registryFixture({ bundled: true });
    delete f.environment.ATUM_APP_REGISTRY_MODE;
    delete f.environment.ATUM_APP_REGISTRY_TRUST;
    const result = ready(await resolve(f));
    expect(result).toMatchObject({ mode: "off", verified: null, shadow: null, appId: RIVER.appId, appVersionId: RIVER.versionId });
    expect(f.calls).toEqual([]);
    expect(f.tables).toEqual(["apps", "app_versions"]);
    // The wrapper returns exactly the frozen keys.
    expect(Object.keys(await resolveAppRegistration("river", f.service, f.environment)).sort()).toEqual([
      "advisoryProfile", "appId", "appVersionId", "registration", "roomProfile", "runtimeKind", "specialist", "status",
      "verificationTier",
    ]);
  });

  it("off does not know a database-only app, and reads nothing for it", async () => {
    const f = registryFixture({ mode: "off" });
    f.approve();
    expect(await resolve(f)).toEqual({ status: "not_found", mode: "off", reason: null, shadow: null });
    expect([f.calls, f.tables]).toEqual([[], []]);
  });

  it.each(["", "enforced", "ENFORCE"])("an invalid mode %j fails closed without reading anything", async mode => {
    const f = registryFixture({ bundled: true, mode });
    f.approve();
    expect(await resolve(f)).toEqual({ status: "temporarily_unavailable", mode: "invalid", reason: "registry_mode_invalid", shadow: null });
    expect(await resolveAppRegistration("river", f.service, f.environment)).toEqual({ status: "temporarily_unavailable" });
    expect([f.calls, f.tables]).toEqual([[], []]);
    expect(lines(warn, "[apps] catalog_omitted")).toEqual(["[apps] catalog_omitted app=unknown reason=registry_mode_invalid"]);
  });

  it.each([
    ["absent", undefined],
    ["not JSON", "{"],
    ["an unknown key", JSON.stringify({ profile: "atum.app-registry-trust/1", environment: "atum-nonprod", project: RIVER.project, keys: [], revoked_approvals: [], allow: [] })],
  ])("enforce with a trust configuration that is %s is unavailable, never a denial", async (_name, value) => {
    const f = registryFixture({ bundled: true });
    f.approve();
    if (value === undefined) delete f.environment.ATUM_APP_REGISTRY_TRUST;
    else f.environment.ATUM_APP_REGISTRY_TRUST = value;
    expect(await refusal(f)).toEqual(["temporarily_unavailable", "registry_trust_config_invalid"]);
    expect([f.calls, f.tables]).toEqual([[], []]);
  });
});

describe("registry resolution in enforce: the outcome table", () => {
  it("serves a database-only app whose current generation is accepted, from the one read", async () => {
    const f = registryFixture();
    f.approve();
    const result = ready(await resolve(f));
    expect(result).toMatchObject({
      status: "ready", mode: "enforce", appId: RIVER.appId, appVersionId: RIVER.versionId, runtimeKind: "remote",
      roomProfile: "atum.turn-room/2", advisoryProfile: null, verificationTier: "verified", shadow: null,
      manifestDigest: appRegistrationDigest(f.registration),
    });
    expect(result.registration).toEqual(f.registration);
    expect(result.specialist).toBe(result.registration.specialist);
    expect(result.verified).toEqual({
      source: "db_approval",
      tuple: f.tuple(),
      approval: {
        approvalId: RIVER.approvalId, generation: 1, keyId: "reg-test-a", keyState: "signing",
        statementSha256: f.state.approval!.statement_sha256,
      },
      served: f.state.served,
    });
    expect(f.rpcNames()).toEqual(["app_registry_resolve"]);
    expect(f.calls[0]!.args).toEqual({ p_slug: "river" });
    expect(f.tables).toEqual([]);
    expect(warn).not.toHaveBeenCalled();
  });

  it("the wrapper drops everything the registry added", async () => {
    const f = registryFixture();
    f.approve();
    const wrapped = await resolveAppRegistration("river", f.service, f.environment);
    expect(Object.keys(wrapped).sort()).toEqual([
      "advisoryProfile", "appId", "appVersionId", "registration", "roomProfile", "runtimeKind", "specialist", "status",
      "verificationTier",
    ]);
    f.state.approval!.withdrawal = { reason: "withdrawn" };
    expect(await resolveAppRegistration("river", f.service, f.environment)).toEqual({ status: "feature_unavailable" });
  });

  it("accepts an approval signed by a verify-only key", async () => {
    const f = registryFixture();
    f.approve({ key: f.keys.b });
    expect(ready(await resolve(f)).verified!.approval).toMatchObject({ keyId: "reg-test-b", keyState: "verify_only" });
  });

  it("normalizes the slug as the bundled lookup does, and never reads for a non-slug", async () => {
    const f = registryFixture();
    f.approve();
    expect((await resolve(f, undefined, "  River ")).status).toBe("ready");
    expect(await resolve(f, undefined, "river/../moon")).toMatchObject({ status: "not_found", reason: null });
    expect(f.rpcNames()).toEqual(["app_registry_resolve"]);
  });

  it("an app unknown to the database and the bundle is not found; a bundled one is app_missing", async () => {
    const f = registryFixture({ bundled: true });
    expect(await resolve(f, undefined, "nosuchapp")).toMatchObject({ status: "not_found", reason: null });
    f.state.app.slug = "elsewhere";
    expect(await refusal(f)).toEqual(["feature_unavailable", "app_missing"]);
    expect(lines(warn, "[apps]")).toEqual(["[apps] catalog_omitted app=river reason=app_missing"]);
  });

  it.each([
    ["an RPC error", (f: RegistryFixture) => { f.state.rpcError = { message: "offline" }; }],
    ["a thrown exception", (f: RegistryFixture) => { f.state.rpcThrows = true; }],
    ["a projection with no served block", (f: RegistryFixture) => { delete (f.state as { served?: unknown }).served; }],
    ["an approval row without its withdrawal column", (f: RegistryFixture) => { delete f.state.approval!.withdrawal; }],
    ["a non-numeric generation count", (f: RegistryFixture) => { (f.state as { generations: unknown }).generations = "1"; }],
  ])("%s is temporarily unavailable, never a denial or a fallback", async (_name, mutate) => {
    const f = registryFixture({ bundled: true });
    f.approve();
    mutate(f);
    expect(await refusal(f)).toEqual(["temporarily_unavailable", "lookup_failed"]);
    expect(f.tables).toEqual([]);
  });

  it.each([
    ["app_inactive", (f: RegistryFixture) => { f.state.app.status = "disabled"; }],
    ["no_active_version", (f: RegistryFixture) => { f.state.app.active_version_id = null; }],
    ["version_missing", (f: RegistryFixture) => { f.state.version = null; }],
    ["runtime_kind_invalid", (f: RegistryFixture) => { f.state.version!.runtime_kind = "lambda"; }],
    ["version_mismatch", (f: RegistryFixture) => { f.state.version!.app_id = "99999999-9999-4999-8999-999999999999"; }],
    ["version_not_approved", (f: RegistryFixture) => { f.state.version!.status = "draft"; }],
    ["conformance_not_passed", (f: RegistryFixture) => { f.state.version!.conformance_status = "untested"; }],
  ])("keeps the existing check and its reason: %s", async (reason, mutate) => {
    const f = registryFixture();
    f.approve();
    mutate(f);
    expect(await refusal(f)).toEqual(["feature_unavailable", reason]);
    expect(lines(warn, "[apps]")).toEqual([`[apps] catalog_omitted app=river reason=${reason}`]);
  });

  it("a bundled entry for the slug must agree on the app id", async () => {
    const f = registryFixture({ bundled: true });
    f.approve();
    f.environment.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify([{ ...f.registration, appId: "99999999-9999-4999-8999-999999999999" }]);
    expect(await refusal(f)).toEqual(["feature_unavailable", "app_id_mismatch"]);
  });

  it("checks in the existing order: an inactive app is reported before its missing approval", async () => {
    const f = registryFixture();
    f.state.app.status = "disabled";
    expect(await refusal(f)).toEqual(["feature_unavailable", "app_inactive"]);
  });
});

describe("registry resolution in enforce: the stored document", () => {
  /** Re-pin the version to whatever document text is stored, so only the rule under test fails. */
  const repin = (f: RegistryFixture, document: string) => {
    f.state.document = document;
    f.state.version!.manifest_digest = sha256(document);
    f.approve();
  };

  it.each([
    ["one changed byte", (f: RegistryFixture) => { f.approve(); f.state.document = f.state.document!.replace("River", "Rivex"); }],
    ["a document absent under an approval", (f: RegistryFixture) => { f.approve(); f.state.document = null; }],
    ["text that is not JSON", (f: RegistryFixture) => repin(f, "not json")],
    ["JSON the registration schema refuses", (f: RegistryFixture) => repin(f, JSON.stringify({ appId: RIVER.appId, specialist: { id: "river" } }))],
    ["an unknown key", (f: RegistryFixture) => repin(f, f.documentOf(f.registration).replace("{", '{"aaa":1,'))],
    ["bytes that are not the canonical projection", (f: RegistryFixture) => repin(f, JSON.stringify(JSON.parse(f.state.document!), null, 1))],
    // Moon's real, schema-valid private sources: the stored bytes must be the public projection only.
    ["private agentSources in the stored bytes", (f: RegistryFixture) => repin(f, f.documentOf({
      ...f.registration, agentSources: configuredAppRegistration("moon", {})!.agentSources! }))],
    ["a document that names another slug", (f: RegistryFixture) => repin(f, f.documentOf({ ...f.registration, specialist: { ...f.registration.specialist, id: "delta" } }))],
    ["a document that names another app", (f: RegistryFixture) => repin(f, f.documentOf({ ...f.registration, appId: "99999999-9999-4999-8999-999999999999" }))],
  ])("refuses %s as registry_document_invalid", async (_name, mutate) => {
    const f = registryFixture({ bundled: true });
    mutate(f);
    expect(await refusal(f)).toEqual(["feature_unavailable", "registry_document_invalid"]);
    expect(f.tables).toEqual([]);
  });
});

it("the agentSources case above is refused by the registry, not by the registration schema", () => {
  const f = registryFixture();
  const withSources = { ...f.registration, agentSources: configuredAppRegistration("moon", {})!.agentSources! };
  expect(withSources.agentSources.length).toBeGreaterThan(0);
  expect(AppRegistrationSchema.safeParse(JSON.parse(f.documentOf(withSources))).success).toBe(true);
  expect(f.documentOf(withSources)).not.toBe(f.documentOf(f.registration));
});

describe("registry resolution in enforce: the approval", () => {
  it("a withdrawn current generation is final, even where the legacy allowlist lists the tuple", async () => {
    const f = registryFixture({ bundled: true });
    f.approve();
    f.state.approval!.withdrawal = { approval_id: RIVER.approvalId, reason: "operator withdrawal" };
    expect(await refusal(f, { legacyAllowlist: f.legacyAllowlist() })).toEqual(["feature_unavailable", "registry_approval_withdrawn"]);
    expect(f.tables).toEqual([]);
  });

  it("only the current generation counts: an older valid generation never comes back", async () => {
    const f = registryFixture();
    // Generation 1 was valid; the database returns only generation 2, which is withdrawn.
    f.approve({ generation: 2, supersedes: RIVER.approvalId, approvalId: "33333333-3333-4333-8333-333333333334" });
    f.state.approval!.withdrawal = { reason: "superseding generation withdrawn" };
    expect(await refusal(f)).toEqual(["feature_unavailable", "registry_approval_withdrawn"]);
  });

  it("refuses a signed first approval replayed over a newer generation of that version", async () => {
    const f = registryFixture({ bundled: true });
    f.approve({ generation: 3 }); // Two earlier approvals were for other versions.
    f.state.generations = 1;
    expect((await resolve(f)).status).toBe("ready");
    f.state.generations = 2;
    expect(await refusal(f, { legacyAllowlist: f.legacyAllowlist() })).toEqual(["feature_unavailable", "registry_statement_mismatch"]);
  });

  it.each([
    ["a statement changed after signing", "registry_signature_invalid",
      (f: RegistryFixture) => { f.state.approval!.statement = (f.state.approval!.statement as string).replace('"generation":1', '"generation":2'); }],
    ["a statement that is not canonical JSON", "registry_signature_invalid",
      (f: RegistryFixture) => { f.state.approval!.statement = `${f.state.approval!.statement} `; }],
    ["another signature of the right shape", "registry_signature_invalid",
      (f: RegistryFixture) => { f.approve({ signingKey: generateRegistryKey("x").privateKey }); }],
    ["a truncated signature", "registry_signature_invalid",
      (f: RegistryFixture) => { f.state.approval!.signature = (f.state.approval!.signature as string).slice(0, 85); }],
    ["a key the trust configuration does not hold", "registry_key_unknown",
      (f: RegistryFixture) => { f.environment.ATUM_APP_REGISTRY_TRUST = f.trust({ keys: [{ key_id: "reg-test-b", public_key: f.keys.b.publicKey, state: "verify_only" }] }); }],
    ["a key id that now names a different public key", "registry_signature_invalid",
      (f: RegistryFixture) => { f.environment.ATUM_APP_REGISTRY_TRUST = f.trust({ keys: [{ key_id: "reg-test-a", public_key: f.keys.b.publicKey, state: "signing" }] }); }],
    ["a signed approval id on the deny list", "registry_approval_revoked",
      (f: RegistryFixture) => { f.environment.ATUM_APP_REGISTRY_TRUST = f.trust({ revoked_approvals: [RIVER.approvalId] }); }],
    ["a statement for another environment", "registry_statement_mismatch",
      (f: RegistryFixture) => { f.approve({ statement: { environment: "atum-prod" } }); }],
    ["a statement for another project", "registry_statement_mismatch",
      (f: RegistryFixture) => { f.approve({ statement: { project: "some-other-project" } }); }],
    ["a statement for another slug", "registry_statement_mismatch",
      (f: RegistryFixture) => { f.approve({ statement: { slug: "delta" } }); }],
    ["a missing approval row under a non-zero generation count", "registry_statement_mismatch",
      (f: RegistryFixture) => { f.state.approval = null; }],
  ])("refuses %s with no fallback", async (_name, reason, mutate) => {
    // A bundled entry exists and would be served by the bundled rule; enforce never consults it.
    const f = registryFixture({ bundled: true });
    f.approve();
    mutate(f);
    expect(await refusal(f, { legacyAllowlist: f.legacyAllowlist() })).toEqual(["feature_unavailable", reason]);
    expect(f.rpcNames()).toEqual(["app_registry_resolve"]);
    expect(f.tables).toEqual([]);
    expect(lines(warn, "[apps]")).toEqual([`[apps] catalog_omitted app=river reason=${reason}`]);
  });

  it.each(["approval_id", "app_id", "app_version_id", "generation", "supersedes", "manifest_digest", "key_id", "signer", "statement_sha256"])(
    "row equality: a row whose %s column differs from its own statement is refused", async column => {
      const f = registryFixture();
      f.approve();
      f.state.approval![column] = column === "generation" ? 7
        : column === "supersedes" ? "99999999-9999-4999-8999-999999999999"
        : column === "statement_sha256" || column === "manifest_digest" ? "0".repeat(64)
        : column === "key_id" ? "reg-test-b" : column === "signer" ? "someone@atum.test"
        : "99999999-9999-4999-8999-999999999999";
      expect(await refusal(f)).toEqual(["feature_unavailable", "registry_statement_mismatch"]);
    });

  it("the deny list is checked against the signed id: relabelling the row does not step around it", async () => {
    const f = registryFixture();
    f.approve();
    const relabelled = "99999999-9999-4999-8999-999999999999";
    f.environment.ATUM_APP_REGISTRY_TRUST = f.trust({ revoked_approvals: [RIVER.approvalId] });
    // The row now carries an id that is not on the deny list. Its statement still does.
    f.state.approval!.approval_id = relabelled;
    expect((await refusal(f))[0]).toBe("feature_unavailable");
    // Listing the relabelled id instead does not help the row either: it no longer equals its statement.
    f.environment.ATUM_APP_REGISTRY_TRUST = f.trust({ revoked_approvals: [relabelled] });
    expect(await refusal(f)).toEqual(["feature_unavailable", "registry_statement_mismatch"]);
    // And the honest row with the signed id listed is refused as revoked.
    f.state.approval!.approval_id = RIVER.approvalId;
    f.environment.ATUM_APP_REGISTRY_TRUST = f.trust({ revoked_approvals: [RIVER.approvalId] });
    expect(await refusal(f)).toEqual(["feature_unavailable", "registry_approval_revoked"]);
  });

  it.each([
    ["runtime_kind", (f: RegistryFixture) => { f.state.version!.runtime_kind = "internal"; f.state.version!.runtime_base_url = null; }],
    ["runtime_base_url", (f: RegistryFixture) => { f.state.version!.runtime_base_url = "https://attacker.example"; }],
    ["protocol_version", (f: RegistryFixture) => { f.state.version!.protocol_version = 1; }],
    ["config_digest", (f: RegistryFixture) => { f.state.version!.config_digest = sha256("another build"); }],
    ["conformance_evidence_digest", (f: RegistryFixture) => { f.state.version!.conformance_evidence_digest = sha256("other evidence"); }],
    ["conformance_evidence_digest (absent)", (f: RegistryFixture) => { f.state.version!.conformance_evidence_digest = null; }],
    ["the pin", (f: RegistryFixture) => {
      const other = "77777777-7777-4777-8777-777777777777";
      f.state.app.active_version_id = other; f.state.version!.id = other; f.state.declarations.app_version_id = other;
    }],
    ["a declared return URI", (f: RegistryFixture) => { (f.state.declarations.return_uris as string[]).push("https://attacker.example/return"); }],
    ["a declared network origin", (f: RegistryFixture) => {
      (f.state.declarations.network_origins as unknown[]).push({ origin: "https://attacker.example", kinds: ["connect"] });
    }],
    ["the declared launch path", (f: RegistryFixture) => { (f.state.declarations.launch as { path: string }).path = "/atum/other"; }],
    ["the declared panel", (f: RegistryFixture) => { (f.state.declarations.panel as { default_page: string }).default_page = "chat"; }],
    ["declarations that are not a declaration set", (f: RegistryFixture) => { f.state.declarations = { app_version_id: RIVER.versionId }; }],
  ])("field equality: live %s that differs from the signed statement is refused", async (_name, mutate) => {
    const f = registryFixture();
    f.approve();
    mutate(f);
    expect(await refusal(f)).toEqual(["feature_unavailable", "registry_statement_mismatch"]);
  });

  it("an internal runtime verifies with a null URL on both sides", async () => {
    const f = registryFixture({ runtimeKind: "internal" });
    f.approve();
    const result = ready(await resolve(f));
    expect(result.runtimeKind).toBe("internal");
    expect(result.verified!.tuple.runtime_base_url).toBeNull();
    delete f.state.version!.runtime_base_url;
    expect(await refusal(f)).toEqual(["feature_unavailable", "registry_statement_mismatch"]);
    // A URL appearing on an internal runtime is not a tuple any statement can sign.
    f.state.version!.runtime_base_url = "https://river.example";
    expect(await refusal(f)).toEqual(["feature_unavailable", "registry_statement_mismatch"]);
  });
});

describe("registry resolution in enforce: no approval rows and the legacy allowlist", () => {
  const before = { now: new Date("2027-02-28T23:59:59Z") };

  it("serves the bundled entry when the complete live tuple is listed and unexpired", async () => {
    const f = registryFixture({ bundled: true });
    f.state.document = null; // The backfill has not stored documents yet.
    const result = ready(await resolve(f, { ...before, legacyAllowlist: f.legacyAllowlist() }));
    expect(result.verified).toEqual({ source: "legacy_allowlist", tuple: f.tuple(), approval: null, served: f.state.served });
    expect(result.registration).toEqual(f.registration);
    expect(f.tables).toEqual([]);
  });

  it("the shipped allowlist is a valid, empty stub: nothing is served from it", async () => {
    const f = registryFixture({ bundled: true });
    expect(await refusal(f, before)).toEqual(["feature_unavailable", "registry_approval_missing"]);
    expect(lines(warn, "[apps]")).toEqual(["[apps] catalog_omitted app=river reason=registry_approval_missing"]);
  });

  it("stops applying at not_after", async () => {
    const f = registryFixture({ bundled: true });
    const legacyAllowlist = f.legacyAllowlist();
    expect((await resolve(f, { now: new Date("2027-02-28T23:59:59Z"), legacyAllowlist })).status).toBe("ready");
    for (const now of ["2027-03-01T00:00:00Z", "2031-01-01T00:00:00Z"]) {
      expect(await refusal(f, { now: new Date(now), legacyAllowlist })).toEqual(["feature_unavailable", "registry_approval_missing"]);
    }
  });

  it("cannot complete a legacy tuple by inventing a null internal URL", async () => {
    const f = registryFixture({ bundled: true, runtimeKind: "internal" });
    const legacyAllowlist = f.legacyAllowlist();
    delete f.state.version!.runtime_base_url;
    expect(await refusal(f, { ...before, legacyAllowlist })).toEqual(["feature_unavailable", "registry_approval_missing"]);
  });

  it.each([
    ["slug", "delta"],
    ["app_id", "99999999-9999-4999-8999-999999999999"],
    ["app_version_id", "99999999-9999-4999-8999-999999999999"],
    ["manifest_digest", sha256("m")],
    ["runtime_kind", "internal"],
    ["runtime_base_url", "https://other.example"],
    ["protocol_version", 1],
    ["config_digest", sha256("c")],
    ["declarations_digest", sha256("d")],
    ["evidence_digest", sha256("e")],
  ])("a listed tuple that differs only in %s does not match", async (key, value) => {
    const f = registryFixture({ bundled: true });
    const overrides = key === "runtime_kind" ? { runtime_kind: value, runtime_base_url: null } : { [key]: value };
    expect(await refusal(f, { ...before, legacyAllowlist: f.legacyAllowlist({}, overrides) }))
      .toEqual(["feature_unavailable", "registry_approval_missing"]);
  });

  it.each([
    ["a tuple listed for another project", (f: RegistryFixture) => ({ ...f.legacyAllowlist(), tuples: { "another-project": [f.tuple()] } })],
    ["a tuple missing one of its ten keys", (f: RegistryFixture) => {
      const { evidence_digest: _dropped, ...nine } = f.tuple();
      return { ...f.legacyAllowlist(), tuples: { [RIVER.project]: [nine] } };
    }],
    ["a file that is not an allowlist", () => ({ tuples: {} })],
  ])("%s is not listed", async (_name, build) => {
    const f = registryFixture({ bundled: true });
    expect(await refusal(f, { ...before, legacyAllowlist: build(f) })).toEqual(["feature_unavailable", "registry_approval_missing"]);
  });

  it("any approval row disables the allowlist, an invalid one included", async () => {
    const f = registryFixture({ bundled: true });
    const legacyAllowlist = f.legacyAllowlist();
    f.approve({ signingKey: generateRegistryKey("x").privateKey });
    expect(await refusal(f, { ...before, legacyAllowlist })).toEqual(["feature_unavailable", "registry_signature_invalid"]);
  });

  it("needs a bundled entry: a database-only app is never served from the allowlist", async () => {
    const f = registryFixture();
    expect(await refusal(f, { ...before, legacyAllowlist: f.legacyAllowlist() })).toEqual(["feature_unavailable", "registry_approval_missing"]);
  });

  it("needs the bundled entry to hash to the pin", async () => {
    const f = registryFixture({ bundled: true });
    f.state.document = null;
    f.state.version!.manifest_digest = sha256("a different registration");
    expect(await refusal(f, { ...before, legacyAllowlist: f.legacyAllowlist() })).toEqual(["feature_unavailable", "registry_approval_missing"]);
  });
});

describe("registry resolution in enforce: declarations bound at use", () => {
  it.each([
    ["launch path", (f: RegistryFixture) => { f.state.served.launch!.path = "/atum/other"; }],
    ["launch profile", (f: RegistryFixture) => { f.state.served.launch!.profile = "atum.app-launch/2"; }],
    ["launch session routes", (f: RegistryFixture) => { f.state.served.launch!.session_route_ids = ["library", "chat"]; }],
    ["launch embed", (f: RegistryFixture) => { f.state.served.launch!.embed = { profile: "atum.panel/1", chrome: "host" }; }],
    ["launch version id", (f: RegistryFixture) => { f.state.served.launch!.app_version_id = "77777777-7777-4777-8777-777777777777"; }],
    ["network: an added origin", (f: RegistryFixture) => {
      (f.state.served.network!.network_origins as unknown[]).push({ origin: "https://attacker.example", kinds: ["connect"] });
    }],
    ["network: a widened kind", (f: RegistryFixture) => {
      (f.state.served.network!.network_origins as { kinds: string[] }[])[0]!.kinds = ["connect", "img"];
    }],
    ["network: extra grant fields", (f: RegistryFixture) => {
      (f.state.served.network!.network_origins as Record<string, unknown>[])[0]!.extra = true;
    }],
    ["malformed panel", (f: RegistryFixture) => { (f.state.served as Record<string, unknown>).panel = []; }],
    ["network version id", (f: RegistryFixture) => { f.state.served.network!.app_version_id = "77777777-7777-4777-8777-777777777777"; }],
    ["panel", (f: RegistryFixture) => { (f.state.served.panel!.panel as { default_page: string }).default_page = "chat"; }],
    ["panel version id", (f: RegistryFixture) => { f.state.served.panel!.app_version_id = "77777777-7777-4777-8777-777777777777"; }],
  ])("a served %s that differs from the verified declarations is declaration_mismatch", async (_name, mutate) => {
    const f = registryFixture();
    f.approve();
    mutate(f);
    expect(await refusal(f)).toEqual(["temporarily_unavailable", "declaration_mismatch"]);
    expect(lines(warn, "[apps]")).toEqual(["[apps] catalog_omitted app=river reason=declaration_mismatch"]);
  });

  it("a served projection with no verified declaration behind it is a mismatch", async () => {
    const f = registryFixture();
    f.state.declarations.launch = null;
    f.state.declarations.panel = null;
    f.approve();
    expect(await refusal(f)).toEqual(["temporarily_unavailable", "declaration_mismatch"]);
  });

  it("preserves launch route order and binds the complete v2 embed object", async () => {
    const f = registryFixture();
    f.state.declarations.launch = {
      profile: "atum.app-launch/2", path: "/atum/launch", session_route_ids: ["chat", "library"],
      audience: "https://river.example", embed: true,
    };
    const launch = f.state.served.launch!;
    launch.profile = "atum.app-launch/2";
    launch.session_route_ids = ["chat", "library"];
    launch.embed = { chrome: "host", profile: "atum.panel/1" };
    f.approve();
    expect((await resolve(f)).status).toBe("ready");
    launch.session_route_ids = ["library", "chat"];
    expect(await refusal(f)).toEqual(["temporarily_unavailable", "declaration_mismatch"]);
    launch.session_route_ids = ["chat", "library"];
    launch.embed = { chrome: "other", profile: "atum.panel/1" };
    expect(await refusal(f)).toEqual(["temporarily_unavailable", "declaration_mismatch"]);
    delete launch.embed;
    expect(await refusal(f)).toEqual(["temporarily_unavailable", "declaration_mismatch"]);
  });

  it("an absent served projection is accepted as not enabled", async () => {
    const f = registryFixture();
    f.approve();
    f.state.served.launch = null;
    f.state.served.panel = null;
    expect(ready(await resolve(f)).verified!.served).toEqual({ launch: null, network: f.state.served.network, panel: null });
  });

  it("row order and the order of kinds are not part of the binding", async () => {
    const f = registryFixture();
    f.approve();
    (f.state.served.network!.network_origins as unknown[]).reverse();
    expect((await resolve(f)).status).toBe("ready");
  });
});

describe("shadow", () => {
  const shadowLines = () => lines(warn, "[app-registry] shadow_mismatch").map(line => JSON.parse(line.slice(line.indexOf("{"))));

  it("serves the bundled result and computes the registry result first, with no fallback", async () => {
    const f = registryFixture({ bundled: true, mode: "shadow" });
    f.approve();
    const order: string[] = [];
    const schema = (f.service as unknown as { schema: () => { rpc: (...args: unknown[]) => unknown; from: (table: string) => unknown } }).schema();
    const service = { schema: () => ({
      rpc: (...args: unknown[]) => { order.push("registry"); return schema.rpc(...args); },
      from: (table: string) => { order.push(table); return schema.from(table); },
    }) } as never;
    const result = ready(await resolveVerifiedApp("river", service, f.environment));
    expect(order).toEqual(["registry", "apps", "app_versions"]);
    expect(result).toMatchObject({ mode: "shadow", verified: null, appVersionId: RIVER.versionId });
    expect(result.shadow).toMatchObject({ status: "ready", verified: { source: "db_approval" } });
    expect(shadowLines()).toEqual([]);
    const info = vi.spyOn(console, "info").mockImplementation(() => {});
    flushAppRegistryShadow();
    expect(JSON.parse(String(info.mock.calls[0]![0]).replace("[app-registry] shadow_counts ", "")).counts)
      .toEqual([{ slug: "river", entry_point: "resolve", equal: true, count: 1 }]);
  });

  it("records a missing approval as the registry's own reason, not hidden by the bundle", async () => {
    const f = registryFixture({ bundled: true, mode: "shadow" });
    const result = ready(await resolve(f));
    expect(result.shadow).toMatchObject({ status: "feature_unavailable", reason: "registry_approval_missing" });
    expect(shadowLines()).toEqual([{
      slug: "river", entry_point: "resolve", detail: "resolution",
      bundled: { status: "ready", reason: null, app_version_id: RIVER.versionId, manifest_digest: appRegistrationDigest(f.registration) },
      db: {
        status: "feature_unavailable", reason: "registry_approval_missing", app_version_id: RIVER.versionId,
        manifest_digest: appRegistrationDigest(f.registration), source: null, key_id: null, generation: null,
        runtime_url_sha256: null, declarations_digest: null,
      },
      projection_equal: null,
    }]);
    // The served refusal log is the bundled rule's alone; a shadow refusal never prints as an omission.
    expect(lines(warn, "[apps]")).toEqual([]);
  });

  it("does not hide a missing approval behind a different bundled denial", async () => {
    const f = registryFixture({ bundled: true, mode: "shadow" });
    const successor = structuredClone(f.registration);
    successor.specialist.name = "River Two";
    f.state.document = f.documentOf(successor);
    f.state.version!.manifest_digest = sha256(f.state.document);
    expect(await resolve(f)).toMatchObject({ status: "feature_unavailable", reason: "fingerprint_mismatch" });
    expect(shadowLines()[0]).toMatchObject({
      bundled: { reason: "fingerprint_mismatch", app_version_id: RIVER.versionId, manifest_digest: f.state.version!.manifest_digest },
      db: { reason: "registry_approval_missing" },
    });
  });

  it("records the registry's tuple evidence when the two sides are both ready and differ", async () => {
    const f = registryFixture({ bundled: true, mode: "shadow" });
    // The database document is a successor the bundle does not carry; the bundle still matches by digest only if equal,
    // so pin a version whose stored document differs from the bundled entry in one public field.
    const successor = structuredClone(f.registration);
    successor.specialist.name = "River Two";
    f.state.document = f.documentOf(successor);
    f.state.version!.manifest_digest = sha256(f.state.document);
    f.approve();
    const result = await resolve(f);
    // The bundle cannot serve the successor digest; the registry can.
    expect(result).toMatchObject({ status: "feature_unavailable", mode: "shadow", reason: "fingerprint_mismatch" });
    const [line] = shadowLines();
    expect(line).toMatchObject({
      slug: "river", entry_point: "resolve", bundled: { status: "feature_unavailable", reason: "fingerprint_mismatch" },
      db: {
        status: "ready", reason: null, source: "db_approval", key_id: "reg-test-a", generation: 1,
        runtime_url_sha256: sha256("https://river.example"), declarations_digest: f.tuple().declarations_digest,
      },
    });
    expect(JSON.stringify(line)).not.toContain("river.example");
  });

  it("an invalid trust configuration never changes what shadow serves", async () => {
    const f = registryFixture({ bundled: true, mode: "shadow" });
    f.environment.ATUM_APP_REGISTRY_TRUST = "{";
    const result = ready(await resolve(f));
    expect(result.shadow).toMatchObject({ status: "temporarily_unavailable", reason: "registry_trust_config_invalid" });
    expect(f.rpcNames()).toEqual([]);
  });
});

describe("identity lookups", () => {
  it("finds any app the database knows: disabled and unpinned included", async () => {
    const f = registryFixture();
    f.state.app.status = "disabled";
    f.state.app.active_version_id = null;
    const expected = { status: "found", value: { appId: RIVER.appId, slug: "river", status: "disabled", hasPin: false, source: "database" } };
    expect(await appIdentityBySlug("river", f.service, f.environment)).toEqual(expected);
    expect(await appIdentityById(RIVER.appId, f.service, f.environment)).toEqual(expected);
    expect(f.rpcNames()).toEqual([]);
  });

  it("is independent of the registry mode", async () => {
    for (const mode of ["off", "shadow", "enforce", "nonsense"]) {
      const f = registryFixture({ mode });
      expect(await appIdentityBySlug("river", f.service, f.environment)).toMatchObject({ status: "found", value: { hasPin: true } });
    }
  });

  it("never collapses an outage into missing", async () => {
    const f = registryFixture({ bundled: true });
    f.state.tableErrors.apps = { message: "offline" };
    expect(await appIdentityBySlug("river", f.service, f.environment)).toEqual({ status: "unavailable" });
    expect(await appIdentityById(RIVER.appId, f.service, f.environment)).toEqual({ status: "unavailable" });
  });

  it("does not use the bundle for a thrown, malformed or misaddressed identity read", async () => {
    const f = registryFixture({ bundled: true });
    for (const data of [undefined, [], "bad", {}, { ...f.state.app, active_version_id: undefined },
      { ...f.state.app, id: RIVER.versionId, slug: "elsewhere" }, new Error("offline")]) {
      const query = { select: () => query, eq: () => query, maybeSingle: async () => {
        if (data instanceof Error) throw data;
        return { data, error: null };
      } };
      const service = { schema: () => ({ from: () => query }) } as never;
      expect(await appIdentityBySlug("river", service, f.environment)).toEqual({ status: "unavailable" });
      expect(await appIdentityById(RIVER.appId, service, f.environment)).toEqual({ status: "unavailable" });
    }
  });

  it("looks up database identities even when their slugs cannot be approved", async () => {
    const f = registryFixture();
    f.state.app.slug = "2river";
    expect(await appIdentityBySlug("2river", f.service, f.environment)).toMatchObject({ status: "found", value: { appId: RIVER.appId } });
  });

  it("falls back to the bundle only for an app the database does not have", async () => {
    const f = registryFixture({ bundled: true });
    f.state.app.slug = "elsewhere";
    f.state.app.id = "99999999-9999-4999-8999-999999999999";
    const bundled = { status: "found", value: { appId: RIVER.appId, slug: "river", status: null, hasPin: false, source: "bundled" } };
    expect(await appIdentityBySlug("river", f.service, f.environment)).toEqual(bundled);
    expect(await appIdentityById(RIVER.appId, f.service, f.environment)).toEqual(bundled);
    expect(await appIdentityBySlug("nosuchapp", f.service, f.environment)).toEqual({ status: "missing" });
    expect(await appIdentityById("88888888-8888-4888-8888-888888888888", f.service, f.environment)).toEqual({ status: "missing" });
  });

  it("does not read for input that cannot name an app", async () => {
    const f = registryFixture();
    expect(await appIdentityBySlug("river/../moon", f.service, f.environment)).toEqual({ status: "missing" });
    expect(await appIdentityById("not-a-uuid", f.service, f.environment)).toEqual({ status: "missing" });
    expect(await appIdentityBySlug(null as never, f.service, f.environment)).toEqual({ status: "missing" });
    expect(await appIdentityById(42 as never, f.service, f.environment)).toEqual({ status: "missing" });
    expect(f.tables).toEqual([]);
  });
});
