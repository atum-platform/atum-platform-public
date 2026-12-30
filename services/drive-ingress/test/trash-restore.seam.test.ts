// Trash restore stays on the ordinary authenticated DAV path. This seam proves the ingress
// requires no-replace semantics at that boundary and relays OpenCloud's final status unchanged;
// it deliberately does not claim that a stand-in can prove OpenCloud's native quota semantics.
import assert from "node:assert/strict";
import { createServer, type Server } from "node:http";
import { connect } from "node:net";
import { once } from "node:events";
import test from "node:test";
import { createDriveIngress, type DriveIngressConfig } from "../src/ingress.ts";

const SUBJECT = "01JDRVCMPNXQ7R8S9T0V2W3X4Y";
const SPACE = "1284d238-aa92-42ce-bdc4-0b0000009157$d00d0000-0000-4000-8000-000000000001";

async function listen(server: Server): Promise<string> {
  server.listen(0, "127.0.0.1"); await once(server, "listening");
  const address = server.address(); assert.ok(address && typeof address !== "string");
  return `http://127.0.0.1:${address.port}/`;
}

async function close(server: Server) { server.closeAllConnections(); server.close(); await once(server, "close"); }

function config(origin: string): DriveIngressConfig {
  return { issuer: "https://authority.test/", companionClientId: SUBJECT, introspectionClientId: "reader", introspectionClientSecret: "secret",
    openCloudOrigin: origin, publicOrigin: "https://drive.test/", openCloudTransferOrigin: "http://127.0.0.1:9140/",
    supabaseUrl: "https://platform.test/", authorityToken: "ingress-only", supabaseApiKey: "public-api-key" };
}

function ownDestination(name: string) {
  return `/dav/spaces/${SPACE}/${name}`;
}

async function duplicateOverwrite(origin: string, source: string, destination: string): Promise<string> {
  const url = new URL(origin);
  return await new Promise((resolve, reject) => {
    const socket = connect(Number(url.port), url.hostname);
    let answer = "";
    socket.setEncoding("utf8"); socket.on("data", chunk => { answer += chunk; });
    socket.on("error", reject); socket.on("end", () => resolve(answer));
    socket.end(`MOVE ${source} HTTP/1.1\r\nHost: ${url.host}\r\nAuthorization: Bearer good\r\nDestination: ${destination}\r\nOverwrite: F\r\noverwrite: F\r\nConnection: close\r\n\r\n`);
  });
}

