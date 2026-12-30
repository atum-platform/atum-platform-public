// @vitest-environment node
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { platformSpecialistRegistry } from "../specialists/config";
import { appBotsUser } from "../app-bots/user";
import { resolveApprovedChatChipsSurface } from "../bot-api/chips";
import { settleAppIdLookup } from "../app-identity-lookup";

/**
 * Plug-and-play B4 (plan 2.6, 2.11): who may still enumerate the bundled registrations,
 * the I1A-pinned specialist set, and the typed lookups the Bot API user routes use.
 */

const SRC = fileURLToPath(new URL("../..", import.meta.url));

function sources(directory: string): string[] {
  return readdirSync(directory).flatMap(name => {
    const path = join(directory, name);
    if (statSync(path).isDirectory()) return name === "__tests__" || name === "node_modules" ? [] : sources(path);
    return /\.(ts|tsx)$/u.test(name) && !/\.test\.tsx?$/u.test(name) ? [path] : [];
  });
}

describe("bundled enumeration is private to the off path and the legacy seed (plan 2.6)", () => {
  it("is imported only by app-registration.ts's own resolver, the registry and the placeholder seed", () => {
    const importers = sources(SRC).filter(path => {
      const text = readFileSync(path, "utf8");
      return /\b(?:import|export)\s*(?:\{[^}]*\bappRegistrations\b[^}]*\}|\*(?:\s+as\s+\w+)?)\s*from\s*["'][^"']*app-registration(?:\.ts)?["']/u.test(text);
    }).map(path => relative(SRC, path).split(sep).join("/")).sort();
    // app-registry.ts: the `off` listing, the bundled rule and the identity fallback.
    // roster-placeholders.ts: the legacy seed fallback for an unpinned placeholder.
    expect(importers).toEqual(["lib/app-registry.ts", "lib/roster-placeholders.ts"]);
  });
});

describe("I1A-pinned specialist set (plan 2.11)", () => {
  it("is frozen at the seven bundled slugs; config.ts still reads app-registrations.json", () => {
    expect(Object.keys(platformSpecialistRegistry).sort()).toEqual(["andy", "ben", "moon", "nobitax", "skinexa", "taylor", "troly"]);
    const config = readFileSync(join(SRC, "lib/specialists/config.ts"), "utf8");
    expect(config).toContain(`import registrations from "../app-registrations.json" with { type: "json" };`);
  });
});

describe("typed app-id lookups (plan 2.6)", () => {
  it("settles every accepted shape, and a throwing lookup is unavailable", async () => {
    const id = "13800000-0000-4000-8000-000000000010";
    expect(await settleAppIdLookup(() => id, "river")).toEqual({ status: "found", appId: id });
    expect(await settleAppIdLookup(() => null, "river")).toEqual({ status: "missing" });
    expect(await settleAppIdLookup(async () => ({ status: "found", value: { appId: id, slug: "river", status: "disabled",
      hasPin: false, source: "database" } }), "river")).toEqual({ status: "found", appId: id });
    expect(await settleAppIdLookup(async () => ({ status: "missing" }), "river")).toEqual({ status: "missing" });
    expect(await settleAppIdLookup(async () => ({ status: "unavailable" }), "river")).toEqual({ status: "unavailable" });
    expect(await settleAppIdLookup(async () => { throw new Error("down"); }, "river")).toEqual({ status: "unavailable" });
  });

  it("Bot API user routes: missing is 404 and unavailable is 503", async () => {
    const owner = { principal: "13800000-0000-4000-8000-000000000001", issuer: "https://mas.example/", subject: "owner" } as never;
    const rpc = vi.fn(async () => ({}));
    const route = (answer: () => unknown) => appBotsUser(rpc as never, {
      enabled: () => true, appId: answer as never, publicOrigin: () => "https://atum.example", budget: async () => {},
    });
    const call = (answer: () => unknown) => route(answer)(owner, new Request("https://atum.example/api/matrix/v1/app-bots/river"),
      { kind: "app-bot", slug: "river", action: "status" }, "desktop");
    await expect(call(async () => ({ status: "missing" }))).rejects.toMatchObject({ status: 404 });
    await expect(call(async () => ({ status: "unavailable" }))).rejects.toMatchObject({ status: 503 });
    expect(rpc).not.toHaveBeenCalled();
  });

  it("chat chips: an identity outage is unavailable, an unknown app id is forbidden", async () => {
    const appId = "13800000-0000-4000-8000-000000000010";
    const service = (answer: { data: unknown; error: unknown }) => ({ schema: () => ({ from: () => {
      const query = { select: () => query, eq: () => query, maybeSingle: async () => answer };
      return query;
    } }) });
    expect(await resolveApprovedChatChipsSurface(appId, service({ data: null, error: { message: "private" } }) as never, {}))
      .toEqual({ status: "unavailable" });
    expect(await resolveApprovedChatChipsSurface(appId, service({ data: null, error: null }) as never, {}))
      .toEqual({ status: "forbidden" });
  });
});
