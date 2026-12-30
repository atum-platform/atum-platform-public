// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { MatrixAuthorityError } from "@/lib/matrix-authority";

const state = vi.hoisted(() => ({ authorized: true, job: vi.fn() }));
vi.mock("server-only", () => ({}));
vi.mock("@/lib/cron-auth", () => ({ isAuthorizedCronRequest: () => state.authorized }));
vi.mock("@/lib/matrix-domain-server", () => ({ runAppleReconciliationJob: (...args: unknown[]) => state.job(...args) }));

import { GET, POST, maxDuration, runtime } from "./route";

const report = (ok = true) => ({ ok, serverEnvironment: "production", history: {}, transactions: null });
const url = "https://api.example/api/cron/apple-reconciliation";
const post = (body?: unknown, contentType = "application/json") => new Request(url, { method: "POST",
  headers: { authorization: "Bearer secret", "content-type": contentType }, ...(body === undefined ? {} : { body: typeof body === "string" ? body : JSON.stringify(body) }) });

describe("Apple reconciliation cron", () => {
  beforeEach(() => {
    vi.stubEnv("ATUM_APPLE_RECONCILIATION_ENABLED", "true");
    state.authorized = true;
    state.job.mockReset();
    state.job.mockResolvedValue(report());
    vi.spyOn(console, "info").mockImplementation(() => {});
  });
  afterEach(() => { vi.unstubAllEnvs(); vi.restoreAllMocks(); });

  it("follows the Shell cron shape", () => {
    expect(runtime).toBe("nodejs");
    expect(maxDuration).toBe(60);
  });

  it("refuses an unauthorized caller before any work", async () => {
    state.authorized = false;
    expect((await GET(new Request(url))).status).toBe(401);
    expect((await POST(post({}))).status).toBe(401);
    expect(state.job).not.toHaveBeenCalled();
  });

  it("the schedule and operator path are inert until explicitly enabled", async () => {
    vi.stubEnv("ATUM_APPLE_RECONCILIATION_ENABLED", "");
    const response = await GET(new Request(url));
    expect(await response.json()).toEqual({ skipped: "disabled" });
    expect((await POST(post({}))).status).toBe(503);
    expect(state.job).not.toHaveBeenCalled();
    vi.stubEnv("ATUM_APPLE_RECONCILIATION_ENABLED", "true");
    expect((await GET(new Request(url))).status).toBe(200);
    expect(state.job).toHaveBeenCalledExactlyOnceWith({ deadline: expect.any(Number) });
  });

  it("operator POST maps a closed plan and returns counts", async () => {
    const response = await POST(post({ historyStart: 1, historyEnd: 2, onlyFailures: true, limit: 10 }));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual(report());
    expect(state.job).toHaveBeenCalledExactlyOnceWith({ deadline: expect.any(Number),
      history: { startDate: 1, endDate: 2, onlyFailures: true }, transactions: { limit: 10 } });
    await POST(post({ history: false }));
    expect(state.job).toHaveBeenLastCalledWith(expect.objectContaining({ history: false }));
    await POST(post());
    expect(state.job).toHaveBeenLastCalledWith({ deadline: expect.any(Number) });
  });

  it.each([
    ["unknown key", { force: true }], ["array", []], ["Production request", { environments: ["production"] }],
    ["fractional time", { historyStart: 1.5 }],
    ["string flag", { history: "false" }], ["not json", "{"],
  ])("rejects an invalid operator plan: %s", async (_label, body) => {
    expect((await POST(post(body))).status).toBe(400);
    expect(state.job).not.toHaveBeenCalled();
  });

  it("rejects a non-JSON content type and a query string", async () => {
    expect((await POST(post({}, "text/plain"))).status).toBe(400);
    expect((await GET(new Request(url + "?force=1", { headers: { authorization: "Bearer secret" } }))).status).toBe(400);
    expect(state.job).not.toHaveBeenCalled();
  });

  it("incomplete or failed work returns 503 with the counts so the next run retries", async () => {
    state.job.mockResolvedValue(report(false));
    const response = await POST(post({}));
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual(report(false));
  });

  it("missing keys fail closed without leaking detail", async () => {
    const error = vi.spyOn(console, "error").mockImplementation(() => {});
    state.job.mockRejectedValue(new MatrixAuthorityError(503, undefined, undefined, undefined, "unavailable"));
    const response = await POST(post({}));
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "apple_reconciliation_unavailable" });
    expect(error).toHaveBeenCalledOnce();
    state.job.mockRejectedValue(new MatrixAuthorityError(400, undefined, undefined, undefined, "invalid"));
    expect((await POST(post({ historyStart: 1 }))).status).toBe(400);
  });
});
