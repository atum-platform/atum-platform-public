// A small in-memory stand-in for OpenCloud 7.2.5's private surfaces, for broker tests only: the
// CS3 gateway over real HTTP/2 gRPC framing (Authenticate, Stat, ListContainer, CreateContainer,
// InitiateFileDownload, InitiateFileUpload with if_not_exist/if_match) and the data gateway over
// real HTTP. Real-OpenCloud conformance runs in the H2 synthetic realm (S1 build plan §5).
import { randomUUID } from "node:crypto";
import { createServer, type Server } from "node:http";
import { createServer as http2, type Http2Server } from "node:http2";
import { fields, nested, stringField as field, text, type Fields } from "../src/opencloud-private.ts";

/** The service account the company-file storage authenticates as. */
export const SERVICE_ACCOUNT = { id: "company-files-service", secret: "company-files-secret" };
export const SUBJECT = "01JDRVCMPNXQ7R8S9T0V2W3X4Y";
const number = (tag: number, value: number) => {
  const out = [tag << 3]; let rest = value;
  do { out.push((rest % 128) | (rest > 127 ? 128 : 0)); rest = Math.floor(rest / 128); } while (rest);
  return Buffer.from(out);
};
const status = (code: number) => field(1, number(1, code));

export interface FakeNode { id: string; name: string; parent: string | null; type: 1 | 2 | 4; etag: string; content: Buffer; owner: string; /** Epoch seconds, as CS3 reports mtime. */ mtime: number; }
export interface FakeState {
  puts: number; moves: number; deletes: number; mkdirs: number; uploadsInitiated: number; calls: string[];
  /** Write the bytes, then drop the HTTP answer: a lost acknowledgement. */
  loseNextPut: boolean;
  /** Before the next PUT lands, someone else changes the target (a race after the check). */
  raceNextPut: ((node: FakeNode | undefined) => void) | null;
  /** Data-gateway reads so far; the numbered ones answer a newer version (a file edited mid-read). */
  downloads: number; failNextDownload: boolean;
  changeOnDownload: Set<number>;
  /** The provider's clock in epoch milliseconds; tests advance it to age objects. */
  now: number;
}

