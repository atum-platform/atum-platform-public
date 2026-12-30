// @vitest-environment node
import { expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));
import { matrixV1RouteModule } from "@/lib/matrix-v1-test-helper";
const callback = matrixV1RouteModule("google/callback");

// A redirect whose state is not a 43-character capability is refused before configuration, MAS or the database is touched.
const refused = "https://api.atum.test/api/matrix/v1/google/callback?state=short&code=x";

it("a browser that opens Google's redirect gets a short page, with the refusal's own status and no echo", async () => {
  const response = await callback.GET(new Request(refused, { headers: { accept: "text/html,application/xhtml+xml" } }));
  const text = await response.text();
  expect(response.status).toBe(400);
  expect(response.headers.get("content-type")).toMatch(/^text\/html/u);
  expect(response.headers.get("cache-control")).toBe("no-store");
  expect(text).toContain("Chưa kết nối được");
  expect(text).not.toMatch(/short|matrix_400|"error"/u);
});

it("a program (no Accept: text/html) keeps the JSON result of atum.google-connection/1", async () => {
  for (const headers of [undefined, { accept: "application/json" }]) {
    const response = await callback.GET(new Request(refused, headers ? { headers } : undefined));
    expect(response.status).toBe(400);
    expect(response.headers.get("content-type")).toMatch(/application\/json/u);
    expect(await response.json()).toEqual({ error: "matrix_400", details: { reason: "invalid" } });
  }
  expect(callback.dynamic).toBe("force-dynamic");
  expect(callback.runtime).toBe("nodejs");
});
