import { describe, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));
import { companyPeopleRoles } from "../company-people-roles";
import { MatrixAuthorityError } from "../matrix-authority";
import { matrixV1RouteHandler } from "@/lib/matrix-v1-test-helper";
const peopleRolesGet = matrixV1RouteHandler("companies/[companyId]/people-roles", "GET");
const descriptionPatch = matrixV1RouteHandler("companies/[companyId]/people/[memberRef]/description", "PATCH");

const issuer = "https://mas.example/";
const actorPrincipal = "00000000-0000-4000-8000-000000000001";
const companyId = "11111111-1111-4111-8111-111111111111";
const channelId = "22222222-2222-4222-8222-222222222222";
const memberRefA = "A".repeat(43);
const memberRefB = "B".repeat(43);
const digest = "ab".repeat(32);

const peopleRolesUrl = `https://atum.example/api/matrix/v1/companies/${companyId}/people-roles`;
const descriptionUrl = `https://atum.example/api/matrix/v1/companies/${companyId}/people/${memberRefA}/description`;
const auth = { authorization: "Bearer native-token" };

const samplePeopleRoles = {
  outcome: "ok",
  companyId,
  viewer: { memberRef: memberRefA, role: "admin" as const },
  snapshotDigest: digest,
  people: [
    {
      memberRef: memberRefA,
      role: "admin" as const,
      channelLeadOf: [{ channelId, revision: 2 }],
      title: "Engineering manager",
      reportsTo: memberRefB,
      descriptionRevision: 2,
    },
    {
      memberRef: memberRefB,
      role: "owner" as const,
      channelLeadOf: [],
      title: "Founder",
      reportsTo: null,
      descriptionRevision: 1,
    },
  ],
};

function makeRequest(url: string, method: string, body?: unknown, headers: HeadersInit = auth) {
  return new Request(url, {
    method,
    headers,
    body: body === undefined ? null : typeof body === "string" ? body : JSON.stringify(body),
  });
}

function makeFixture(options: { clientId?: string; active?: boolean; enabled?: boolean } = {}) {
  const { clientId = "desktop-client", active = true, enabled = true } = options;
  const introspect = vi.fn(async () => ({
    active,
    client_id: clientId,
    scope: "openid",
    token_type: "access_token",
    sub: "mas-human-sub",
    exp: Date.now() / 1000 + 300,
    nbf: Date.now() / 1000 - 10,
  }));
  const rpc = vi.fn(async (name: string, args?: Record<string, unknown>): Promise<unknown> => {
    if (name === "company_people_roles_admitted") {
      if (args?.p_operation === "read") return samplePeopleRoles;
      if (args?.p_operation === "write") {
        return {
          outcome: "ok",
          companyId,
          description: {
            memberRef: memberRefA,
            title: "Staff Engineer",
            reportsTo: memberRefB,
            descriptionRevision: 1,
          },
        };
      }
      return null;
    }
    if (name === "matrix_resolve_principal") return { principal: actorPrincipal };
    if (name === "company_people_roles_read") return samplePeopleRoles;
    if (name === "company_member_description_write") {
      return {
        outcome: "ok",
        companyId,
        description: {
          memberRef: memberRefA,
          title: "Staff Engineer",
          reportsTo: memberRefB,
          descriptionRevision: 1,
        },
      };
    }
    return null;
  });
  const handle = companyPeopleRoles(
    {
      issuer,
      nativeClientId: "desktop-client",
      iosDomainClientId: "ios-client",
    },
    { introspect },
    rpc,
    () => enabled,
  );
  return { handle, introspect, rpc };
}

