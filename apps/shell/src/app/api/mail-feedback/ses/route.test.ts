// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({ calls: [] as Array<[string, string | null]>, result: { status: 200, outcome: "recorded", body: { result: "recorded" } } as { status: number; outcome: string; body: Record<string, unknown> } }));
vi.mock("server-only", () => ({}));
vi.mock("@/lib/ses-feedback-runtime", () => ({
  runSesFeedback: async (raw: string, type: string | null) => { state.calls.push([raw, type]); return state.result; },
}));
import { POST } from "./route";

const url = "https://atum.test/api/mail-feedback/ses";
describe("SES feedback endpoint", () => {
  beforeEach(() => { state.calls = []; state.result = { status: 200, outcome: "recorded", body: { result: "recorded" } }; vi.restoreAllMocks(); });

  it("hands the raw body and the SNS message type header to the handler and returns its answer", async () => {
    const response = await POST(new Request(url, { method: "POST", body: "{\"Type\":\"Notification\"}", headers: { "x-amz-sns-message-type": "Notification", "content-type": "text/plain; charset=UTF-8" } }));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ result: "recorded" });
    expect(response.headers.get("cache-control")).toBe("no-store");
    expect(state.calls).toEqual([["{\"Type\":\"Notification\"}", "Notification"]]);
  });

  it("refuses an oversized declared body before reading it", async () => {
    const response = await POST(new Request(url, { method: "POST", body: "{}", headers: { "content-length": String(1024 * 1024) } }));
    expect(response.status).toBe(413);
    expect(state.calls).toEqual([]);
  });

  const streamOf = (chunks: Uint8Array[], onCancel?: () => void) => new ReadableStream<Uint8Array>({
    start(controller) { for (const chunk of chunks) controller.enqueue(chunk); controller.close(); },
    cancel() { onCancel?.(); },
  });

  it("caps a body with NO Content-Length while reading and never hands it to the handler", async () => {
    const chunk = new Uint8Array(64 * 1024);
    const body = streamOf([chunk, chunk, chunk, chunk, chunk]); // 320 KiB, no declared length
    const response = await POST(new Request(url, { method: "POST", body, duplex: "half", headers: { "x-amz-sns-message-type": "Notification" } } as RequestInit));
    expect(response.status).toBe(413);
    expect(state.calls).toEqual([]);
  });

  it("caps a body whose Content-Length lies low", async () => {
    const chunk = new Uint8Array(100 * 1024);
    const response = await POST(new Request(url, { method: "POST", body: streamOf([chunk, chunk, chunk]), duplex: "half", headers: { "content-length": "10" } } as RequestInit));
    expect(response.status).toBe(413);
    expect(state.calls).toEqual([]);
  });

  it("answers a body that errors mid-read with a closed 400", async () => {
    const body = new ReadableStream<Uint8Array>({ pull(controller) { controller.error(new Error("reset")); } });
    const response = await POST(new Request(url, { method: "POST", body, duplex: "half" } as RequestInit));
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "invalid" });
    expect(state.calls).toEqual([]);
  });

  it("passes a missing type header through as null", async () => {
    await POST(new Request(url, { method: "POST", body: "{}" }));
    expect(state.calls[0]![1]).toBeNull();
  });

  it("logs only the closed outcome for a refusal, and nothing for a normal result", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    state.result = { status: 403, outcome: "rejected", body: { error: "forbidden" } };
    const response = await POST(new Request(url, { method: "POST", body: "{\"Message\":\"person@example.com\"}", headers: { "x-amz-sns-message-type": "Notification" } }));
    expect(response.status).toBe(403);
    expect(warn).toHaveBeenCalledTimes(1);
    expect(JSON.stringify(warn.mock.calls)).toBe(JSON.stringify([["ses feedback", { outcome: "rejected" }]]));
    warn.mockClear();
    state.result = { status: 200, outcome: "duplicate", body: { result: "duplicate" } };
    await POST(new Request(url, { method: "POST", body: "{}" }));
    expect(warn).not.toHaveBeenCalled();
  });
});
