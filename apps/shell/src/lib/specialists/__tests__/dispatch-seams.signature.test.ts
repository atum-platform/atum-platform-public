// @vitest-environment node
/**
 * Plug-and-Play B2: the three functions the I1A-pinned dispatcher calls.
 *
 * `specialists/dispatch.ts` is byte-pinned by releases/i1a-andy-canary-assembly.lock.json.
 * B2 moved the registry behind `resolveAppRegistration` and `getSpecialistServiceConfig`
 * without editing that file, which only holds while their names, parameters and results
 * stay exactly as the dispatcher uses them. The type assertions are enforced by
 * `pnpm typecheck` (tsc includes test files); the runtime assertions run under Vitest.
 * `runInternalTroly`'s input object is frozen in full by troly-adapter.signature.test.ts.
 */
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

import type { SpecialistEvent } from "@atum/protocol";
import type { SupabaseClient } from "@supabase/supabase-js";
import { describe, expect, expectTypeOf, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { resolveAppRegistration, type AppRegistration } from "../../app-registration";
import type { SpecialistConfig } from "../config";
import { getSpecialistServiceConfig } from "../server";
import { runInternalTroly } from "../troly-adapter";

/** Written out, not derived from the implementation's types: a derived pin would move with them. */
type FrozenReady = {
  status: "ready";
  registration: AppRegistration;
  specialist: SpecialistConfig;
  appId: string;
  appVersionId: string;
  roomProfile: string | null;
  advisoryProfile: string | null;
  runtimeKind: "remote" | "internal";
  verificationTier: "unverified" | "verified" | "official";
};
type FrozenResolution = FrozenReady | { status: "not_found" | "feature_unavailable" | "temporarily_unavailable" };
type FrozenServiceConfig =
  | ({ kind: "internal" } & FrozenReady)
  | ({ kind: "remote"; baseUrl: URL; token: string } & FrozenReady)
  | null;
type Flat<T> = T extends object ? { [K in keyof T]: T[K] } : T;

describe("the functions the pinned dispatcher calls", () => {
  it("resolveAppRegistration keeps its parameters and its result", () => {
    expectTypeOf(resolveAppRegistration).parameters.toEqualTypeOf<
      [slug: string, service: SupabaseClient, environment?: Record<string, string | undefined>]
    >();
    expectTypeOf(resolveAppRegistration).returns.toEqualTypeOf<Promise<FrozenResolution>>();
    // The dispatcher's call: two arguments, the environment defaulted.
    expectTypeOf(resolveAppRegistration).toBeCallableWith("moon", {} as SupabaseClient);
    expect(resolveAppRegistration.length).toBe(2);
  });

  it("getSpecialistServiceConfig keeps its parameters and its result", () => {
    expectTypeOf(getSpecialistServiceConfig).parameters.toEqualTypeOf<
      [specialist: string, service?: SupabaseClient | null, pinnedVersionId?: string | null, environment?: NodeJS.ProcessEnv]
    >();
    type Result = Awaited<ReturnType<typeof getSpecialistServiceConfig>>;
    expectTypeOf<Flat<Result>>().toEqualTypeOf<Flat<FrozenServiceConfig>>();
    // The dispatcher's call: the slug, the service client and the version the job pinned.
    expectTypeOf(getSpecialistServiceConfig).toBeCallableWith("moon", {} as SupabaseClient, "version" as string | null);
    expect(getSpecialistServiceConfig.length).toBe(1);
  });

  it("runInternalTroly stays a one-argument async generator of specialist events", () => {
    expectTypeOf(runInternalTroly).returns.toEqualTypeOf<AsyncGenerator<SpecialistEvent>>();
    expectTypeOf(runInternalTroly).parameters.toHaveProperty("length").toEqualTypeOf<1>();
    expect(runInternalTroly.length).toBe(1);
    expect(Object.getPrototypeOf(runInternalTroly).constructor.name).toBe("AsyncGeneratorFunction");
  });

  it("the pinned dispatcher calls them exactly this way", () => {
    const source = readFileSync(fileURLToPath(new URL("../dispatch.ts", import.meta.url)), "utf8");
    const calls = (name: string) => [...source.matchAll(new RegExp(`\\b${name}\\(([^)]*)\\)`, "gu"))].map(match => match[1]);
    expect(calls("resolveAppRegistration")).toEqual(["event.data.target, service", "job.specialist, service"]);
    expect(calls("getSpecialistServiceConfig")).toEqual([
      "job.specialist, service, job.invocation_app_version_id",
      "value.specialist_id, service, pinned.invocation_app_version_id",
      "target.id, service, pinned.invocation_app_version_id",
    ]);
    expect(source.match(/\brunInternalTroly\(/gu)).toHaveLength(1);
    expect(source).toContain('import { resolveAppRegistration } from "@/lib/app-registration";');
    expect(source).toContain('import { getSpecialistServiceConfig } from "./server";');
    expect(source).toContain('import { runInternalTroly } from "./troly-adapter";');
  });
});
