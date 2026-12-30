import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { createServer, type Server } from "node:http";
import test from "node:test";
import { driveShareBroker } from "../src/drive-share-broker.ts";
import { createDriveIngress, type DriveIngressConfig } from "../src/ingress.ts";

const grantId = "91000000-0000-4000-8000-000000000001";
const token = "B".repeat(43);
const bearer = "recipient-native-bearer";
const hash = (value: string) => createHash("sha256").update(value).digest("hex");
const resource = { storage: "storage", space: "space", opaque: "00000000-0000-4000-8000-000000000010" };
const storageScope = { userId: "test-owner", username: "01JDRVCMPNXQ7R8S9T0V2W3X4Y", resource };
const authority = { schemaVersion: 1, operation: "read", grantId, revision: 2, resource, name: "name.txt", storageScope };
const config = { supabaseUrl: "https://db.example/", supabaseApiKey: "api-key", authorityToken: "ingress-token",
  metadataKey: "M".repeat(43), io: { gatewayUrl: "http://127.0.0.1/", dataOrigin: "http://127.0.0.1/",
    serviceAccountId: "", serviceAccountSecret: "", machineAuthKey: "machine-key" } };
const path = `/atum/drive-shares/${grantId}/content`;
const headers = { authorization: `Bearer ${bearer}`, "Atum-Drive-Share-Grant": token };

async function serve(server: Server, work: (origin: string) => Promise<void>) {
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  assert.ok(address && typeof address === "object");
  try { await work(`http://127.0.0.1:${address.port}`); }
  finally { await new Promise<void>(resolve => server.close(() => resolve())); }
}

test("B reads exact bytes, C cannot use B's grant, and a revoke stops the next range", async () => {
  let revoked = false;
  let downloads = 0;
  let independentProviderReads = 0;
  let providerAclWrites = 0;
  const bytes = Buffer.from("live file");
  const requestImpl = (async (url: URL, init?: RequestInit) => {
    assert.equal(url.toString(), "https://db.example/rest/v1/rpc/drive_share_ingress_storage");
    const body = JSON.parse(String(init?.body));
    assert.equal(body.p_token_digest, hash(token));
    assert.equal(body.p_grant, grantId);
    if (body.p_session_digest !== hash(bearer))
      return Response.json({ error: "matrix_403", reason: "stream_grant_expired" });
    return Response.json(revoked ? { error: "matrix_403", reason: "share_revoked" } : authority);
  }) as typeof fetch;
  const read = async (_config: unknown, target: typeof storageScope) => {
    assert.deepEqual(target, storageScope);
    return {
      stat: async () => ({ name: "live.txt", size: bytes.length, etag: '"v2"' }),
      download: async (range: string | undefined, _signal: AbortSignal, recheck: () => Promise<void>) => {
        await recheck();
        assert.equal(range, "bytes=0-3");
        downloads++;
        return new Response(bytes.subarray(0, 4), { status: 206, headers: {
          "content-range": `bytes 0-3/${bytes.length}`, "content-length": "4", etag: "private-provider-tag",
        } });
      },
    };
  };
  const broker = driveShareBroker(config, requestImpl, read);
  const server = createServer((req, res) => {
    if (req.url !== "/independent") return void broker(req, res);
    if (req.method !== "GET") { providerAclWrites++; res.writeHead(405).end(); return; }
    independentProviderReads++;
    res.end(bytes);
  });
  await serve(server, async origin => {
    assert.equal(await (await fetch(origin + "/independent")).text(), "live file");
    const good = await fetch(origin + path, { headers: { ...headers, range: "bytes=0-3" } });
    assert.equal(good.status, 206);
    assert.equal(good.headers.get("content-range"), `bytes 0-3/${bytes.length}`);
    assert.equal(good.headers.get("etag"), null);
    assert.equal(good.headers.get("cache-control"), "no-store");
    assert.equal(await good.text(), "live");
    const copied = await fetch(origin + path, { headers: { ...headers, authorization: "Bearer another-person" } });
    assert.equal(copied.status, 403);
    const noSession = await fetch(origin + path, { headers: { "Atum-Drive-Share-Grant": token } });
    assert.equal(noSession.status, 403);
    revoked = true;
    const later = await fetch(origin + path, { headers: { ...headers, range: "bytes=4-7" } });
    assert.equal(later.status, 403);
    assert.equal((await later.json()).reason, "share_revoked");
    assert.equal(downloads, 1);
    assert.equal(await (await fetch(origin + "/independent")).text(), "live file");
  });
  assert.equal(independentProviderReads, 2);
  assert.equal(providerAclWrites, 0);
});

test("late revocation after storage opens sends an error before any range bytes", async () => {
  let revoked = false;
  const requestImpl = (async () => Response.json(revoked ? { error: "matrix_403", reason: "share_revoked" } : authority)) as typeof fetch;
  const broker = driveShareBroker(config, requestImpl, async () => ({
    stat: async () => ({ name: "file.txt", size: 4, etag: '"1"' }),
    download: async () => {
      revoked = true;
      return new Response("file", { headers: { "content-length": "4" } });
    },
  }));
  await serve(createServer(broker), async origin => {
    const response = await fetch(origin + path, { headers });
    assert.equal(response.status, 403);
    assert.equal((await response.json()).reason, "share_revoked");
  });
});

test("private stat requires the Shell key and returns only bounded display metadata", async () => {
  let reads = 0;
  const broker = driveShareBroker(config, fetch, async () => {
    reads++;
    return { stat: async () => ({ name: "live.txt", size: 9, contentType: "text/plain", etag: "private" }),
      download: async () => { throw Error("unreachable"); } };
  });
  await serve(createServer(broker), async origin => {
    const stat = (authorization: string) => fetch(origin + "/atum/drive-shares/internal/stat", { method: "POST",
      headers: { authorization }, body: JSON.stringify(storageScope) });
    assert.equal((await stat(headers.authorization)).status, 403);
    assert.equal(reads, 0);
    const response = await stat(`Bearer ${config.metadataKey}`);
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), { name: "live.txt", size: 9, contentType: "text/plain" });
    assert.equal(reads, 1);
  });
});

test("ingress reserves this family and fails closed when the broker is absent", async () => {
  const server = createDriveIngress({ ...config } as unknown as DriveIngressConfig, {
    introspect: async () => { throw Error("unexpected human Drive introspection"); },
  });
  await serve(server, async origin => {
    const response = await fetch(origin + path, { headers });
    assert.equal(response.status, 503);
    assert.equal((await response.json()).reason, "provider_unavailable");
  });
});
