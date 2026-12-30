// @vitest-environment node
import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import { createHash } from "node:crypto";
import { once } from "node:events";
import { afterEach, expect, it, vi } from "vitest";
import { TurnRoomRequestSchema } from "@atum/protocol";
vi.mock("server-only", () => ({}));
import { matrixAppTurn } from "../matrix-app-turn";
import { matrixDomainHandler, MatrixAuthorityError, type MatrixAppProxyResource } from "../matrix-authority";

const id = (n: number) => `14000000-0000-4000-8000-${String(n).padStart(12,"0")}`;
const owner = { issuer: "https://mas.example/", subject: "private-mas-user", principal: id(1) };
const approved = { appId: id(2), appVersionId: id(3) };
const input = { invocationId: id(4), text: "@River giải thích 🐬", mentionedUserIds: ["@river:matrix.example"] };
const resource: MatrixAppProxyResource = { kind: "app-proxy", slug: "river", action: "turn" };
const frame = (event: string, data: unknown) => `event: ${event}\ndata: ${JSON.stringify(data)}\n\n`;
const terminal = (text = "River answer", message_id = input.invocationId) => frame("message.complete", { text, message_id });
const cleanups: Array<() => Promise<void>> = [];
afterEach(async () => { await Promise.all(cleanups.splice(0).map(fn => fn())); vi.restoreAllMocks(); });

async function fixture(options: { body?: string; status?: number; headers?: Record<string,string>;
  profile?: string; enabled?: boolean; grant?: Record<string,unknown>; grantDelayMs?: number;
  onRequest?: (req: IncomingMessage, res: ServerResponse) => void } = {}) {
  const received: Array<{ headers: IncomingMessage["headers"]; body: unknown }> = [];
  const server = createServer(async (req, res) => {
    const chunks: Buffer[] = [];
    for await (const chunk of req) chunks.push(Buffer.from(chunk));
    received.push({ headers: req.headers, body: JSON.parse(Buffer.concat(chunks).toString()) });
    if (options.onRequest) { options.onRequest(req, res); return; }
    res.writeHead(options.status ?? 200, { "content-type": "text/event-stream", "atum-protocol-version": "0", ...options.headers });
    res.end(options.body ?? frame("typing", { active: true }) + frame("delta", { text: "River answer" }) + terminal());
  });
  server.listen(0, "127.0.0.1"); await once(server, "listening");
  cleanups.push(() => new Promise(resolve => { server.closeAllConnections(); server.close(() => resolve()); }));
  const address = server.address(); if (!address || typeof address === "string") throw Error("missing address");
  const config = { kind: "remote", baseUrl: new URL(`http://127.0.0.1:${address.port}`), token: "fixture-provider-only",
    ...approved, roomProfile: options.profile ?? "atum.turn-room/1" };
  let consumed = false;
  const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
    if (name === "matrix_resolve_principal") return owner;
    if (name === "matrix_app_provider_mas_binding") return { issuer: owner.issuer, masUser: "MASproxy",
      agentPrincipal: id(6), appId: approved.appId };
    expect(name).toBe("matrix_app_provider_begin");
    expect(args).toEqual({ p_owner: owner.principal, p_app: approved.appId, p_version: approved.appVersionId,
      p_invocation: input.invocationId, p_request_hash: createHash("sha256").update(JSON.stringify([
        "app-text-v1", input.text, input.mentionedUserIds,
      ])).digest("hex") });
    if (consumed) throw new MatrixAuthorityError(403);
    consumed = true;
    if (options.grantDelayMs) await new Promise(resolve => setTimeout(resolve, options.grantDelayMs));
    return { subjectId: "ps_pairwise_fixture", installationId: id(5), linkEpoch: 3,
      validForMs: 119000, ...options.grant };
  });
  const resolve = vi.fn().mockResolvedValue(config);
  const turn = matrixAppTurn(rpc, resolve);
  const handle = matrixDomainHandler({ issuer: owner.issuer, nativeClientId: "native" }, {
    introspect: async () => ({ active: true, client_id: "native", token_type: "access_token", sub: owner.subject,
      scope: "openid", nbf: Date.now()/1000-10, exp: Date.now()/1000+3600 }), session: vi.fn(), agentUser: vi.fn(), userStatus: async () => "active",
  }, rpc, undefined, undefined, { enabled: () => options.enabled ?? true,
    knownAppId: slug => slug === "river" ? approved.appId : null, resolveVersion: async () => approved, turn });
  const send = (body: unknown = input, signal?: AbortSignal, headers = {}) => handle(new Request("https://api.example/turns", {
    method: "POST", headers: { authorization: "Bearer fixture-domain-only", "content-type": "application/json", ...headers },
    body: JSON.stringify(body), ...(signal ? { signal } : {}),
  }), resource);
  return { send, received, rpc, resolve, turn };
}

it("runs MAS-domain HTTP → existing provider HTTP/SSE using only explicit text and pairwise scope", async () => {
  const f = await fixture(); const result = await f.send();
  expect(result.status).toBe(200); expect(await result.json()).toEqual({ text: "River answer" });
  expect(result.headers.get("cache-control")).toBe("no-store");
  expect(f.received).toHaveLength(1);
  const { headers, body } = f.received[0]!;
  expect(headers.authorization).toBe("Bearer fixture-provider-only");
  expect(headers["atum-protocol-version"]).toBe("0");
  expect(TurnRoomRequestSchema.parse(body)).toEqual({ profile: "atum.turn-room/1", turn_id: input.invocationId,
    conversation_id: input.invocationId, subject: { subject_id: "ps_pairwise_fixture", installation_id: id(5),
      link_epoch: 3, locale: "vi", display_name: "Atum user" }, invocation: { kind: "mention", text: input.text }, quote: null,
    context: { channel: "atum", client: "desktop", room: { policy: "addressed_only" }, capabilities: { version: 1, enabled: [] } } });
  expect(JSON.stringify(f.received)).not.toMatch(/private-mas-user|fixture-domain-only|roomId|eventId|history|memory|attachments|@river:matrix.example/);
  expect(f.resolve).toHaveBeenCalledWith("river", undefined, approved.appVersionId);
});

