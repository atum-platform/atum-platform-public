import { expect, it, vi } from "vitest";

const handle = vi.hoisted(() => vi.fn(async () => new Response("capability")));
vi.mock("@/lib/bot-api/handlers", () => ({ handleBotCapabilityFile: handle }));

import { GET, maxDuration } from "./route";

it("forwards the complete tokenless capability path", async () => {
  expect(maxDuration).toBe(60);
  const request = new Request("https://api.atumplatform.com/internal");
  const response = await GET(request, {
    params: Promise.resolve({ path: ["media", "opaque", "photo.final.jpg"] }),
  });
  expect(await response.text()).toBe("capability");
  expect(handle).toHaveBeenCalledWith(request, ["media", "opaque", "photo.final.jpg"]);
});
