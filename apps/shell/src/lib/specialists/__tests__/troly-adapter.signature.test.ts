// @vitest-environment node
/**
 * Plug-and-Play A3: the `runInternalTroly` signature contract.
 *
 * The I1A-pinned `dispatch.ts` (releases/i1a-andy-canary-assembly.lock.json) calls this
 * function. Any change to its input or output shape would force an edit to a pinned file
 * and a lock re-pin, so the shape is frozen here. The type assertions are enforced by
 * `pnpm typecheck` (tsc includes test files); the runtime assertions run under Vitest.
 */
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

import type { SpecialistEvent, TurnRequest } from "@atum/protocol";
import type { SupabaseClient } from "@supabase/supabase-js";
import { describe, expect, expectTypeOf, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { runInternalTroly } from "../troly-adapter";
import type { TurnContextPolicy } from "../turn-context-policy";

type FrozenInput = {
  request: TurnRequest;
  messageId: string;
  triggerCreatedAt?: string;
  service: SupabaseClient;
  contextPolicy?: TurnContextPolicy;
  actionOwner?: boolean;
  actionsEnabled?: boolean;
  invokedBy?: { displayName: string; isOwner: boolean };
};

describe("runInternalTroly signature", () => {
  it("takes exactly the frozen input object and yields specialist events", () => {
    expectTypeOf(runInternalTroly).parameters.toEqualTypeOf<[FrozenInput]>();
    expectTypeOf(runInternalTroly).returns.toEqualTypeOf<AsyncGenerator<SpecialistEvent>>();
    expectTypeOf<TurnContextPolicy>().toEqualTypeOf<"owner_only" | "addressed_only">();
  });

  it("is a one-argument async generator function", () => {
    expect(runInternalTroly.length).toBe(1);
    expect(Object.getPrototypeOf(runInternalTroly).constructor.name).toBe("AsyncGeneratorFunction");
  });

  it("the pinned dispatcher passes only keys the frozen input declares", () => {
    const source = readFileSync(fileURLToPath(new URL("../dispatch.ts", import.meta.url)), "utf8");
    const call = /runInternalTroly\(\{([\s\S]*?)\}\)/u.exec(source)?.[1];
    expect(call).toBeDefined();
    const keys = call!.split("\n").map((line) => line.trim()).filter(Boolean)
      .map((line) => line.split(/[:,]/u)[0]!.trim());
    expect(keys).toEqual([
      "request", "messageId", "triggerCreatedAt", "service", "contextPolicy", "actionOwner", "actionsEnabled",
    ]);
  });
});
