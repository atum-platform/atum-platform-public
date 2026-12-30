// @vitest-environment node
/**
 * Runtime bound at egress (plug-and-play P0-1): what `getSpecialistServiceConfig`
 * hands the dispatcher to call is the runtime the registry verified.
 */
import { beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { resetCatalogOmissionLog } from "../../app-catalog-omission";
import { verifiedRuntimeDifference } from "../../app-registry";
import { resetAppRegistryShadow } from "../../app-registry-shadow";
import { RIVER, registryFixture, sha256, type RegistryFixture } from "../../__tests__/app-registry-fixture";
import { getSpecialistServiceConfig } from "../server";

const READY_KEYS = [
  "advisoryProfile", "appId", "appVersionId", "registration", "roomProfile", "runtimeKind", "specialist", "status",
  "verificationTier",
];
const config = (f: RegistryFixture, pinned?: string | null) =>
  getSpecialistServiceConfig("river", f.service, pinned, f.environment as NodeJS.ProcessEnv);
const runtimeRow = (f: RegistryFixture) => (f.state.runtime as Record<string, unknown>[])[0]!;

let warn: { mock: { calls: unknown[][] } };
const omissions = () => warn.mock.calls.map(([line]) => String(line)).filter(line => line.startsWith("[apps]"));
const shadowLines = () => warn.mock.calls.map(([line]) => String(line))
  .filter(line => line.startsWith("[app-registry] shadow_mismatch")).map(line => JSON.parse(line.slice(line.indexOf("{"))));

beforeEach(() => {
  resetCatalogOmissionLog();
  resetAppRegistryShadow();
  warn = vi.spyOn(console, "warn").mockImplementation(() => {});
});

describe("verifiedRuntimeDifference", () => {
  const tuple = registryFixture().tuple();
  const row = { runtime_kind: "remote", runtime_base_url: "https://river.example", protocol_version: 0, app_version_id: RIVER.versionId };
  it.each([
    ["runtime_kind", { runtime_kind: "internal" }],
    ["runtime_base_url", { runtime_base_url: "https://river.example/" }],
    ["runtime_base_url", { runtime_base_url: null }],
    ["protocol_version", { protocol_version: 1 }],
    ["app_version_id", { app_version_id: "77777777-7777-4777-8777-777777777777" }],
  ])("names %s when the runtime row differs from the verified tuple", (field, change) => {
    expect(verifiedRuntimeDifference(tuple, row)).toBeNull();
    expect(verifiedRuntimeDifference(tuple, { ...row, ...change })).toBe(field);
  });
  it("an internal runtime's null URL equals only an explicit null", () => {
    const internal = { ...tuple, runtime_kind: "internal" as const, runtime_base_url: null };
    expect(verifiedRuntimeDifference(internal, { ...row, runtime_kind: "internal", runtime_base_url: null })).toBeNull();
    expect(verifiedRuntimeDifference(internal, { runtime_kind: "internal", protocol_version: 0, app_version_id: RIVER.versionId })).toBe("runtime_base_url");
    expect(verifiedRuntimeDifference(internal, { ...row, runtime_kind: "internal" })).toBe("runtime_base_url");
  });
});

describe("getSpecialistServiceConfig in enforce", () => {
  it("returns the remote runtime in its unchanged shape when it equals the verified tuple", async () => {
    const f = registryFixture();
    f.approve();
    const result = await config(f, RIVER.versionId);
    expect(result).toMatchObject({ kind: "remote", token: "provider-secret", status: "ready", appId: RIVER.appId, appVersionId: RIVER.versionId });
    expect(result?.kind === "remote" && result.baseUrl.href).toBe("https://river.example/");
    // Nothing the registry added leaks into the frozen shape.
    expect(Object.keys(result!).sort()).toEqual(["baseUrl", "kind", "token", ...READY_KEYS].sort());
    expect(f.rpcNames()).toEqual(["app_registry_resolve", "resolve_app_runtime"]);
    expect(f.tables).toEqual([]);
  });

  it.each([
    ["kind", (f: RegistryFixture) => { runtimeRow(f).runtime_kind = "internal"; }],
    ["URL", (f: RegistryFixture) => { runtimeRow(f).runtime_base_url = "https://attacker.example"; }],
    ["URL (dropped)", (f: RegistryFixture) => { runtimeRow(f).runtime_base_url = null; }],
    ["protocol", (f: RegistryFixture) => { runtimeRow(f).protocol_version = 1; }],
    ["version", (f: RegistryFixture) => { runtimeRow(f).app_version_id = "77777777-7777-4777-8777-777777777777"; }],
  ])("refuses egress when the runtime row's %s differs from the verified tuple", async (_name, mutate) => {
    const f = registryFixture();
    f.approve();
    mutate(f);
    expect(await config(f)).toBeNull();
    expect(omissions()).toEqual(["[apps] catalog_omitted app=river reason=runtime_mismatch"]);
  });

  it("an internal runtime keeps its null URL and returns the internal shape", async () => {
    const f = registryFixture({ runtimeKind: "internal" });
    f.approve();
    const result = await config(f);
    expect(result).toMatchObject({ kind: "internal", runtimeKind: "internal" });
    expect(Object.keys(result!).sort()).toEqual(["kind", ...READY_KEYS].sort());
    delete runtimeRow(f).runtime_base_url;
    expect(await config(f)).toBeNull();
    expect(omissions()).toEqual(["[apps] catalog_omitted app=river reason=runtime_mismatch"]);
    // An internal runtime that suddenly answers with a URL is not the verified tuple.
    runtimeRow(f).runtime_base_url = "https://river.example";
    expect(await config(f)).toBeNull();
  });

  it("keeps the existing outcomes: a refusal is null, an outage throws, a moved pin is null", async () => {
    const f = registryFixture();
    expect(await config(f)).toBeNull();
    expect(omissions()).toEqual(["[apps] catalog_omitted app=river reason=registry_approval_missing"]);
    f.approve();
    expect(await config(f, "77777777-7777-4777-8777-777777777777")).toBeNull();
    f.state.rpcError = { message: "offline" };
    await expect(config(f)).rejects.toThrow("app_runtime_unavailable");
    expect(await getSpecialistServiceConfig("nosuchapp", registryFixture().service, undefined, f.environment as NodeJS.ProcessEnv)).toBeNull();
  });
});

describe("getSpecialistServiceConfig in shadow", () => {
  it.each(["protocol_version", "app_version_id"])("records %s drift even when the existing guard refuses it", async field => {
    const f = registryFixture({ bundled: true, mode: "shadow" });
    f.approve();
    runtimeRow(f)[field] = field === "protocol_version" ? 1 : RIVER.approvalId;
    expect(await config(f)).toBeNull();
    expect(shadowLines()[0]).toMatchObject({ entry_point: "runtime", detail: `runtime_mismatch:${field}` });
  });

  it("records a runtime that differs from the registry's tuple, and still serves the bundled result", async () => {
    const f = registryFixture({ bundled: true, mode: "shadow" });
    f.approve();
    runtimeRow(f).runtime_base_url = "https://moved.example";
    const result = await config(f);
    expect(result?.kind === "remote" && result.baseUrl.href).toBe("https://moved.example/");
    expect(shadowLines()).toEqual([expect.objectContaining({
      slug: "river", entry_point: "runtime", detail: "runtime_mismatch:runtime_base_url",
      db: expect.objectContaining({ status: "ready", runtime_url_sha256: sha256("https://river.example") }),
    })]);
    expect(JSON.stringify(shadowLines())).not.toContain("example");
    expect(omissions()).toEqual([]);
  });

  it("records nothing but a count when the runtime equals the registry's tuple", async () => {
    const f = registryFixture({ bundled: true, mode: "shadow" });
    f.approve();
    expect(await config(f)).toMatchObject({ kind: "remote" });
    expect(shadowLines()).toEqual([]);
  });

  it("records the runtime entry point as unequal when the registry would have refused", async () => {
    const f = registryFixture({ bundled: true, mode: "shadow" });
    expect(await config(f)).toMatchObject({ kind: "remote" });
    expect(shadowLines().map(line => [line.entry_point, line.db.reason])).toEqual([["resolve", "registry_approval_missing"], ["runtime", "registry_approval_missing"]]);
  });
});

describe("getSpecialistServiceConfig with the mode off", () => {
  it("skips the comparison and makes no registry call", async () => {
    const f = registryFixture({ bundled: true, mode: "off" });
    // The live version row and the runtime row disagree; `off` never compared them and still does not.
    f.state.version!.runtime_base_url = "https://elsewhere.example";
    const result = await config(f, RIVER.versionId);
    expect(result).toMatchObject({ kind: "remote", token: "provider-secret" });
    expect(Object.keys(result!).sort()).toEqual(["baseUrl", "kind", "token", ...READY_KEYS].sort());
    expect(f.rpcNames()).toEqual(["resolve_app_runtime"]);
    expect(f.tables).toEqual(["apps", "app_versions"]);
    expect(warn).not.toHaveBeenCalled();
  });
});
