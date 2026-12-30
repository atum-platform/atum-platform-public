// @vitest-environment node
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { afterEach, expect, it, vi } from "vitest";
import { GET as me } from "../../app/api/matrix/v1/me/route";
import { matrixV1RouteHandler } from "@/lib/matrix-v1-test-helper";
const list = matrixV1RouteHandler("drive-shares", "GET");
const read = matrixV1RouteHandler("drive-shares/[grantId]", "GET");
const prepare = matrixV1RouteHandler("drive-shares/prepare", "POST");
const confirm = matrixV1RouteHandler("drive-shares/[grantId]/confirm", "POST");
const open = matrixV1RouteHandler("drive-shares/[grantId]/open", "POST");
const revoke = matrixV1RouteHandler("drive-shares/[grantId]/revoke", "POST");

const fakes = vi.hoisted(() => ({ rpc: vi.fn(), introspect: vi.fn(), room: vi.fn(), event: vi.fn() }));
vi.mock("server-only", () => ({}));
vi.mock("../supabase/service", () => ({
  createServiceRoleClient: () => ({ schema: () => ({ rpc: async (...args: unknown[]) => ({ data: await fakes.rpc(...args) }) }) }),
}));
vi.mock("../matrix-authority", async importOriginal => ({
  ...await importOriginal<typeof import("../matrix-authority")>(),
  masAuthority: () => ({ introspect: fakes.introspect, synapseRoomState: fakes.room, synapseRoomEvent: fakes.event }),
}));

const fixture = (name: string) => JSON.parse(readFileSync(new URL(
  `../../../../../spec/identity-forward/v1/fixtures/${name}.json`, import.meta.url), "utf8"));
const input = fixture("confirm.request");
const actor = "91000000-0000-4000-8000-000000000099";
const scope = { resource: { storage: "storage", space: "space", opaque: input.grantId }, userId: "owner", username: "subject" };
const stat = { name: "Q4 budget.pdf", size: 482113, contentType: "application/pdf" };
const ctx = { params: Promise.resolve({ grantId: input.grantId }) };
const request = (path: string, body?: unknown, headers?: Record<string, string>) => new Request(
  `https://api.example/api/matrix/v1/${path}`, { method: body === undefined ? "GET" : "POST",
    headers: { "Atum-Identity-Forward": "1", authorization: "Bearer domain-session", ...headers },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }) });
const share = (action = "") => `drive-shares/${input.grantId}${action ? `/${action}` : ""}`;

function configure() {
  for (const [key, value] of Object.entries({
    ATUM_MATRIX_DOMAIN_ENABLED: "true", ATUM_MATRIX_ISSUER: "https://mas.example/",
    ATUM_MATRIX_NATIVE_CLIENT_ID: "native", ATUM_MATRIX_INTROSPECTION_CLIENT_ID: "reader",
    ATUM_MATRIX_INTROSPECTION_CLIENT_SECRET: "reader-secret", ATUM_MATRIX_OPERATOR_CLIENT_ID: "operator",
    ATUM_MATRIX_OPERATOR_CLIENT_SECRET: "operator-secret", ATUM_MATRIX_ADMIN_BASE_URL: "https://admin.example/",
    ATUM_IDENTITY_FORWARD_ENABLED: "true", ATUM_DRIVE_SHARE_ORIGIN: "https://drive.example/",
    ATUM_DRIVE_SHARE_METADATA_KEY: "d".repeat(43),
  })) vi.stubEnv(key, value);
  fakes.introspect.mockResolvedValue({ active: true, client_id: "native", token_type: "access_token",
    sub: "authenticated-subject", scope: "openid", nbf: Date.now() / 1_000 - 10, exp: Date.now() / 1_000 + 60 });
  fakes.room.mockResolvedValue({ state: [
    { type: "m.room.join_rules", state_key: "", content: { join_rule: "invite" } },
    ...["@alice:atum.test", "@user-b1b2c3d4:atum.test"].map(state_key =>
      ({ type: "m.room.member", state_key, content: { membership: "join" } })),
  ] });
  fakes.event.mockResolvedValue({ event: { event_id: input.eventId, room_id: input.roomId,
    sender: "@alice:atum.test", type: "m.room.encrypted" } });
}

