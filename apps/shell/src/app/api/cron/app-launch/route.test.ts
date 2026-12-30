// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  authorized: true,
  serviceAvailable: true,
  sweepCalls: 0,
  sweep: { data: 3 as unknown, error: null as { message: string } | null },
  purge: { data: 2 as unknown, error: null as { message: string } | null },
  startPurge: { data: 4 as unknown, error: null as { message: string } | null },
  intakePurge: { data: 1 as unknown, error: null as { message: string } | null },
  canary: { code: "ok" as "ok" | "credential_refused" },
  canaryCalls: 0,
  canaryHook: null as null | (() => Promise<{ code: "ok" | "credential_refused" }>),
  rpcHook: null as null | ((name: string) => Promise<{ data: unknown; error: { message: string } | null }>),
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/cron-auth", () => ({ isAuthorizedCronRequest: () => state.authorized }));
vi.mock("@/lib/app-bots/room-verifier-canary", () => ({ roomVerifierCanary: async () => {
  state.canaryCalls += 1;
  if (state.canaryHook) return state.canaryHook();
  return state.canary;
} }));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => state.serviceAvailable
    ? {
      schema: () => ({
        rpc: async (name: string) => {
          state.sweepCalls += 1;
          if (state.rpcHook) return state.rpcHook(name);
          if (name === "expire_app_launch_codes") return state.sweep;
          if (name === "purge_terminal_app_launch_rows") return state.purge;
          if (name === "prune_app_bot_start_requests") return state.startPurge;
          if (name === "prune_app_intake_sessions") return state.intakePurge;
          return { data: null, error: { message: `unexpected rpc ${name}` } };
        },
      }),
    }
    : null,
}));

import { GET, POST } from "./route";

