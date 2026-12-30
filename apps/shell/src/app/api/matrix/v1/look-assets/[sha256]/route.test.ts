import { describe, expect, it, vi } from "vitest";

vi.mock("@/lib/look-packs/http", () => ({ serveLookAsset: vi.fn(async () => new Response("asset")) }));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: vi.fn(() => ({ kind: "service" })) }));

import { serveLookAsset } from "@/lib/look-packs/http";
import { GET, HEAD } from "./route";

describe("GET /api/matrix/v1/look-assets/:sha256", () => {
  it("passes only the path digest and service client to the immutable asset handler", async () => {
    const sha256 = "a".repeat(64);
    const request = new Request(`https://api.atumplatform.com/api/matrix/v1/look-assets/${sha256}`);
    const response = await GET(request, { params: Promise.resolve({ sha256 }) });
    expect(await response.text()).toBe("asset");
    expect(serveLookAsset).toHaveBeenCalledWith(request, sha256, { kind: "service" });
  });

  it("routes HEAD through the same digest-verifying handler", async () => {
    const sha256 = "b".repeat(64);
    const request = new Request(`https://api.atumplatform.com/api/matrix/v1/look-assets/${sha256}`, { method: "HEAD" });
    await HEAD(request, { params: Promise.resolve({ sha256 }) });
    expect(serveLookAsset).toHaveBeenCalledWith(request, sha256, { kind: "service" });
  });
});
