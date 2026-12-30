// @vitest-environment node
import { afterEach, describe, expect, it, vi } from "vitest";
import { validAccountPreferencesSnapshot } from "@/lib/account-preferences";

const state = vi.hoisted(() => ({ handle: vi.fn() }));
vi.mock("server-only", () => ({}));
vi.mock("@/lib/matrix-domain-server", () => ({ handleMatrixDomain: state.handle }));

import { matrixV1RouteModule } from "@/lib/matrix-v1-test-helper";
const workPet = matrixV1RouteModule("work/pet");
const workPets = matrixV1RouteModule("work/pets");
const workPetsVisit = matrixV1RouteModule("work/pets/visit");

afterEach(() => { vi.clearAllMocks(); });

describe("REQ-PETS-TO-WORK-01 P1 Work pet routes and preference validation", () => {
  it("dispatches GET/PUT /work/pet, GET /work/pets, and POST /work/pets/visit with exact HTTP exports", async () => {
    state.handle.mockResolvedValue(new Response("{}", { status: 200 }));
    const getPetReq = new Request("https://api.example/api/matrix/v1/work/pet", {
      method: "GET", headers: { authorization: "Bearer test-only" },
    });
    const putPetReq = new Request("https://api.example/api/matrix/v1/work/pet", {
      method: "PUT",
      headers: { authorization: "Bearer test-only", "content-type": "application/json" },
      body: JSON.stringify({ expected_revision: 0, pet: { ref: null, enabled: false, scale: 1 } }),
    });
    const getCatalogReq = new Request("https://api.example/api/matrix/v1/work/pets", {
      method: "GET", headers: { authorization: "Bearer test-only" },
    });
    const postVisitReq = new Request("https://api.example/api/matrix/v1/work/pets/visit", {
      method: "POST",
      headers: { authorization: "Bearer test-only", "content-type": "application/json" },
      body: "{}",
    });

    await workPet.GET(getPetReq);
    await workPet.PUT(putPetReq);
    await workPets.GET(getCatalogReq);
    await workPetsVisit.POST(postVisitReq);

    expect(state.handle.mock.calls).toEqual([
      [getPetReq, { kind: "work", action: "pet" }],
      [putPetReq, { kind: "work", action: "pet" }],
      [getCatalogReq, { kind: "work", action: "pets" }],
      [postVisitReq, { kind: "work", action: "pets-visit" }],
    ]);

    expect(Object.keys(workPet).filter(name => /^[A-Z]+$/.test(name)).sort()).toEqual(["GET", "PUT"]);
    expect(Object.keys(workPets).filter(name => /^[A-Z]+$/.test(name)).sort()).toEqual(["GET"]);
    expect(Object.keys(workPetsVisit).filter(name => /^[A-Z]+$/.test(name)).sort()).toEqual(["POST"]);
    for (const route of [workPet, workPets, workPetsVisit]) {
      expect(route.dynamic).toBe("force-dynamic");
      expect(route.runtime).toBe("nodejs");
    }
  });

  it("widens validAccountPreferencesSnapshot strictly for work.pet without weakening existing checks", () => {
    expect(validAccountPreferencesSnapshot({
      schema_version: 1,
      work: { pet: { ref: { kind: "bundled", slug: "gigi" }, enabled: true, scale: 1 } },
    })).toBe(true);
    expect(validAccountPreferencesSnapshot({
      schema_version: 1,
      work: { pet: { ref: { kind: "personal", pet_id: "06080000-0000-4000-8000-000000000001" }, enabled: true, scale: 2.5 } },
    })).toBe(true);
    expect(validAccountPreferencesSnapshot({
      schema_version: 1,
      work: { pet: { ref: null, enabled: false, scale: 0.1 } },
    })).toBe(true);

    // Rejects missing/extra keys, forged provenance, invalid scale, invalid ref
    for (const bad of [
      { schema_version: 1, work: {} },
      { schema_version: 1, work: null },
      { schema_version: 1, work: { pet: { ref: null, enabled: false, scale: 1 }, extra: true } },
      { schema_version: 1, work: { pet: { ref: null, enabled: false, scale: 1, provenance: "explicit" } } },
      { schema_version: 1, work: { pet: { ref: null, enabled: "false", scale: 1 } } },
      { schema_version: 1, work: { pet: { ref: null, enabled: true, scale: 0 } } },
      { schema_version: 1, work: { pet: { ref: null, enabled: true, scale: 3.1 } } },
      { schema_version: 1, work: { pet: { ref: { kind: "personal", pet_id: "not-a-uuid" }, enabled: true, scale: 1 } } },
      { schema_version: 1, unknown: true },
    ]) {
      expect(validAccountPreferencesSnapshot(bad)).toBe(false);
    }
  });
});
