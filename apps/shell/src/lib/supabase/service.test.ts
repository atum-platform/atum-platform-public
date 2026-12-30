import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

const { createClientSpy } = vi.hoisted(() => ({
  createClientSpy: vi.fn((url: string, key: string, options: unknown) => ({
    url,
    key,
    options,
    token: Symbol("supabase-client"),
  })),
}));

vi.mock("@supabase/supabase-js", () => ({
  createClient: createClientSpy,
}));

import * as configModule from "./config";
import { createServiceRoleClient } from "./service";

const ENV_KEYS = [
  "NEXT_PUBLIC_SUPABASE_URL",
  "NEXT_PUBLIC_SUPABASE_ANON_KEY",
  "SUPABASE_SERVICE_ROLE_KEY",
  "NEXT_PUBLIC_ATUM_DEPLOYMENT_ENV",
  "ATUM_ENVIRONMENT",
  "VERCEL_ENV",
  "NEXT_PUBLIC_ATUM_VERCEL_PROJECT_ID",
  "VERCEL_PROJECT_ID",
] as const;

const originalEnv = Object.fromEntries(ENV_KEYS.map((key) => [key, process.env[key]]));

function jwtForProject(ref: string, role: string): string {
  const encode = (value: object) => Buffer.from(JSON.stringify(value)).toString("base64url");
  return `${encode({ alg: "HS256", typ: "JWT" })}.${encode({ ref, role })}.signature`;
}

beforeEach(() => {
  for (const key of ENV_KEYS) delete process.env[key];
  createServiceRoleClient();
  createClientSpy.mockClear();
});

afterEach(() => {
  vi.unstubAllGlobals();
  for (const key of ENV_KEYS) {
    const value = originalEnv[key];
    if (value === undefined) delete process.env[key];
    else process.env[key] = value;
  }
});

