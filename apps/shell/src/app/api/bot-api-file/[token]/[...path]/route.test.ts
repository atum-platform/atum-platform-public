import { expect, it, vi } from "vitest";

const handle = vi.hoisted(() => vi.fn(async () => new Response("file")));
vi.mock("@/lib/bot-api/handlers", () => ({ handleBotFile: handle }));
import { GET, maxDuration } from "./route";

it("forwards the token and complete opaque file path", async () => {
  expect(maxDuration).toBe(60);
  const request = new Request("https://api.atumplatform.com/internal");
  const response = await GET(request, { params: Promise.resolve({ token: "atum_key_secret", path: ["media", "opaque"] }) });
  expect(await response.text()).toBe("file");
  expect(handle).toHaveBeenCalledWith(request, "atum_key_secret", ["media", "opaque"]);
});

it("passes bearer auth instead of the placeholder or legacy path token", async () => {
  const request = new Request("https://api.test/api/bot-api/_/getMe", { headers: { authorization: "Bearer synthetic-marker" } });
  await GET(request, { params: Promise.resolve({ token: "_", path: ["media", "file"] }) });
  expect(handle).toHaveBeenLastCalledWith(request, "synthetic-marker", ["media", "file"]);
});
