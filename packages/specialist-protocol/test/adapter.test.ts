import { describe, expect, it } from "vitest";

import {
  AtumSseWriter,
  IntakeStatusResponseSchema,
  constantTimeSecretEquals,
  hasAtumProtocolVersion,
  isAuthorizedAtumRequest,
  parseTurnRequest,
  privateAtumJsonResponse,
} from "../src/adapter.js";
import { parseSpecialistEvent } from "../src/index.js";

const id = "6f68ddf8-a8ea-4f16-a78c-bb54dfcf3ac1";

function request(body: string, headers: Record<string, string> = {}): Request {
  return new Request("https://specialist.example/api/atum/turn", {
    method: "POST",
    headers: { "Content-Type": "application/json", ...headers },
    body,
  });
}

describe("adapter authorization and version helpers", () => {
  it("accepts only the configured bearer secret", () => {
    const authorized = request("{}", { Authorization: "Bearer test-secret" });
    expect(isAuthorizedAtumRequest(authorized, "test-secret")).toBe(true);
    expect(isAuthorizedAtumRequest(authorized, "different-secret")).toBe(false);
    expect(isAuthorizedAtumRequest(request("{}"), "test-secret")).toBe(false);
    expect(isAuthorizedAtumRequest(authorized, undefined)).toBe(false);
  });

  it("uses a fixed-length digest comparison and requires version 0", () => {
    expect(constantTimeSecretEquals("same", "same")).toBe(true);
    expect(constantTimeSecretEquals("short", "a much longer token")).toBe(false);
    expect(constantTimeSecretEquals(undefined, undefined)).toBe(false);
    expect(hasAtumProtocolVersion(request("{}", { "Atum-Protocol-Version": "0" }))).toBe(true);
    expect(hasAtumProtocolVersion(request("{}", { "Atum-Protocol-Version": "1" }))).toBe(false);
  });
});

describe("parseTurnRequest", () => {
  it("returns a typed Turn for valid JSON", async () => {
    const result = await parseTurnRequest(request(JSON.stringify({
      protocol: 0,
      turn_id: id,
      conversation_id: id,
      user: { id, locale: "vi-VN", display_name: "Minh" },
      message: { text: "Xin chào", attachments: [] },
      context: { channel: "atum", client: "web" },
    })));
    expect(result.success).toBe(true);
    if (result.success) expect(result.data.turn_id).toBe(id);
  });

  it("distinguishes invalid JSON from field validation errors", async () => {
    expect(await parseTurnRequest(request("{"))).toEqual({ success: false, error: { error: "invalid_json" } });
    const invalid = await parseTurnRequest(request(JSON.stringify({ protocol: 0 })));
    expect(invalid.success).toBe(false);
    if (!invalid.success) {
      expect(invalid.error.error).toBe("invalid_turn");
      if (invalid.error.error === "invalid_turn") expect(invalid.error.issues.length).toBeGreaterThan(0);
    }
  });

  it("preserves the protocol-v0 text limit in UTF-16 code units", async () => {
    const read = (size: number) => parseTurnRequest(request(JSON.stringify({
      protocol: 0,
      turn_id: id,
      conversation_id: id,
      user: { id, locale: "vi-VN", display_name: "Minh" },
      message: { text: "🌙".repeat(size) },
      context: { channel: "atum", client: "web" },
    })));

    expect((await read(10_000)).success).toBe(true);
    await expect(read(10_001)).resolves.toMatchObject({
      success: false,
      error: { error: "invalid_turn", issues: [{ code: "too_big", path: ["message", "text"], maximum: 20_000 }] },
    });
  });
});

describe("AtumSseWriter", () => {
  it("writes typed, correctly framed events", () => {
    const chunks: Uint8Array[] = [];
    const writer = new AtumSseWriter({ enqueue: (chunk) => chunks.push(chunk) });
    writer.typing();
    writer.delta({ text: "Hello" });
    writer.progress({ label: "Working", state: "running", progress_id: "job-1" });
    writer.introductionOffer({ target: "example-specialist", reason: "Career", context_summary: "Changing roles" });
    writer.artifact({
      artifact_id: "artifact-1",
      type: "reading",
      title: "Reading",
      url: "https://example.com/reading",
      status: "ready",
    });
    writer.messageComplete({ message_id: "message-1", text: "Hello" });

    const frames = new TextDecoder().decode(Buffer.concat(chunks)).trim().split("\n\n");
    expect(frames).toHaveLength(6);
    expect(frames.map((frame) => parseSpecialistEvent(frame).event)).toEqual([
      "typing",
      "delta",
      "progress",
      "introduction.offer",
      "artifact",
      "message.complete",
    ]);
  });

  it("rejects malformed typed payloads before enqueueing", () => {
    const writer = new AtumSseWriter({ enqueue: () => undefined });
    expect(() => writer.progress({ label: "Working", state: "invalid", progress_id: "job-1" } as never)).toThrow();
  });
});

describe("intake response schema", () => {
  it("accepts declared snake_case fields and consistent completion", () => {
    expect(IntakeStatusResponseSchema.parse({ complete: false, missing: ["preferred_name", "dob"] }))
      .toEqual({ complete: false, missing: ["preferred_name", "dob"] });
    expect(IntakeStatusResponseSchema.parse({ complete: true, missing: [] })).toEqual({ complete: true, missing: [] });
    expect(() => IntakeStatusResponseSchema.parse({ complete: true, missing: ["dob"] })).toThrow();
    expect(() => IntakeStatusResponseSchema.parse({ complete: false, missing: ["Birth Date"] })).toThrow();
    expect(() => IntakeStatusResponseSchema.parse({ complete: false, missing: ["dob", "dob"] })).toThrow();
  });

  it("builds private, versioned JSON responses", async () => {
    const response = privateAtumJsonResponse({ complete: true, missing: [] });
    expect(response.headers.get("atum-protocol-version")).toBe("0");
    expect(response.headers.get("cache-control")).toBe("private, no-store");
    expect(response.headers.get("content-type")).toContain("application/json");
    expect(await response.json()).toEqual({ complete: true, missing: [] });
  });
});
