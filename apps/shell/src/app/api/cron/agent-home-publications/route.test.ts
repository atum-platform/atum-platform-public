// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  authorized: true,
  fails: false,
  sweepFails: false,
  calls: 0,
  sweepCalls: 0,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/cron-auth", () => ({ isAuthorizedCronRequest: () => state.authorized }));
vi.mock("@/lib/agent-home-publication-runtime", () => ({
  runAgentHomePublicationSweep: async () => {
    state.calls += 1;
    if (state.fails) throw new Error("unavailable");
    return { claimed: 2, published: 1, refused: 1, retryScheduled: 0, completionPending: 0,
      receiptsCompleted: 1, sessionRevocationPending: 0 };
  },
  runAgentSweepPublicationSweep: async () => {
    state.sweepCalls += 1;
    if (state.sweepFails) throw new Error("unavailable");
    return { pending: 1, claimed: 1, published: 0, refused: 0, retryScheduled: 1, completionPending: 0,
      receiptsCompleted: 0, sessionRevocationPending: 0 };
  },
}));

import { GET, POST } from "./route";

describe("agent-home publication cron", () => {
  beforeEach(() => {
    state.authorized = true;
    state.fails = false;
    state.sweepFails = false;
    state.calls = 0;
    state.sweepCalls = 0;
    process.env.ATUM_AGENT_HOME_PUBLICATION_ENABLED = "true";
  });

  it("does not touch the worker without the cron bearer", async () => {
    state.authorized = false;
    expect((await POST(new Request("https://atum.test/api/cron/agent-home-publications"))).status).toBe(401);
    expect((await GET(new Request("https://atum.test/api/cron/agent-home-publications"))).status).toBe(401);
    expect(state.calls).toBe(0);
    expect(state.sweepCalls).toBe(0);
  });

  it("returns only aggregate publication counts", async () => {
    const response = await POST(new Request("https://atum.test/api/cron/agent-home-publications"));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({
      claimed: 2, published: 1, refused: 1, retryScheduled: 0, completionPending: 0,
      receiptsCompleted: 1, sessionRevocationPending: 0,
    });
    expect(state.sweepCalls).toBe(0);
  });

  it("recovers only settled sweep rows when the general flag is off", async () => {
    process.env.ATUM_AGENT_HOME_PUBLICATION_ENABLED = "false";
    const response = await POST(new Request("https://atum.test/api/cron/agent-home-publications"));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({
      disabled: true,
      sweep: { pending: 1, claimed: 1, published: 0, refused: 0, retryScheduled: 1, completionPending: 0,
        receiptsCompleted: 0, sessionRevocationPending: 0 },
    });
    expect(state.calls).toBe(0);
    expect(state.sweepCalls).toBe(1);
  });

  it("fails closed without leaking a row, payload or provider response", async () => {
    state.fails = true;
    const response = await POST(new Request("https://atum.test/api/cron/agent-home-publications"));
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "publication_unavailable" });
  });

  it("fails closed when sweep-only recovery itself is unavailable", async () => {
    process.env.ATUM_AGENT_HOME_PUBLICATION_ENABLED = "false";
    state.sweepFails = true;
    const response = await POST(new Request("https://atum.test/api/cron/agent-home-publications"));
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "publication_unavailable" });
  });
});