afterEach(() => { vi.unstubAllEnvs(); vi.unstubAllGlobals(); vi.resetAllMocks(); });

it("advertises on authenticated /me only while enabled and refuses disabled routes", async () => {
  configure();
  fakes.rpc.mockResolvedValue({ principal: actor, subject: "authenticated-subject", issuer: "https://mas.example/" });
  expect((await me(request("me"))).headers.get("Atum-Identity-Forward")).toBe("1");
  vi.stubEnv("ATUM_IDENTITY_FORWARD_ENABLED", "false");
  expect((await me(request("me"))).headers.get("Atum-Identity-Forward")).toBeNull();
  const disabled = await list(request("drive-shares?role=grantor"));
  expect(disabled.status).toBe(503);
  expect(disabled.headers.get("Atum-Identity-Forward")).toBeNull();
});

it("prepare derives the actor in 1 RPC, verifies the room, and stats only SQL's custody scope", async () => {
  configure();
  fakes.rpc.mockResolvedValueOnce({ storageScope: scope })
    .mockResolvedValueOnce(fixture("prepare.response"));
  const fetcher = vi.fn(async () => Response.json(stat));
  vi.stubGlobal("fetch", fetcher);
  const body = fixture("prepare.request");
  const result = await prepare(request("drive-shares/prepare", body));
  expect(result.status).toBe(200);
  expect(await result.json()).toEqual(fixture("prepare.response"));
  expect(result.headers.get("Cache-Control")).toBe("no-store");
  expect(fakes.introspect).toHaveBeenCalledWith("domain-session");
  expect(fakes.rpc).toHaveBeenCalledTimes(2);
  expect(fakes.rpc).toHaveBeenNthCalledWith(1, "drive_share_prepare_for_subject", {
    p_issuer: "https://mas.example/", p_subject: "authenticated-subject", p_input: body, p_evidence: null,
  });
  expect(fakes.rpc).toHaveBeenNthCalledWith(2, "drive_share_prepare_for_subject", {
    p_issuer: "https://mas.example/", p_subject: "authenticated-subject", p_input: body,
    p_evidence: { roomId: body.roomId, private: true, members: ["@alice:atum.test", body.recipientMatrixUser], name: stat.name },
  });
  expect(fetcher).toHaveBeenCalledWith(new URL("https://drive.example/atum/drive-shares/internal/stat"),
    expect.objectContaining({ body: JSON.stringify(scope), redirect: "error" }));
});

it("prepare handles first-time needsHumanRecord fallback and retries prepare cleanly", async () => {
  configure();
  fakes.rpc.mockResolvedValueOnce({ needsHumanRecord: true, actorPrincipal: actor })
    .mockResolvedValueOnce({ storageScope: scope })
    .mockResolvedValueOnce(fixture("prepare.response"));
  vi.stubGlobal("fetch", vi.fn(async () => Response.json(stat)));
  const body = fixture("prepare.request");
  const result = await prepare(request("drive-shares/prepare", body));
  expect(result.status).toBe(200);
  expect(await result.json()).toEqual(fixture("prepare.response"));
  expect(fakes.rpc).toHaveBeenNthCalledWith(1, "drive_share_prepare_for_subject", {
    p_issuer: "https://mas.example/", p_subject: "authenticated-subject", p_input: body, p_evidence: null,
  });
  expect(fakes.rpc).toHaveBeenNthCalledWith(2, "drive_share_prepare", {
    p_actor: actor, p_input: body, p_evidence: null,
  });
});