describe("companyPeopleRoles (Wave P3 Part 1)", () => {
  it("defaults OFF to 404 not_found without calling MAS or RPC", async () => {
    const { handle, introspect, rpc } = makeFixture({ enabled: false });
    const rRead = await handle(makeRequest(peopleRolesUrl, "GET"), "people-roles", { companyId });
    expect(rRead.status).toBe(404);
    expect(rRead.headers.get("cache-control")).toBe("no-store");
    expect(rRead.headers.get("x-content-type-options")).toBe("nosniff");
    expect(await rRead.json()).toEqual({ schemaVersion: 1, error: "not_found" });

    const rPatch = await handle(
      makeRequest(descriptionUrl, "PATCH", { schemaVersion: 1, expectedRevision: 0, title: "Lead" }),
      "description",
      { companyId, memberRef: memberRefA },
    );
    expect(rPatch.status).toBe(404);
    expect(await rPatch.json()).toEqual({ schemaVersion: 1, error: "not_found" });
    expect(introspect).not.toHaveBeenCalled();
    expect(rpc).not.toHaveBeenCalled();
  });

  it("route handlers default OFF to 404 not_found when env flag is unset", async () => {
    const prior = process.env.ATUM_MATRIX_COMPANY_PEOPLE_ROLES_ENABLED;
    delete process.env.ATUM_MATRIX_COMPANY_PEOPLE_ROLES_ENABLED;
    try {
      const r1 = await peopleRolesGet(makeRequest(peopleRolesUrl, "GET"), {
        params: Promise.resolve({ companyId }),
      });
      const r2 = await descriptionPatch(makeRequest(descriptionUrl, "PATCH", {}), {
        params: Promise.resolve({ companyId, memberRef: memberRefA }),
      });
      for (const r of [r1, r2]) {
        expect(r.status).toBe(404);
        expect(await r.json()).toEqual({ schemaVersion: 1, error: "not_found" });
      }
    } finally {
      if (prior === undefined) delete process.env.ATUM_MATRIX_COMPANY_PEOPLE_ROLES_ENABLED;
      else process.env.ATUM_MATRIX_COMPANY_PEOPLE_ROLES_ENABLED = prior;
    }
  });

  it("refuses cookie, origin, principal spoofing, and runtime/controller/executor headers with 403", async () => {
    const { handle, introspect, rpc } = makeFixture();
    for (const header of [
      "cookie",
      "origin",
      "x-atum-principal",
      "x-atum-controller",
      "x-atum-runtime-credential",
      "x-atum-executor",
    ]) {
      const res = await handle(
        makeRequest(peopleRolesUrl, "GET", undefined, { ...auth, [header]: "present" }),
        "people-roles",
        { companyId },
      );
      expect(res.status, `header ${header}`).toBe(403);
      expect(await res.json()).toEqual({ schemaVersion: 1, error: "denied" });
    }
    expect(introspect).not.toHaveBeenCalled();
    expect(rpc).not.toHaveBeenCalled();
  });

  it("refuses missing/inactive bearer with 401 and non-desktop/ios transports with 403", async () => {
    const missing = makeFixture();
    const rMissing = await missing.handle(
      makeRequest(peopleRolesUrl, "GET", undefined, {}),
      "people-roles",
      { companyId },
    );
    expect(rMissing.status).toBe(401);
    expect(await rMissing.json()).toEqual({ schemaVersion: 1, error: "unauthenticated" });
    expect(missing.introspect).not.toHaveBeenCalled();

    const inactive = makeFixture({ active: false });
    const rInactive = await inactive.handle(
      makeRequest(peopleRolesUrl, "GET"),
      "people-roles",
      { companyId },
    );
    expect(rInactive.status).toBe(401);
    expect(await rInactive.json()).toEqual({ schemaVersion: 1, error: "unauthenticated" });

    for (const badClient of ["browser-client", "runtime-client", "controller-client", "executor-client"]) {
      const refused = makeFixture({ clientId: badClient });
      const res = await refused.handle(
        makeRequest(peopleRolesUrl, "GET"),
        "people-roles",
        { companyId },
      );
      expect(res.status, `client ${badClient}`).toBe(403);
      expect(await res.json()).toEqual({ schemaVersion: 1, error: "denied" });
      expect(refused.rpc).not.toHaveBeenCalled();
    }
  });

  it("returns 200 on GET people-roles and forwards admin PATCH description on desktop & ios", async () => {
    const desktop = makeFixture({ clientId: "desktop-client" });
    const rRead = await desktop.handle(makeRequest(peopleRolesUrl, "GET"), "people-roles", {
      companyId,
    });
    expect(rRead.status).toBe(200);
    expect(rRead.headers.get("cache-control")).toBe("no-store");
    expect(rRead.headers.get("x-content-type-options")).toBe("nosniff");
    expect(await rRead.json()).toEqual({
      schemaVersion: 1,
      companyId,
      viewer: samplePeopleRoles.viewer,
      snapshotDigest: digest,
      people: samplePeopleRoles.people,
    });
    expect(desktop.rpc).toHaveBeenLastCalledWith("company_people_roles_admitted", {
      p_issuer: issuer,
      p_subject: "mas-human-sub",
      p_operation: "read",
      p_company: companyId,
    });

    const ios = makeFixture({ clientId: "ios-client" });
    const rPatch = await ios.handle(
      makeRequest(descriptionUrl, "PATCH", {
        schemaVersion: 1,
        expectedRevision: 0,
        title: "Staff Engineer",
        reportsTo: memberRefB,
      }),
      "description",
      { companyId, memberRef: memberRefA },
    );
    expect(rPatch.status).toBe(200);
    expect(await rPatch.json()).toEqual({
      schemaVersion: 1,
      companyId,
      description: {
        memberRef: memberRefA,
        title: "Staff Engineer",
        reportsTo: memberRefB,
        descriptionRevision: 1,
      },
    });
    expect(ios.rpc).toHaveBeenLastCalledWith("company_people_roles_admitted", {
      p_issuer: issuer,
      p_subject: "mas-human-sub",
      p_operation: "write",
      p_company: companyId,
      p_member_ref: memberRefA,
      p_expected_revision: 0,
      p_patch: { title: "Staff Engineer", reportsTo: memberRefB },
    });
  });

  it("returns 403 denied for non-admin PATCH and non-member GET", async () => {
    const { handle, rpc } = makeFixture();
    rpc.mockRejectedValueOnce(new MatrixAuthorityError(403));

    const rPatch = await handle(
      makeRequest(descriptionUrl, "PATCH", {
        schemaVersion: 1,
        expectedRevision: 0,
        title: "Unauthorized",
      }),
      "description",
      { companyId, memberRef: memberRefA },
    );
    expect(rPatch.status).toBe(403);
    expect(await rPatch.json()).toEqual({ schemaVersion: 1, error: "denied" });

    rpc.mockRejectedValueOnce(new MatrixAuthorityError(403));
    const rRead = await handle(makeRequest(peopleRolesUrl, "GET"), "people-roles", { companyId });
    expect(rRead.status).toBe(403);
    expect(await rRead.json()).toEqual({ schemaVersion: 1, error: "denied" });
  });

  it("rejects self-manager, invalid reportsTo, malformed titles/bodies (400), oversized body (413), and bad params (404)", async () => {
    const { handle, rpc } = makeFixture();

    // Self-manager refused before calling RPC.
    const rSelf = await handle(
      makeRequest(descriptionUrl, "PATCH", {
        schemaVersion: 1,
        expectedRevision: 0,
        reportsTo: memberRefA,
      }),
      "description",
      { companyId, memberRef: memberRefA },
    );
    expect(rSelf.status).toBe(400);
    expect(await rSelf.json()).toEqual({ schemaVersion: 1, error: "invalid" });

    // Schema violations refused before calling RPC.
    const badBodies = [
      { schemaVersion: 2, expectedRevision: 0, title: "Lead" },
      { schemaVersion: 1, expectedRevision: 0 },
      { schemaVersion: 1, expectedRevision: 0, title: "Lead", unknown: 1 },
      { schemaVersion: 1, expectedRevision: -1, title: "Lead" },
      { schemaVersion: 1, expectedRevision: 0, title: "   " },
      { schemaVersion: 1, expectedRevision: 0, title: " Lead " },
      { schemaVersion: 1, expectedRevision: 0, title: "Bi\u0300nh" },
      { schemaVersion: 1, expectedRevision: 0, title: "Lead\nBreak" },
      { schemaVersion: 1, expectedRevision: 0, title: "Lead\u202eBidi" },
      { schemaVersion: 1, expectedRevision: 0, title: "Lead\ud800" },
      { schemaVersion: 1, expectedRevision: 0, title: "\u{1F600}".repeat(161) },
      { schemaVersion: 1, expectedRevision: 0, reportsTo: "short-ref" },
    ];
    for (const body of badBodies) {
      const res = await handle(makeRequest(descriptionUrl, "PATCH", body), "description", {
        companyId,
        memberRef: memberRefA,
      });
      expect(res.status).toBe(400);
      expect(await res.json()).toEqual({ schemaVersion: 1, error: "invalid" });
    }
    expect(rpc).not.toHaveBeenCalled();

    // Invalid reportsTo (unknown/inactive manager in SQL -> MatrixAuthorityError 400).
    rpc.mockRejectedValueOnce(new MatrixAuthorityError(400));
    const rInvalidMgr = await handle(
      makeRequest(descriptionUrl, "PATCH", {
        schemaVersion: 1,
        expectedRevision: 0,
        reportsTo: "C".repeat(43),
      }),
      "description",
      { companyId, memberRef: memberRefA },
    );
    expect(rInvalidMgr.status).toBe(400);
    expect(await rInvalidMgr.json()).toEqual({ schemaVersion: 1, error: "invalid" });

    // Oversized body -> 413 too_large; bad path params -> 404; query string -> 400.
    const huge = JSON.stringify({
      schemaVersion: 1,
      expectedRevision: 0,
      title: "a".repeat(20_000),
    });
    const r413 = await handle(makeRequest(descriptionUrl, "PATCH", huge), "description", {
      companyId,
      memberRef: memberRefA,
    });
    expect(r413.status).toBe(413);
    expect(await r413.json()).toEqual({ schemaVersion: 1, error: "too_large" });

    expect(
      (
        await handle(makeRequest(`${peopleRolesUrl}?extra=1`, "GET"), "people-roles", {
          companyId,
        })
      ).status,
    ).toBe(400);
    expect(
      (
        await handle(makeRequest(peopleRolesUrl, "GET"), "people-roles", {
          companyId: "not-a-uuid",
        })
      ).status,
    ).toBe(404);
    expect(
      (
        await handle(makeRequest(descriptionUrl, "PATCH", {}), "description", {
          companyId,
          memberRef: "too-short",
        })
      ).status,
    ).toBe(404);
  });

  it("returns typed 409 conflict carrying current, supports clear-to-null without deletion, and never maps store failure to empty", async () => {
    const { handle, rpc } = makeFixture();

    // 409 conflict carrying current description (scope: "description").
    const current = {
      memberRef: memberRefA,
      title: "Principal Engineer",
      reportsTo: memberRefB,
      descriptionRevision: 3,
    };
    rpc.mockResolvedValueOnce({ outcome: "conflict", scope: "description", current });
    const rConflict = await handle(
      makeRequest(descriptionUrl, "PATCH", {
        schemaVersion: 1,
        expectedRevision: 2,
        title: "Stale Title",
      }),
      "description",
      { companyId, memberRef: memberRefA },
    );
    expect(rConflict.status).toBe(409);
    expect(await rConflict.json()).toEqual({
      schemaVersion: 1,
      error: "conflict",
      scope: "description",
      current,
    });

    // Clear-to-null advances revision without deleting the row.
    rpc.mockResolvedValueOnce({
      outcome: "ok",
      companyId,
      description: {
        memberRef: memberRefA,
        title: null,
        reportsTo: null,
        descriptionRevision: 4,
      },
    });
    const rClear = await handle(
      makeRequest(descriptionUrl, "PATCH", {
        schemaVersion: 1,
        expectedRevision: 3,
        title: null,
        reportsTo: null,
      }),
      "description",
      { companyId, memberRef: memberRefA },
    );
    expect(rClear.status).toBe(200);
    expect(await rClear.json()).toEqual({
      schemaVersion: 1,
      companyId,
      description: {
        memberRef: memberRefA,
        title: null,
        reportsTo: null,
        descriptionRevision: 4,
      },
    });

    // Target memberRef not active -> 404 not_found.
    rpc.mockResolvedValueOnce({ outcome: "not_found" });
    const rNotFound = await handle(
      makeRequest(descriptionUrl, "PATCH", {
        schemaVersion: 1,
        expectedRevision: 0,
        title: "Ghost",
      }),
      "description",
      { companyId, memberRef: memberRefA },
    );
    expect(rNotFound.status).toBe(404);
    expect(await rNotFound.json()).toEqual({ schemaVersion: 1, error: "not_found" });

    // Store failure -> 503 unavailable, never people: [].
    rpc.mockRejectedValueOnce(new Error("db connection dropped"));
    const r503 = await handle(makeRequest(peopleRolesUrl, "GET"), "people-roles", { companyId });
    expect(r503.status).toBe(503);
    const body503 = await r503.json();
    expect(body503).toEqual({ schemaVersion: 1, error: "unavailable" });
    expect("people" in body503).toBe(false);

    // Bare 409 exception is never emitted without `current` -> 503 unavailable.
    rpc.mockRejectedValueOnce(new MatrixAuthorityError(409));
    const rBare409 = await handle(
      makeRequest(descriptionUrl, "PATCH", {
        schemaVersion: 1,
        expectedRevision: 0,
        title: "Oops",
      }),
      "description",
      { companyId, memberRef: memberRefA },
    );
    expect(rBare409.status).toBe(503);
    expect(await rBare409.json()).toEqual({ schemaVersion: 1, error: "unavailable" });
  });

  it("falls back to legacy 2-RPC path only on wrapper-scoped 42883/PGRST202 and never on inner 42883", async () => {
    const fallback = makeFixture();
    fallback.rpc.mockRejectedValueOnce(Object.assign(new MatrixAuthorityError(503), { code: "PGRST202", missingRpc: "company_people_roles_admitted" }));
    const res = await fallback.handle(makeRequest(peopleRolesUrl, "GET"), "people-roles", { companyId });
    expect(res.status).toBe(200);
    expect(fallback.rpc.mock.calls.map(([name]) => name)).toEqual([
      "company_people_roles_admitted",
      "matrix_resolve_principal",
      "company_people_roles_read",
    ]);

    const inner = makeFixture();
    inner.rpc.mockRejectedValueOnce(Object.assign(new Error("function atum.company_people_roles_read(uuid, uuid) does not exist"), { code: "42883" }));
    const innerRes = await inner.handle(makeRequest(peopleRolesUrl, "GET"), "people-roles", { companyId });
    expect(innerRes.status).toBe(503);
    expect(inner.rpc.mock.calls.map(([name]) => name)).toEqual(["company_people_roles_admitted"]);
  });
});
