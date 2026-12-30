import { describe, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));
import { matrixContacts } from "../matrix-contacts";
import { MatrixAuthorityError } from "../matrix-authority";
import { matrixV1RouteHandler } from "@/lib/matrix-v1-test-helper";
const collectionGet = matrixV1RouteHandler("contacts", "GET");
const collectionPost = matrixV1RouteHandler("contacts", "POST");
const itemDelete = matrixV1RouteHandler("contacts/[contactId]", "DELETE");
const itemGet = matrixV1RouteHandler("contacts/[contactId]", "GET");
const itemPatch = matrixV1RouteHandler("contacts/[contactId]", "PATCH");

const issuer = "https://mas.example/";
const ownerPrincipal = "00000000-0000-4000-8000-000000000001";
const contactId = "0b6f1a20-0000-4000-8000-000000000001";
const collectionUrl = "https://atum.example/api/matrix/v1/contacts";
const itemUrl = `${collectionUrl}/${contactId}`;
const auth = { authorization: "Bearer native-token" };

const sampleContact = {
  contactId,
  subject: { matrixUser: "@binh:chat.example", state: "active" as const },
  alias: "B\u00ecnh",
  relationship: "friend",
  note: "Met in Hanoi",
  revision: 1,
  createdAt: "2026-12-13T02:00:00Z",
  updatedAt: "2026-12-13T02:00:00Z",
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
    if (name === "matrix_contacts_admitted") {
      const op = args?.p_operation;
      if (op === "list") return { outcome: "ok", bookRevision: 0, contacts: [] };
      if (op === "read") return { outcome: "ok", bookRevision: 1, contact: sampleContact };
      if (op === "save") return { outcome: "ok", bookRevision: 1, contact: sampleContact };
      if (op === "update") {
        return { outcome: "ok", bookRevision: 2, contact: { ...sampleContact, revision: 2, note: null } };
      }
      if (op === "remove") {
        return { outcome: "ok", bookRevision: 3, contactId, removed: true };
      }
      return null;
    }
    if (name === "matrix_resolve_principal") return { principal: ownerPrincipal };
    if (name === "contact_list") return { outcome: "ok", bookRevision: 0, contacts: [] };
    if (name === "contact_read") return { outcome: "ok", bookRevision: 1, contact: sampleContact };
    if (name === "contact_save") return { outcome: "ok", bookRevision: 1, contact: sampleContact };
    if (name === "contact_update") {
      return { outcome: "ok", bookRevision: 2, contact: { ...sampleContact, revision: 2, note: null } };
    }
    if (name === "contact_remove") {
      return { outcome: "ok", bookRevision: 3, contactId, removed: true };
    }
    return null;
  });
  const handle = matrixContacts(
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

describe("matrixContacts (atum.contacts/1)", () => {
  it("returns 404 not_found when ATUM_MATRIX_CONTACTS_ENABLED is OFF without calling MAS or RPC", async () => {
    const { handle, introspect, rpc } = makeFixture({ enabled: false });
    const res = await handle(makeRequest(collectionUrl, "GET"), "collection");
    expect(res.status).toBe(404);
    expect(res.headers.get("cache-control")).toBe("no-store");
    expect(await res.json()).toEqual({ schemaVersion: 1, error: "not_found" });
    expect(introspect).not.toHaveBeenCalled();
    expect(rpc).not.toHaveBeenCalled();
  });

  it("route handlers default OFF to 404 not_found when env flag is unset", async () => {
    const prior = process.env.ATUM_MATRIX_CONTACTS_ENABLED;
    delete process.env.ATUM_MATRIX_CONTACTS_ENABLED;
    try {
      const r1 = await collectionGet(makeRequest(collectionUrl, "GET"));
      const r2 = await collectionPost(makeRequest(collectionUrl, "POST", {}));
      const r3 = await itemGet(makeRequest(itemUrl, "GET"), { params: Promise.resolve({ contactId }) });
      const r4 = await itemPatch(makeRequest(itemUrl, "PATCH", {}), { params: Promise.resolve({ contactId }) });
      const r5 = await itemDelete(makeRequest(itemUrl, "DELETE", {}), { params: Promise.resolve({ contactId }) });
      for (const r of [r1, r2, r3, r4, r5]) {
        expect(r.status).toBe(404);
        expect(await r.json()).toEqual({ schemaVersion: 1, error: "not_found" });
      }
    } finally {
      if (prior === undefined) delete process.env.ATUM_MATRIX_CONTACTS_ENABLED;
      else process.env.ATUM_MATRIX_CONTACTS_ENABLED = prior;
    }
  });

  it("refuses cookie, origin, principal spoofing, and controller/runtime/executor headers with 403", async () => {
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
        makeRequest(collectionUrl, "GET", undefined, { ...auth, [header]: "present" }),
        "collection",
      );
      expect(res.status, `header ${header}`).toBe(403);
      expect(await res.json()).toEqual({ schemaVersion: 1, error: "denied" });
    }
    expect(introspect).not.toHaveBeenCalled();
    expect(rpc).not.toHaveBeenCalled();
  });

  it("refuses missing/inactive bearers with 401 and non-desktop/ios transports with 403", async () => {
    const missing = makeFixture();
    const rMissing = await missing.handle(makeRequest(collectionUrl, "GET", undefined, {}), "collection");
    expect(rMissing.status).toBe(401);
    expect(await rMissing.json()).toEqual({ schemaVersion: 1, error: "unauthenticated" });
    expect(missing.introspect).not.toHaveBeenCalled();

    const inactive = makeFixture({ active: false });
    const rInactive = await inactive.handle(makeRequest(collectionUrl, "GET"), "collection");
    expect(rInactive.status).toBe(401);
    expect(await rInactive.json()).toEqual({ schemaVersion: 1, error: "unauthenticated" });

    for (const badClient of ["browser-client", "runtime-client", "controller-client", "executor-client"]) {
      const refused = makeFixture({ clientId: badClient });
      const res = await refused.handle(makeRequest(collectionUrl, "GET"), "collection");
      expect(res.status, `client ${badClient}`).toBe(403);
      expect(await res.json()).toEqual({ schemaVersion: 1, error: "denied" });
      expect(refused.rpc).not.toHaveBeenCalled();
    }
  });

  it("admits desktop and ios transports and forwards normalized payloads to SQL RPCs", async () => {
    const desktop = makeFixture({ clientId: "desktop-client" });
    const listRes = await desktop.handle(makeRequest(collectionUrl, "GET"), "collection");
    expect(listRes.status).toBe(200);
    expect(await listRes.json()).toEqual({ schemaVersion: 1, bookRevision: 0, contacts: [] });

    const saveRes = await desktop.handle(
      makeRequest(collectionUrl, "POST", {
        schemaVersion: 1,
        expectedBookRevision: 0,
        subject: { matrixUser: "@binh:chat.example" },
        alias: "B\u00ecnh",
        relationship: "friend",
        note: "Met in Hanoi",
      }),
      "collection",
    );
    expect(saveRes.status).toBe(201);
    expect(await saveRes.json()).toEqual({ schemaVersion: 1, bookRevision: 1, contact: sampleContact });
    expect(desktop.rpc).toHaveBeenLastCalledWith("matrix_contacts_admitted", {
      p_issuer: issuer,
      p_subject: "mas-human-sub",
      p_operation: "save",
      p_expected_revision: 0,
      p_subject_mxid: "@binh:chat.example",
      p_alias: "B\u00ecnh",
      p_relationship: "friend",
      p_note: "Met in Hanoi",
      p_via: "desktop",
    });

    const ios = makeFixture({ clientId: "ios-client" });
    const patchRes = await ios.handle(
      makeRequest(itemUrl, "PATCH", { schemaVersion: 1, expectedRevision: 1, note: null }),
      "item",
      { contactId },
    );
    expect(patchRes.status).toBe(200);
    expect(ios.rpc).toHaveBeenLastCalledWith("matrix_contacts_admitted", {
      p_issuer: issuer,
      p_subject: "mas-human-sub",
      p_operation: "update",
      p_contact_id: contactId,
      p_expected_revision: 1,
      p_patch: { note: null },
      p_via: "ios",
    });

    const delRes = await ios.handle(
      makeRequest(itemUrl, "DELETE", { schemaVersion: 1, expectedRevision: 2 }),
      "item",
      { contactId },
    );
    expect(delRes.status).toBe(200);
    expect(await delRes.json()).toEqual({
      schemaVersion: 1,
      bookRevision: 3,
      contactId,
      removed: true,
    });
  });

  it("enforces strict schema validation (400) and body size limit (413) before RPC", async () => {
    const { handle, rpc } = makeFixture();
    const invalidCases: Array<[string, string, "collection" | "item", unknown]> = [
      [collectionUrl, "POST", "collection", { schemaVersion: 2, expectedBookRevision: 0, subject: { matrixUser: "@binh:chat.example" } }],
      [collectionUrl, "POST", "collection", { schemaVersion: 1, expectedBookRevision: 0, subject: { matrixUser: "@binh:chat.example" }, unknown: 1 }],
      [collectionUrl, "POST", "collection", { schemaVersion: 1, expectedBookRevision: 0, requestId: contactId, subject: { matrixUser: "@binh:chat.example" } }],
      [collectionUrl, "POST", "collection", { schemaVersion: 1, expectedBookRevision: 0, subject: { matrixUser: "@binh:chat.example" }, alias: "   " }],
      [collectionUrl, "POST", "collection", { schemaVersion: 1, expectedBookRevision: 0, subject: { matrixUser: "@binh:chat.example" }, alias: " B\u00ecnh " }],
      [collectionUrl, "POST", "collection", { schemaVersion: 1, expectedBookRevision: 0, subject: { matrixUser: "@binh:chat.example" }, alias: "Bi\u0300nh" }],
      [collectionUrl, "POST", "collection", { schemaVersion: 1, expectedBookRevision: 0, subject: { matrixUser: "@binh:chat.example" }, alias: "\u{1F600}".repeat(121) }],
      [collectionUrl, "POST", "collection", { schemaVersion: 1, expectedBookRevision: 0, subject: { matrixUser: "@binh:chat.example" }, alias: "A\nB" }],
      [collectionUrl, "POST", "collection", { schemaVersion: 1, expectedBookRevision: 0, subject: { matrixUser: "@binh:chat.example" }, alias: "A\u202eB" }],
      [itemUrl, "PATCH", "item", { schemaVersion: 1, expectedRevision: 1 }],
      [itemUrl, "DELETE", "item", { schemaVersion: 1, expectedRevision: 0 }],
    ];
    for (const [url, method, action, body] of invalidCases) {
      const res = await handle(makeRequest(url, method, body), action, action === "item" ? { contactId } : {});
      expect(res.status).toBe(400);
      expect(await res.json()).toEqual({ schemaVersion: 1, error: "invalid" });
    }

    // Query string refused as 400; invalid contactId UUID refused as 404.
    expect((await handle(makeRequest(`${collectionUrl}?q=1`, "GET"), "collection")).status).toBe(400);
    expect((await handle(makeRequest(`${collectionUrl}/not-a-uuid`, "GET"), "item", { contactId: "not-a-uuid" })).status).toBe(404);

    // Oversized body returns 413 too_large.
    const huge = JSON.stringify({
      schemaVersion: 1,
      expectedBookRevision: 0,
      subject: { matrixUser: "@binh:chat.example" },
      note: "a".repeat(20_000),
    });
    const res413 = await handle(makeRequest(collectionUrl, "POST", huge), "collection");
    expect(res413.status).toBe(413);
    expect(await res413.json()).toEqual({ schemaVersion: 1, error: "too_large" });
    expect(rpc).not.toHaveBeenCalled();
  });

  it("returns typed 409 conflicts with current (including null), 409 limit_reached, and 404 subject_unavailable", async () => {
    const { handle, rpc } = makeFixture();
    const saveBody = {
      schemaVersion: 1,
      expectedBookRevision: 0,
      subject: { matrixUser: "@binh:chat.example" },
      alias: "B\u00ecnh",
    };

    // Lost-save + delete interleaving: 409 book conflict with current: null
    rpc.mockResolvedValueOnce({ outcome: "conflict", scope: "book", current: null, bookRevision: 2 });
    const rBookNull = await handle(makeRequest(collectionUrl, "POST", saveBody), "collection");
    expect(rBookNull.status).toBe(409);
    expect(await rBookNull.json()).toEqual({
      schemaVersion: 1,
      error: "conflict",
      scope: "book",
      current: null,
      bookRevision: 2,
    });

    // Lost-save + edit interleaving: 409 book conflict with edited current
    const edited = { ...sampleContact, note: "Mobile edit", revision: 2 };
    rpc.mockResolvedValueOnce({ outcome: "conflict", scope: "book", current: edited, bookRevision: 2 });
    const rBookCurrent = await handle(makeRequest(collectionUrl, "POST", saveBody), "collection");
    expect(rBookCurrent.status).toBe(409);
    expect(await rBookCurrent.json()).toEqual({
      schemaVersion: 1,
      error: "conflict",
      scope: "book",
      current: edited,
      bookRevision: 2,
    });

    // Cap 500: 409 limit_reached
    rpc.mockResolvedValueOnce({ outcome: "limit_reached", limit: 500, bookRevision: 500 });
    const rCap = await handle(makeRequest(collectionUrl, "POST", saveBody), "collection");
    expect(rCap.status).toBe(409);
    expect(await rCap.json()).toEqual({
      schemaVersion: 1,
      error: "limit_reached",
      limit: 500,
      bookRevision: 500,
    });

    // Uniform 404 subject_unavailable
    rpc.mockResolvedValueOnce({ outcome: "subject_unavailable" });
    const rSub = await handle(makeRequest(collectionUrl, "POST", saveBody), "collection");
    expect(rSub.status).toBe(404);
    expect(await rSub.json()).toEqual({ schemaVersion: 1, error: "subject_unavailable" });

    // Stale PATCH conflict with current
    rpc.mockResolvedValueOnce({ outcome: "conflict", scope: "contact", current: edited, bookRevision: 2 });
    const rPatchConflict = await handle(
      makeRequest(itemUrl, "PATCH", { schemaVersion: 1, expectedRevision: 1, alias: "Stale" }),
      "item",
      { contactId },
    );
    expect(rPatchConflict.status).toBe(409);
    expect(await rPatchConflict.json()).toEqual({
      schemaVersion: 1,
      error: "conflict",
      scope: "contact",
      current: edited,
      bookRevision: 2,
    });
  });

  it("maps 403/429/503 RPC errors explicitly and NEVER turns store failures into contacts: []", async () => {
    const { handle, rpc } = makeFixture();

    // 403 denied (deleting/suspended owner)
    rpc.mockRejectedValueOnce(new MatrixAuthorityError(403));
    const r403 = await handle(makeRequest(collectionUrl, "GET"), "collection");
    expect(r403.status).toBe(403);
    expect(await r403.json()).toEqual({ schemaVersion: 1, error: "denied" });

    // 429 rate_limited with Retry-After
    rpc.mockRejectedValueOnce(new MatrixAuthorityError(429, undefined, 42));
    const r429 = await handle(makeRequest(collectionUrl, "GET"), "collection");
    expect(r429.status).toBe(429);
    expect(r429.headers.get("retry-after")).toBe("42");
    expect(await r429.json()).toEqual({ schemaVersion: 1, error: "rate_limited" });

    // Store exception (error-as-empty is a rejection!)
    rpc.mockRejectedValueOnce(new Error("database connection lost"));
    const rErr = await handle(makeRequest(collectionUrl, "GET"), "collection");
    expect(rErr.status).toBe(503);
    const errBody = await rErr.json();
    expect(errBody).toEqual({ schemaVersion: 1, error: "unavailable" });
    expect("contacts" in errBody).toBe(false);

    // Malformed / leaked RPC payloads -> 503 unavailable (never empty array)
    for (const malformed of [
      null,
      [],
      { outcome: "ok", bookRevision: 0, contacts: null },
      { outcome: "ok", bookRevision: 0, contacts: [{ ...sampleContact, principalId: ownerPrincipal }] },
      { outcome: "unexpected" },
    ]) {
      rpc.mockResolvedValueOnce(malformed);
      const res = await handle(makeRequest(collectionUrl, "GET"), "collection");
      expect(res.status).toBe(503);
      expect(await res.json()).toEqual({ schemaVersion: 1, error: "unavailable" });
    }
  });

  it("falls back to legacy 2-RPC path only on wrapper-scoped 42883/PGRST202 and never on inner 42883", async () => {
    for (const missingErr of [
      Object.assign(new MatrixAuthorityError(503), { code: "PGRST202", missingRpc: "matrix_contacts_admitted" }),
      Object.assign(new Error("function atum.matrix_contacts_admitted(text, text, text) does not exist"), { code: "42883" }),
    ]) {
      const { handle, rpc } = makeFixture();
      rpc.mockRejectedValueOnce(missingErr);
      const res = await handle(makeRequest(collectionUrl, "GET"), "collection");
      expect(res.status).toBe(200);
      expect(rpc.mock.calls.map(([name]) => name)).toEqual([
        "matrix_contacts_admitted",
        "matrix_resolve_principal",
        "contact_list",
      ]);
    }
    for (const failure of [
      { code: "42883", message: "function atum.contact_list(uuid) does not exist" },
      { code: "42883" },
      { code: "PGRST202", message: "Could not find the function atum.contact_list(p_owner) in the schema cache" },
      { code: "PGRST202", missingRpc: "company_bot_fleet_admitted" },
    ]) {
      const { handle, rpc } = makeFixture();
      rpc.mockRejectedValueOnce(failure);
      const res = await handle(makeRequest(collectionUrl, "GET"), "collection");
      expect(res.status).toBe(503);
      expect(rpc.mock.calls.map(([name]) => name)).toEqual(["matrix_contacts_admitted"]);
    }
  });
});