it("makes one request under duplicate delivery, with the loser denied rather than replayed", async () => {
  const f = await fixture();
  expect((await Promise.all([f.send(), f.send()])).map(r => r.status).sort()).toEqual([200,403]);
  expect(f.received).toHaveLength(1);
});

it("accepts the provider's own message ID as the existing protocol requires", async () => {
  const f = await fixture({ body: terminal("Provider response", "provider-owned-message-17") });
  const result = await f.send();
  expect(result.status).toBe(200); expect(await result.json()).toEqual({ text: "Provider response" });
});

it.each([
  { ...input, history: ["private"] }, { ...input, text: "" }, { ...input, text: " " },
  { ...input, text: "x".repeat(20001) }, { ...input, text: "\ud800" }, { text: input.text },
  { ...input, invocationId: "bad" }, { ...input, owner: owner.principal }, { ...input, url: "http://private.test" },
  { ...input, mentionedUserIds: [] }, { ...input, mentionedUserIds: ["bad"] },
  { ...input, mentionedUserIds: Array(101).fill("@river:matrix.example") },
  { ...input, mentionedUserIds: ["@\ud800:example"] },
])("rejects malformed/unapproved body before credential resolution or provider calls (%#)", async body => {
  const f = await fixture(); expect((await f.send(body)).status).toBe(400);
  expect(f.resolve).not.toHaveBeenCalled(); expect(f.received).toEqual([]);
});

it("uses the existing native deduplicated mention binding without forwarding Matrix identities", async () => {
  const f = await fixture();
  expect((await f.send({ ...input, mentionedUserIds: [...input.mentionedUserIds, ...input.mentionedUserIds] })).status).toBe(200);
  expect(JSON.stringify(f.received)).not.toContain(input.mentionedUserIds[0]);
});

it("uses the SQL duration independently of the app server's wall clock", async () => {
  const f = await fixture();
  vi.spyOn(Date, "now").mockReturnValue(1);
  expect(await f.turn(owner, "river", approved, input, new AbortController().signal)).toEqual({ text: "River answer" });
});

it.each(["atum.turn-room/2", "atum.turn-memory/1", "unrecognized"])("never substitutes %s for reviewed addressed-only support", async profile => {
  const f = await fixture({ profile }); expect((await f.send()).status).toBe(403);
  expect(f.rpc.mock.calls.map(([name]) => name)).toEqual(["matrix_resolve_principal", "matrix_app_provider_mas_binding"]); expect(f.received).toEqual([]);
});

it("stops at the disabled gate and rejects browser-origin requests", async () => {
  const f = await fixture({ enabled: false }); expect((await f.send()).status).toBe(503);
  expect((await f.send(input, undefined, { origin: "https://api.example" })).status).toBe(403);
  expect(f.resolve).not.toHaveBeenCalled(); expect(f.received).toEqual([]);
});

it.each([
  { body: frame("delta", { text: "partial" }) }, { body: terminal("different") + terminal() },
  { body: frame("delta", { text: "mismatch" }) + terminal() }, { body: terminal(" ") },
  { body: terminal("x".repeat(16001)) },
  { body: frame("message.complete", { text: "bad", message_id: input.invocationId }).trimEnd() },
  { body: "event: delta\ndata: broken-json\n\n" }, { body: ":" + "x".repeat(270000) },
  { body: frame("progress", { state: "processing", label: "not negotiated" }) },
  { headers: { "content-type": "text/html" } }, { headers: { "atum-protocol-version": "9" } },
  { status: 500 }, { status: 302, headers: { location: "http://127.0.0.1:1/private" } },
])("redacts failed/invalid/oversized provider streams and never retries (%#)", async options => {
  const f = await fixture(options); const result = await f.send();
  expect(result.status).toBe(503); expect(await result.json()).toEqual({ error: "matrix_503" });
  expect((await f.send()).status).toBe(403); expect(f.received).toHaveLength(1);
});

it("never sends after an already-cancelled request or expired SQL grant", async () => {
  const f = await fixture(); expect((await f.send(input, AbortSignal.abort())).status).toBe(503);
  expect(f.rpc.mock.calls.map(([name]) => name)).toEqual(["matrix_resolve_principal"]);
  const expired = await fixture({ grant: { validForMs: 0 } });
  expect((await expired.send()).status).toBe(503); expect(expired.received).toEqual([]);
});

it("subtracts RPC transit time from the SQL duration rather than renewing it", async () => {
  const f = await fixture({ grant: { validForMs: 20 }, grantDelayMs: 30 });
  expect((await f.send()).status).toBe(503); expect(f.received).toEqual([]);
  expect((await f.send()).status).toBe(403);
});

it("propagates cancellation to a live request and does not retry its uncertain outcome", async () => {
  let started!: () => void; const sending = new Promise<void>(resolve => { started = resolve; });
  const f = await fixture({ onRequest: (_req, res) => { res.writeHead(200, { "content-type": "text/event-stream", "atum-protocol-version": "0" });
    res.write(frame("typing", { active: true })); started(); } });
  const controller = new AbortController(); const pending = f.send(input, controller.signal);
  await sending; controller.abort();
  expect((await pending).status).toBe(503); expect((await f.send()).status).toBe(403); expect(f.received).toHaveLength(1);
});