describe("createServiceRoleClient memoization", () => {
  it("reuses the exact client instance on identical config without re-decoding JWTs", () => {
    process.env.NEXT_PUBLIC_SUPABASE_URL = "https://projectone.supabase.co";
    process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY = jwtForProject("projectone", "anon");
    process.env.SUPABASE_SERVICE_ROLE_KEY = jwtForProject("projectone", "service_role");

    const configSpy = vi.spyOn(configModule, "getSupabaseConfig");
    const alignmentSpy = vi.spyOn(configModule, "assertSupabaseProjectAlignment");
    const first = createServiceRoleClient();
    const second = createServiceRoleClient();
    const third = createServiceRoleClient();

    expect(first).not.toBeNull();
    expect(second).toBe(first);
    expect(third).toBe(first);
    expect(createClientSpy).toHaveBeenCalledTimes(1);
    // Initial miss validates config + serviceRoleKey once; subsequent hits skip both.
    expect(configSpy).toHaveBeenCalledTimes(1);
    expect(alignmentSpy).toHaveBeenCalledTimes(1);
  });

  it("invalidates immediately when URL, anonKey, or serviceRoleKey changes", () => {
    process.env.NEXT_PUBLIC_SUPABASE_URL = "https://projectone.supabase.co";
    process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY = jwtForProject("projectone", "anon");
    process.env.SUPABASE_SERVICE_ROLE_KEY = jwtForProject("projectone", "service_role");

    const initial = createServiceRoleClient();
    expect(initial).not.toBeNull();
    expect(createClientSpy).toHaveBeenCalledTimes(1);

    // Rotate serviceRoleKey -> fresh client immediately.
    process.env.SUPABASE_SERVICE_ROLE_KEY = `${jwtForProject("projectone", "service_role")}2`;
    const afterServiceRotation = createServiceRoleClient();
    expect(afterServiceRotation).not.toBeNull();
    expect(afterServiceRotation).not.toBe(initial);
    expect(createClientSpy).toHaveBeenCalledTimes(2);

    // Rotate anonKey -> fresh client immediately.
    process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY = `${jwtForProject("projectone", "anon")}2`;
    const afterAnonRotation = createServiceRoleClient();
    expect(afterAnonRotation).not.toBeNull();
    expect(afterAnonRotation).not.toBe(afterServiceRotation);
    expect(createClientSpy).toHaveBeenCalledTimes(3);

    // Change URL (with matching keys) -> fresh client immediately.
    process.env.NEXT_PUBLIC_SUPABASE_URL = "https://projecttwo.supabase.co";
    process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY = jwtForProject("projecttwo", "anon");
    process.env.SUPABASE_SERVICE_ROLE_KEY = jwtForProject("projecttwo", "service_role");
    const afterUrlChange = createServiceRoleClient();
    expect(afterUrlChange).not.toBeNull();
    expect(afterUrlChange).not.toBe(afterAnonRotation);
    expect(createClientSpy).toHaveBeenCalledTimes(4);
  });

  it("isolates service authorization and invalidates the captured fetch on replacement", async () => {
    process.env.NEXT_PUBLIC_SUPABASE_URL = "https://projectone.supabase.co";
    process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY = jwtForProject("projectone", "anon");
    process.env.SUPABASE_SERVICE_ROLE_KEY = "sb_secret_fixture";
    const firstFetch = vi.fn();
    vi.stubGlobal("fetch", firstFetch);
    const first = createServiceRoleClient();
    const nextFetch = vi.fn();
    vi.stubGlobal("fetch", nextFetch);
    expect(createServiceRoleClient()).not.toBe(first);
    const options = createClientSpy.mock.calls[1]![2] as {
      accessToken: () => Promise<string>;
      global: { fetch: typeof fetch };
    };
    const key = await options.accessToken();
    expect(key).toBe("sb_secret_fixture");
    await options.global.fetch("https://projectone.supabase.co", {
      headers: { authorization: `Bearer ${key}`, apikey: key },
    });
    expect(firstFetch).not.toHaveBeenCalled();
    const headers = nextFetch.mock.calls[0]![1].headers;
    expect(headers.get("authorization")).toBeNull();
    expect(headers.get("apikey")).toBe(key);
  });

  it("returns null when required env vars are absent and clears stale cache", () => {
    process.env.NEXT_PUBLIC_SUPABASE_URL = "https://projectone.supabase.co";
    process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY = jwtForProject("projectone", "anon");
    process.env.SUPABASE_SERVICE_ROLE_KEY = jwtForProject("projectone", "service_role");

    const first = createServiceRoleClient();
    expect(first).not.toBeNull();

    delete process.env.SUPABASE_SERVICE_ROLE_KEY;
    expect(createServiceRoleClient()).toBeNull();

    delete process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY;
    expect(createServiceRoleClient()).toBeNull();

    // Restoring env builds a fresh client because absence cleared the cache.
    process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY = jwtForProject("projectone", "anon");
    process.env.SUPABASE_SERVICE_ROLE_KEY = jwtForProject("projectone", "service_role");
    const rebuilt = createServiceRoleClient();
    expect(rebuilt).not.toBeNull();
    expect(rebuilt).not.toBe(first);
    expect(createClientSpy).toHaveBeenCalledTimes(2);
  });

  it("throws on project misalignment and production environment overrides without serving stale cache", () => {
    process.env.NEXT_PUBLIC_SUPABASE_URL = "https://projectone.supabase.co";
    process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY = jwtForProject("projectone", "anon");
    process.env.SUPABASE_SERVICE_ROLE_KEY = jwtForProject("projectone", "service_role");

    expect(createServiceRoleClient()).not.toBeNull();

    // Mismatched serviceRoleKey must throw rather than return cached client.
    process.env.SUPABASE_SERVICE_ROLE_KEY = jwtForProject("otherproject", "service_role");
    expect(() => createServiceRoleClient()).toThrow("belong to different projects");

    // Flipping VERCEL_ENV=production for a non-canonical project must also throw.
    process.env.SUPABASE_SERVICE_ROLE_KEY = jwtForProject("projectone", "service_role");
    expect(createServiceRoleClient()).not.toBeNull();
    process.env.VERCEL_ENV = "production";
    expect(() => createServiceRoleClient()).toThrow("canonical shared Supabase project");
  });
});
