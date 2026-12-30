// @vitest-environment node
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { canonicalJson } from "@atum/protocol";

import { AppRegistrationSchema, appRegistrationDigest, configuredAppRegistration } from "../app-registration";
import { catalogFixture } from "../__tests__/app-registry-catalog-fixture";
import { resolveLookPackRegistration } from "./registration";

/**
 * Plug-and-play B4 (plan 2.6): the look-pack registration resolver under `--apply` uses the
 * registry resolver, and `--manifest-digest` reads the stored registry document by digest,
 * so a database-only app needs no bundled entry.
 */

function documentClient(answer: { data: unknown; error: unknown }) {
  const calls: { name: string; args: unknown }[] = [];
  const client = { schema: () => ({ rpc: async (name: string, args: unknown) => { calls.push({ name, args }); return answer; } }) };
  return { client: client as never, calls };
}

describe("resolveLookPackRegistration and the registry (B4)", () => {
  const f = catalogFixture();
  const river = f.add("river");
  const digest = river.version.manifest_digest as string;

  it("--manifest-digest with a client reads and verifies the stored document of a database-only app", async () => {
    const { client, calls } = documentClient({ data: { manifest_digest: digest, document: river.document }, error: null });
    const resolved = await resolveLookPackRegistration({ slug: "river", manifestDigest: digest, client, environment: {} });
    expect(appRegistrationDigest(resolved)).toBe(digest);
    expect(resolved.specialist.id).toBe("river");
    expect(calls).toEqual([{ name: "app_registry_document_get", args: { p_digest: digest } }]);
  });

  it("falls back to the bundled entries for a digest the registry does not hold", async () => {
    const moon = configuredAppRegistration("moon", {})!;
    const { client } = documentClient({ data: null, error: null });
    const resolved = await resolveLookPackRegistration({ slug: "moon", manifestDigest: appRegistrationDigest(moon), client, environment: {} });
    expect(appRegistrationDigest(resolved)).toBe(appRegistrationDigest(moon));
  });

  it("refuses a failed read and a document that does not verify, never falling back", async () => {
    await expect(resolveLookPackRegistration({ slug: "river", manifestDigest: digest, environment: {},
      client: documentClient({ data: null, error: { message: "permission denied" } }).client })).rejects.toThrow(/could not be read/);
    const other = structuredClone(river.registration);
    other.specialist.id = "lake";
    const text = canonicalJson(AppRegistrationSchema.parse(other));
    await expect(resolveLookPackRegistration({ slug: "river", manifestDigest: digest, environment: {},
      client: documentClient({ data: { manifest_digest: digest, document: text }, error: null }).client })).rejects.toThrow(/does not verify/);
  });

  it("--apply resolves a database-only app through the registry resolver (enforce)", async () => {
    const resolved = await resolveLookPackRegistration({ slug: "river", apply: true, client: f.service, environment: f.environment });
    expect(appRegistrationDigest(resolved)).toBe(digest);
  });
});