it("confirms only from the trusted encrypted event and current room evidence without separate principal RPC", async () => {
  configure();
  fakes.rpc.mockResolvedValueOnce({ verifyDelivery: true })
    .mockResolvedValueOnce(fixture("confirm.response"));
  const result = await confirm(request(share("confirm"), input), ctx);
  expect(result.status).toBe(200);
  expect(fakes.event).toHaveBeenCalledWith(input.roomId, input.eventId);
  expect(fakes.rpc).toHaveBeenCalledTimes(2);
  expect(fakes.rpc).toHaveBeenLastCalledWith("drive_share_confirm_for_subject", {
    p_issuer: "https://mas.example/", p_subject: "authenticated-subject", p_grant: input.grantId, p_input: input,
    p_evidence: expect.objectContaining({ private: true, eventId: input.eventId, sender: "@alice:atum.test" }),
  });
});

it("open mints an opaque stream credential, retains two digests, and projects the closed response in 2 RPCs", async () => {
  configure();
  const { streamGrant, ...wire } = fixture("open.response");
  fakes.rpc.mockResolvedValueOnce({ storageScope: scope })
    .mockResolvedValueOnce({ ...wire, issuedAtMs: streamGrant.issuedAtMs, expiresAtMs: streamGrant.expiresAtMs });
  vi.stubGlobal("fetch", vi.fn(async () => Response.json(stat)));
  const response = await open(request(share("open"), { grantId: input.grantId }), ctx);
  expect(response.status).toBe(200);
  const { streamGrant: credential, ...rest } = await response.json();
  expect(rest).toEqual(wire);
  expect(credential.value).toMatch(/^[A-Za-z0-9_-]{43}$/);
  const hash = (value: string) => createHash("sha256").update(value).digest("hex");
  expect(fakes.rpc).toHaveBeenCalledTimes(2);
  expect(fakes.rpc).toHaveBeenLastCalledWith("drive_share_open_for_subject", {
    p_issuer: "https://mas.example/", p_subject: "authenticated-subject", p_grant: input.grantId,
    p_token_digest: hash(credential.value), p_session_digest: hash("domain-session"), p_item: stat,
  });
});

it("rejects bad wire, cookie, bearer, path/body mismatch, and unknown fields with zero DB RPCs", async () => {
  configure();
  for (const [headers, body, status] of [
    [{ "Atum-Identity-Forward": "2" }, input, 400],
    [{ cookie: "session=1" }, input, 403],
    [{ authorization: "" }, input, 401],
    [{}, { ...input, grantId: actor }, 400],
    [{}, { ...input, principal: actor }, 400],
  ] as const) {
    expect((await confirm(request(share("confirm"), body, headers), ctx)).status).toBe(status);
  }
  expect(fakes.rpc).not.toHaveBeenCalled();
  expect(fakes.event).not.toHaveBeenCalled();
});

it("routes scoped receipt, list and revoke calls in 1 DB RPC each and returns SQL refusals without echoing internals", async () => {
  configure();
  const receipt = fixture("receipt.grantor");
  const listing = fixture("list.response");
  fakes.rpc.mockImplementation(async (name: string) => ({
    drive_share_read_for_subject: receipt, drive_share_list_for_subject: listing,
    drive_share_revoke_for_subject: fixture("revoke.response"),
    drive_share_open_for_subject: fixture("error.share-unavailable.response"),
  })[name]);
  expect(await (await read(request(share()), ctx)).json()).toEqual(receipt);
  expect(await (await list(request("drive-shares?role=grantor&limit=10"))).json()).toEqual(listing);
  expect(await (await revoke(request(share("revoke"), fixture("revoke.request")), ctx)).json()).toEqual(fixture("revoke.response"));
  const denied = await open(request(share("open"), { grantId: input.grantId }), ctx);
  expect(denied.status).toBe(404);
  expect(await denied.json()).toEqual(fixture("error.share-unavailable.response"));
  expect(fakes.rpc.mock.calls.map(([name]) => name)).toEqual([
    "drive_share_read_for_subject",
    "drive_share_list_for_subject",
    "drive_share_revoke_for_subject",
    "drive_share_open_for_subject",
  ]);
});
