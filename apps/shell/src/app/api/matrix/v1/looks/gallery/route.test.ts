import { describe, expect, it, vi } from "vitest";

vi.mock("@/lib/look-packs/http", () => ({ serveLookGallery: vi.fn(async () => new Response("gallery")) }));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: vi.fn(() => ({ kind: "service" })) }));

import { serveLookGallery } from "@/lib/look-packs/http";
import { GET, HEAD } from "./route";

describe("GET /api/matrix/v1/looks/gallery", () => {
  it("delegates to the bounded gallery handler with the service client", async () => {
    const request = new Request("https://api.atumplatform.com/api/matrix/v1/looks/gallery");
    const response = await GET(request);
    expect(await response.text()).toBe("gallery");
    expect(serveLookGallery).toHaveBeenCalledWith(request, { kind: "service" });
  });

  it("routes HEAD through the same bounded gallery handler", async () => {
    const request = new Request("https://api.atumplatform.com/api/matrix/v1/looks/gallery", { method: "HEAD" });
    await HEAD(request);
    expect(serveLookGallery).toHaveBeenCalledWith(request, { kind: "service" });
  });
});