test("own trash restores require exactly Overwrite: F and preserve OpenCloud outcomes", async t => {
  const upstream: Array<{ method: string; path: string; destination: string | undefined; overwrite: string | undefined }> = [];
  const cloud = createServer(async (request, response) => {
    for await (const _ of request) { /* drain */ }
    const destination = request.headers.destination;
    const overwrite = request.headers.overwrite;
    assert.ok(destination === undefined || typeof destination === "string");
    assert.ok(overwrite === undefined || typeof overwrite === "string");
    upstream.push({ method: request.method ?? "", path: request.url ?? "", destination, overwrite });
    const match = /(?:^|-)status-(201|404|409|412|507)$/.exec(new URL(request.url ?? "/", "http://cloud.invalid").pathname);
    const status = Number(match?.[1] ?? 201);
    const body = `<?xml version="1.0"?><d:error xmlns:d="DAV:"><d:status>${status}</d:status></d:error>`;
    response.writeHead(status, { "content-type": "application/xml; charset=utf-8" }); response.end(body);
  });
  const ingress = createDriveIngress(config(await listen(cloud)), {
    introspect: async () => SUBJECT,
    subjectCheck: async () => ({ known: true, kind: "human", state: "active", boundAsAgent: false, mappingState: "active", personalSpaceId: SPACE }),
  });
  const origin = await listen(ingress);
  t.after(async () => { await Promise.all([close(ingress), close(cloud)]); });

  const aliases = [
    `/dav/spaces/trash-bin/${encodeURIComponent(SPACE)}/key`,
    `/remote.php/dav/spaces/trash-bin/${encodeURIComponent(SPACE)}/key`,
    `/dav/trash-bin/${SUBJECT}/key`,
    `/remote.php/dav/trash-bin/${SUBJECT}/key`,
  ];
  const statuses = [201, 404, 409, 412, 507];
  for (const alias of aliases) for (const status of statuses) {
    const source = `${alias}-status-${status}`;
    const response = await fetch(new URL(source, origin), { method: "MOVE", headers: { Authorization: "Bearer good", Destination: ownDestination(`restored-${status}.txt`), oVeRwRiTe: "F" } });
    const body = await response.text();
    assert.equal(response.status, status, `${source} ${response.headers.get("x-atum-drive-denial")}`);
    assert.match(body, new RegExp(`<d:status>${status}</d:status>`), source);
    assert.equal(response.headers.get("cache-control"), "private, no-store, no-transform");
    assert.equal(response.headers.get("x-atum-drive-denial"), null, source);
  }
  assert.equal(upstream.length, aliases.length * statuses.length, "each restore is one upstream request");
  for (const call of upstream) {
    assert.equal(call.method, "MOVE"); assert.equal(call.overwrite, "F");
    assert.ok((call.destination ?? "").startsWith(`https://drive.test/dav/spaces/${SPACE}/restored-`) && call.destination?.endsWith(".txt"),
      "the normalized own-space destination reaches OpenCloud");
  }

  const source = `/dav/spaces/trash-bin/${encodeURIComponent(SPACE)}/key-denied`;
  const denied = async (headers: Record<string, string>) => {
    const response = await fetch(new URL(source, origin), { method: "MOVE", headers: { Authorization: "Bearer good", Destination: ownDestination("denied.txt"), ...headers } });
    assert.equal(response.status, 403); assert.equal(response.headers.get("x-atum-drive-denial"), "restore_overwrite_required");
  };
  await denied({});
  await denied({ Overwrite: "T" });
  await denied({ overwrite: "f" });
  await denied({ Overwrite: "F, T" });

  // Destination authority precedes the overwrite guard, including when F is absent.
  const crossSpace = await fetch(new URL(source, origin), { method: "MOVE", headers: {
    Authorization: "Bearer good", Destination: "/dav/spaces/another-person/victim.txt",
  } });
  assert.equal(crossSpace.status, 403);
  assert.equal(crossSpace.headers.get("x-atum-drive-denial"), "invalid_destination");
  const otherSource = await fetch(new URL("/dav/spaces/trash-bin/another-person/key", origin), {
    method: "MOVE", headers: { Authorization: "Bearer good", Destination: ownDestination("victim.txt") },
  });
  assert.equal(otherSource.status, 403);
  assert.equal(otherSource.headers.get("x-atum-drive-denial"), "not_owner");
  const duplicate = await duplicateOverwrite(origin, source, ownDestination("duplicate.txt"));
  assert.match(duplicate, /^HTTP\/1\.1 403 /m); assert.match(duplicate, /x-atum-drive-denial: restore_overwrite_required/i);
  assert.equal(upstream.length, aliases.length * statuses.length, "missing, permissive, malformed and duplicate headers stop before OpenCloud");

  const live = await fetch(new URL(`/dav/spaces/${encodeURIComponent(SPACE)}/live-source`, origin), {
    method: "MOVE", headers: { Authorization: "Bearer good", Destination: ownDestination("live-target.txt") },
  });
  assert.equal(live.status, 201, "ordinary live MOVE still has its existing behavior");
  const listing = await fetch(new URL(`/dav/spaces/trash-bin/${encodeURIComponent(SPACE)}/`, origin), {
    method: "PROPFIND", headers: { Authorization: "Bearer good", Depth: "1" },
  });
  assert.equal(listing.status, 201, "non-MOVE trash methods are unchanged");
  assert.equal(upstream.at(-2)?.overwrite, undefined, "the live MOVE gains no overwrite requirement");
});