export async function fakeOpenCloud(options: { storage?: string; space?: string; userId?: string } = {}) {
  const storage = options.storage ?? "storage", space = options.space ?? "personal", userId = options.userId ?? "owner";
  const nodes = new Map<string, FakeNode>();
  const stamp = () => Math.floor(state.now / 1000);
  let version = 0;
  const etag = () => `"v${++version}"`;
  nodes.set(space, { id: space, name: "", parent: null, type: 2, etag: etag(), content: Buffer.alloc(0), owner: userId, mtime: 0 });
  const state: FakeState = { puts: 0, moves: 0, deletes: 0, mkdirs: 0, uploadsInitiated: 0, calls: [], loseNextPut: false, raceNextPut: null, downloads: 0, failNextDownload: false, changeOnDownload: new Set(), now: Date.now() };
  const tickets = new Map<string, { kind: "download" | "upload"; node?: string; parent?: string; leaf?: string; condition?: { ifNotExist?: boolean; ifMatch?: string } }>();

  const children = (id: string) => [...nodes.values()].filter(node => node.parent === id);
  const child = (id: string, name: string) => children(id).find(node => node.name === name);
  const pathOf = (node: FakeNode): string => node.parent === null ? "" : [pathOf(nodes.get(node.parent)!), node.name].filter(Boolean).join("/");
  /** Resolves a CS3 Reference {resource_id, path "./a/b"}: the node, or its would-be parent and leaf. */
  const resolve = (reference: Fields): { node?: FakeNode; parent?: FakeNode; leaf?: string } => {
    const id = nested(reference, 1);
    let current = nodes.get(text(id, 2));
    if (!current || text(id, 1) !== storage) return {};
    const path = reference.get(2) ? text(reference, 2) : ".";
    if (path === ".") return { node: current };
    if (!path.startsWith("./")) return {};
    const segments = path.slice(2).split("/");
    for (let index = 0; index < segments.length; index++) {
      const segment = segments[index]!;
      if (!segment || segment === "." || segment === "..") return {};
      const next: FakeNode | undefined = child(current!.id, segment);
      if (!next) return index === segments.length - 1 && current!.type === 2 ? { parent: current!, leaf: segment } : {};
      current = next;
    }
    return { node: current! };
  };
  const info = (node: FakeNode) => Buffer.concat([number(2, node.type),
    field(3, Buffer.concat([field(1, storage), field(2, node.id), field(3, space)])), field(5, node.etag), field(7, number(1, node.mtime)),
    ...(node.content.length ? [number(10, node.content.length)] : []), field(8, pathOf(node) ? `./${pathOf(node)}` : "."),
    field(11, Buffer.concat([field(1, "realm"), field(2, node.owner)])), ...(node.name ? [field(16, node.name)] : [])]);

  let dataOrigin = "";
  const data: Server = createServer(async (request, response) => {
    const ticket = tickets.get(String(request.headers["x-reva-transfer"] ?? ""));
    if (request.headers["x-access-token"] !== "private-machine-token" || !ticket) { response.writeHead(403); response.end(); return; }
    if (request.method === "GET" && ticket.kind === "download") {
      if (state.failNextDownload) { state.failNextDownload = false; response.destroy(); return; }
      const node = nodes.get(ticket.node!);
      if (!node) { response.writeHead(404); response.end(); return; }
      if (state.changeOnDownload.has(++state.downloads)) { node.content = Buffer.from(node.content.toString("utf8").toUpperCase() + "!"); node.etag = etag(); }
      const body = node.content;
      response.writeHead(200, { "content-length": body.length }); response.end(body); return;
    }
    if (request.method === "PUT" && ticket.kind === "upload") {
      const chunks: Buffer[] = []; for await (const chunk of request) chunks.push(Buffer.from(chunk));
      tickets.delete(String(request.headers["x-reva-transfer"]));
      const parent = nodes.get(ticket.parent!);
      let existing = parent ? child(parent.id, ticket.leaf!) : undefined;
      if (state.raceNextPut) { const race = state.raceNextPut; state.raceNextPut = null; race(existing); existing = parent ? child(parent.id, ticket.leaf!) : undefined; }
      if (!parent || (ticket.condition?.ifNotExist && existing) || (ticket.condition?.ifMatch !== undefined && existing?.etag !== ticket.condition.ifMatch)) {
        response.writeHead(412); response.end(); return;
      }
      state.puts++;
      if (existing) { existing.content = Buffer.concat(chunks); existing.etag = etag(); existing.mtime = stamp(); }
      else { const id = randomUUID(); nodes.set(id, { id, name: ticket.leaf!, parent: parent.id, type: 1, etag: etag(), content: Buffer.concat(chunks), owner: userId, mtime: stamp() }); }
      if (state.loseNextPut) { state.loseNextPut = false; response.destroy(); return; }
      response.writeHead(200); response.end(); return;
    }
    response.writeHead(405); response.end();
  });
  await new Promise<void>(resolve => data.listen(0, "127.0.0.1", resolve));
  dataOrigin = `http://127.0.0.1:${(data.address() as { port: number }).port}/`;

  const cs3: Http2Server = http2();
  cs3.on("stream", (stream, headers) => {
    const method = String(headers[":path"]).split("/").pop()!;
    state.calls.push(method);
    const input: Buffer[] = [];
    stream.on("data", chunk => input.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)));
    stream.on("end", () => {
      const body = fields(Buffer.concat(input).subarray(5));
      let result: Buffer;
      if (method === "Authenticate" && text(body, 2) === "serviceaccounts") {
        const user = Buffer.concat([field(1, Buffer.concat([field(1, "realm"), field(2, SERVICE_ACCOUNT.id), number(3, 3)])), field(2, SUBJECT)]);
        result = text(body, 3) === SERVICE_ACCOUNT.id && text(body, 4) === SERVICE_ACCOUNT.secret
          ? Buffer.concat([status(1), field(3, "private-machine-token"), field(4, user)]) : status(8);
      } else if (method === "Authenticate") {
        const user = Buffer.concat([field(1, Buffer.concat([field(1, "realm"), field(2, text(body, 3).replace(/^userid:/, "")), number(3, 1)])), field(2, SUBJECT)]);
        result = text(body, 3) === `userid:${userId}` && text(body, 4) === "private-machine-key"
          ? Buffer.concat([status(1), field(3, "private-machine-token"), field(4, user)]) : status(8);
      } else if (headers["x-access-token"] !== "private-machine-token") result = status(9);
      else {
        const target = resolve(nested(body, 2));
        if (method === "Stat") result = target.node ? Buffer.concat([status(1), field(3, info(target.node))]) : status(6);
        else if (method === "ListContainer") result = target.node?.type === 2
          ? Buffer.concat([status(1), ...children(target.node.id).map(node => field(3, info(node)))]) : status(6);
        else if (method === "CreateContainer") {
          if (target.node) result = status(7);
          else if (!target.parent) result = status(6);
          else {
            state.mkdirs++;
            const id = randomUUID();
            nodes.set(id, { id, name: target.leaf!, parent: target.parent.id, type: 2, etag: etag(), content: Buffer.alloc(0), owner: userId, mtime: stamp() });
            result = status(1);
          }
        } else if (method === "InitiateFileDownload") {
          if (!target.node || target.node.type !== 1) result = status(6);
          else {
            const ticket = randomUUID(); tickets.set(ticket, { kind: "download", node: target.node.id });
            result = Buffer.concat([status(1), field(3, Buffer.concat([field(2, "simple"), field(3, dataOrigin + "data/x"), field(4, "wrong")])),
              field(3, Buffer.concat([field(2, "spaces"), field(3, dataOrigin + "data/" + ticket), field(4, ticket)]))]);
          }
        } else if (method === "InitiateFileUpload") {
          state.uploadsInitiated++;
          const ifNotExist = body.get(3) === 1, ifMatch = body.get(4) ? text(body, 4) : undefined;
          const existing = target.node;
          const parent = existing ? nodes.get(existing.parent!) : target.parent;
          if (!parent || (existing && existing.type !== 1)) result = status(6);
          else if ((ifNotExist && existing) || (ifMatch !== undefined && existing?.etag !== ifMatch)) result = status(12);
          else {
            const ticket = randomUUID();
            tickets.set(ticket, { kind: "upload", parent: parent.id, leaf: existing?.name ?? target.leaf!, condition: { ...(ifNotExist ? { ifNotExist } : {}), ...(ifMatch !== undefined ? { ifMatch } : {}) } });
            const protocol = (name: string) => field(3, Buffer.concat([field(2, name), field(3, dataOrigin + "data/" + ticket), field(5, ticket)]));
            result = Buffer.concat([status(1), protocol("tus"), protocol("simple")]);
          }
        } else if (method === "Move") {
          const destination = resolve(nested(body, 3));
          if (!target.node) result = status(6);
          else if (destination.node) result = status(7);
          else if (!destination.parent) result = status(6);
          else {
            state.moves++;
            target.node.parent = destination.parent.id; target.node.name = destination.leaf!; target.node.mtime = stamp();
            result = status(1);
          }
        } else if (method === "Delete") {
          if (!target.node || target.node.parent === null) result = status(6);
          else {
            state.deletes++;
            const drop = (id: string) => { for (const item of children(id)) drop(item.id); nodes.delete(id); };
            drop(target.node.id);
            result = status(1);
          }
        } else result = status(14);
      }
      const frame = Buffer.alloc(5); frame.writeUInt32BE(result.length, 1);
      stream.respond({ ":status": 200, "content-type": "application/grpc" }, { waitForTrailers: true });
      stream.on("wantTrailers", () => stream.sendTrailers({ "grpc-status": "0" }));
      stream.end(Buffer.concat([frame, result]));
    });
  });
  await new Promise<void>(resolve => cs3.listen(0, "127.0.0.1", resolve));
  const gatewayUrl = `http://127.0.0.1:${(cs3.address() as { port: number }).port}`;

  /** Test setup: write a file (or folder) at a path under the space root, making parents. */
  const put = (path: string, content?: string | Buffer, type: 1 | 2 | 4 = content === undefined ? 2 : 1): FakeNode => {
    let parent = nodes.get(space)!;
    const segments = path.split("/");
    for (const [index, segment] of segments.entries()) {
      const last = index === segments.length - 1;
      let next = child(parent.id, segment);
      if (!next) {
        const id = randomUUID();
        next = { id, name: segment, parent: parent.id, type: last ? type : 2, etag: etag(), content: Buffer.alloc(0), owner: userId, mtime: stamp() };
        nodes.set(id, next);
      }
      if (last && content !== undefined) { next.content = Buffer.from(content); next.etag = etag(); next.mtime = stamp(); }
      parent = next;
    }
    return parent;
  };
  const at = (path: string): FakeNode | undefined => {
    let current: FakeNode | undefined = nodes.get(space);
    for (const segment of path.split("/")) { current = current && child(current.id, segment); }
    return current;
  };
  const remove = (path: string) => {
    const node = at(path);
    const drop = (id: string) => { for (const item of children(id)) drop(item.id); nodes.delete(id); };
    if (node) drop(node.id);
  };
  const config = { gatewayUrl, dataOrigin, serviceAccountId: "unused", serviceAccountSecret: "unused", machineAuthKey: "private-machine-key" };
  const close = async () => {
    await new Promise<void>(resolve => cs3.close(() => resolve()));
    await new Promise<void>(resolve => data.close(() => resolve()));
  };
  return { config, state, put, at, remove, nodes, storage, space, userId, close,
    resource: (node: FakeNode) => ({ storage, space, opaque: node.id }), bump: (path: string, content: string) => put(path, content) };
}
