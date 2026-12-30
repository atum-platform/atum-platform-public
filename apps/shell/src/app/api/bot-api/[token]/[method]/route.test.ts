import { describe, expect, it, vi } from "vitest";

const handle = vi.hoisted(() => vi.fn(async () => new Response("ok")));
vi.mock("@/lib/bot-api/handlers", () => ({ handleBotMethod: handle }));
import { GET, POST, maxDuration } from "./route";

describe("Bot API method route", () => {
  it("allows the bounded server-side photo fetch and upload", () => {
    expect(maxDuration).toBe(60);
  });
  it.each([[GET, "GET"], [POST, "POST"]] as const)("forwards the exact token and case-sensitive method", async (route, verb) => {
    const request = new Request("https://api.atumplatform.com/internal", { method: verb });
    const response = await route(request, { params: Promise.resolve({ token: "atum_key_secret", method: "sendMessage" }) });
    expect(await response.text()).toBe("ok");
    expect(handle).toHaveBeenLastCalledWith(request, "atum_key_secret", "sendMessage");
  });
});

it("passes bearer auth instead of the placeholder or legacy path token", async () => {
  const request = new Request("https://api.test/api/bot-api/_/getMe", { headers: { authorization: "Bearer synthetic-marker" } });
  await GET(request, { params: Promise.resolve({ token: "_", method: "getMe" }) });
  expect(handle).toHaveBeenLastCalledWith(request, "synthetic-marker", "getMe");
});