describe("app launch cron", () => {
  beforeEach(() => {
    state.authorized = true;
    state.serviceAvailable = true;
    state.sweepCalls = 0;
    state.sweep = { data: 3, error: null };
    state.purge = { data: 2, error: null };
    state.startPurge = { data: 4, error: null };
    state.intakePurge = { data: 1, error: null };
    state.canary = { code: "ok" };
    state.canaryCalls = 0;
    state.canaryHook = null;
    state.rpcHook = null;
  });

  it("does no maintenance for an unauthorized request on either verb", async () => {
    state.authorized = false;
    expect((await POST(new Request("https://atum.test/api/cron/app-launch"))).status).toBe(401);
    expect((await GET(new Request("https://atum.test/api/cron/app-launch"))).status).toBe(401);
    expect(state.sweepCalls).toBe(0);
    expect(state.canaryCalls).toBe(0);
  });

  it("returns the identifier-free expiry count", async () => {
    const response = await POST(new Request("https://atum.test/api/cron/app-launch"));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ launch_expiry: { expired: 3 }, launch_retention: { purged: 2 },
      app_bot_start_retention: { purged: 4 }, app_intake_retention: { purged: 1 }, room_verifier_canary: { code: "ok" } });
    expect(state.canaryCalls).toBe(1);
  });

  it("reports a retention failure without hiding the expiry result", async () => {
    state.purge = { data: null, error: { message: "boom" } };
    const response = await POST(new Request("https://atum.test/api/cron/app-launch"));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ launch_expiry: { expired: 3 }, launch_retention: { error: "app_launch_purge_unavailable" },
      app_bot_start_retention: { purged: 4 }, app_intake_retention: { purged: 1 }, room_verifier_canary: { code: "ok" } });
  });

  it("reports a Start-chat retention failure without hiding launch maintenance", async () => {
    state.startPurge = { data: null, error: { message: "boom" } };
    const response = await POST(new Request("https://atum.test/api/cron/app-launch"));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ launch_expiry: { expired: 3 }, launch_retention: { purged: 2 },
      app_bot_start_retention: { error: "app_bot_start_purge_unavailable" }, app_intake_retention: { purged: 1 }, room_verifier_canary: { code: "ok" } });
  });

  it("reports intake retention failure without hiding launch maintenance", async () => {
    state.intakePurge = { data: null, error: { message: "boom" } };
    const response = await POST(new Request("https://atum.test/api/cron/app-launch"));
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({
      launch_expiry: { expired: 3 }, app_intake_retention: { error: "app_intake_purge_unavailable" },
    });
  });

  it("returns the verifier canary's closed credential alert without exposing authority inputs", async () => {
    state.canary = { code: "credential_refused" };
    const response = await POST(new Request("https://atum.test/api/cron/app-launch"));
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({ room_verifier_canary: { code: "credential_refused" } });
    expect(state.canaryCalls).toBe(1);
  });

  it("fails closed when the service client or the sweep is unavailable", async () => {
    state.serviceAvailable = false;
    expect((await POST(new Request("https://atum.test/api/cron/app-launch"))).status).toBe(503);
    expect(state.canaryCalls).toBe(1);
    state.serviceAvailable = true;
    state.sweep = { data: null, error: { message: "boom" } };
    expect((await POST(new Request("https://atum.test/api/cron/app-launch"))).status).toBe(503);
    state.sweep = { data: -1, error: null };
    expect((await POST(new Request("https://atum.test/api/cron/app-launch"))).status).toBe(503);
  });

  it("overlaps verifier canary with expiry and runs independent retention purges concurrently after expiry", async () => {
    const started: string[] = [];
    const resolvers = new Map<string, () => void>();
    const gate = (name: string) => {
      started.push(name);
      return new Promise<void>((resolve) => {
        resolvers.set(name, resolve);
      });
    };

    state.canaryHook = async () => {
      await gate("canary");
      return { code: "ok" };
    };
    state.rpcHook = async (name) => {
      await gate(name);
      if (name === "expire_app_launch_codes") return { data: 5, error: null };
      if (name === "purge_terminal_app_launch_rows") return { data: 2, error: null };
      if (name === "prune_app_bot_start_requests") return { data: 4, error: null };
      if (name === "prune_app_intake_sessions") return { data: 1, error: null };
      return { data: null, error: { message: `unexpected rpc ${name}` } };
    };

    const responsePromise = POST(new Request("https://atum.test/api/cron/app-launch"));
    await Promise.resolve();
    await Promise.resolve();

    // Canary and expiry start concurrently before any retention purge begins.
    expect(started).toEqual(["canary", "expire_app_launch_codes"]);

    // Completing expiry launches all three retention purges concurrently while canary is still in-flight.
    resolvers.get("expire_app_launch_codes")!();
    await new Promise((resolve) => setTimeout(resolve, 10));
    expect(started).toEqual([
      "canary",
      "expire_app_launch_codes",
      "purge_terminal_app_launch_rows",
      "prune_app_bot_start_requests",
      "prune_app_intake_sessions",
    ]);

    resolvers.get("purge_terminal_app_launch_rows")!();
    resolvers.get("prune_app_bot_start_requests")!();
    resolvers.get("prune_app_intake_sessions")!();
    resolvers.get("canary")!();

    const response = await responsePromise;
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({
      launch_expiry: { expired: 5 },
      launch_retention: { purged: 2 },
      app_bot_start_retention: { purged: 4 },
      app_intake_retention: { purged: 1 },
      room_verifier_canary: { code: "ok" },
    });
  });

  it("awaits the in-flight verifier canary before returning 503 when expiry fails", async () => {
    let canaryResolved = false;
    let releaseCanary!: () => void;
    state.canaryHook = () => new Promise((resolve) => {
      releaseCanary = () => {
        canaryResolved = true;
        resolve({ code: "ok" });
      };
    });
    state.sweep = { data: null, error: { message: "boom" } };

    let settled = false;
    const responsePromise = POST(new Request("https://atum.test/api/cron/app-launch")).then((res) => {
      settled = true;
      return res;
    });
    await new Promise((resolve) => setTimeout(resolve, 10));
    expect(settled).toBe(false);
    expect(state.sweepCalls).toBe(1);

    releaseCanary();
    const response = await responsePromise;
    expect(canaryResolved).toBe(true);
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "launch_expiry_unavailable" });
    expect(state.sweepCalls).toBe(1);
  });

  it("reports unavailable when verifier canary rejects", async () => {
    state.canaryHook = async () => {
      throw new Error("synapse_down");
    };
    const response = await POST(new Request("https://atum.test/api/cron/app-launch"));
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({
      launch_expiry: { expired: 3 },
      room_verifier_canary: { code: "unavailable" },
    });
  });
});
