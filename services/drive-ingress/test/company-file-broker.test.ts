import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { createServer } from "node:http";
import test from "node:test";

import { companyFileBroker, type CompanyFileBrokerConfig } from "../src/company-file-broker.ts";
import type { companyFileStorage } from "../src/company-file-storage.ts";

const FILE = "71000000-0000-4000-8000-00000000f002";
const COMPANY = "71000000-0000-4000-8000-000000000004";
const CHANNEL = "71000000-0000-4000-8000-000000000003";
const TOKEN = "A".repeat(43);
const BYTES = Buffer.from("company file");
const SHA = createHash("sha256").update(BYTES).digest("hex");
const RESOURCE = { storage: "storage-users-1", space: "space", opaque: "file" };

const config: CompanyFileBrokerConfig = {
  supabaseUrl: "https://platform.test/",
  supabaseApiKey: "anon",
  authorityToken: "ingress",
  storage: { gatewayUrl: "http://127.0.0.1:9142/", dataOrigin: "http://127.0.0.1:9140/",
    serviceAccountId: "service", serviceAccountSecret: "secret" },
};

function allowed(operation: "upload" | "download") {
  return {
    schemaVersion: 1, operation, fileId: FILE, revision: 1, companyId: COMPANY, channelId: CHANNEL,
    roomId: "!general:matrix.test", spaceId: "storage-users-1$space",
    rootResource: { storage: "storage-users-1", space: "space", opaque: "space" },
    targetPath: `Attachments/${CHANNEL}/${FILE}`, name: "brief.txt", contentType: "text/plain",
    size: BYTES.length, sha256: SHA,
    resource: operation === "download" ? RESOURCE : null,
    etag: operation === "download" ? '"v1"' : null,
  };
}

async function serve(handler: ReturnType<typeof companyFileBroker>, work: (origin: string) => Promise<void>) {
  const server = createServer(handler);
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  assert.ok(address && typeof address === "object");
  try { await work(`http://127.0.0.1:${address.port}`); }
  finally { await new Promise<void>((resolve, reject) => server.close(error => error ? reject(error) : resolve())); }
}

test("upload checks the digest, writes one exact path and settles observed bytes", async () => {
  const calls: Array<{ name: string; body: any }> = [];
  const request = (async (input: URL | RequestInfo, init?: RequestInit) => {
    const name = new URL(String(input)).pathname.split("/").at(-1)!;
    const body = JSON.parse(String(init?.body));
    calls.push({ name, body });
    return new Response(JSON.stringify(name.endsWith("check") ? allowed("upload") : {
      schemaVersion: 1, state: "ready",
    }), { status: 200, headers: { "content-type": "application/json" } });
  }) as typeof fetch;
  const storageCalls: unknown[] = [];
  const storageFactory = (async () => ({
    upload: async (...args: unknown[]) => { storageCalls.push(args); return { state: "ready" as const, resource: RESOURCE, etag: '"v1"' }; },
    download: async () => BYTES,
  })) as unknown as typeof companyFileStorage;
  await serve(companyFileBroker(config, request, storageFactory), async origin => {
    const response = await fetch(`${origin}/atum/company-files/${FILE}`, {
      method: "PUT", headers: { authorization: `Bearer ${TOKEN}`, "content-type": "application/octet-stream" }, body: BYTES,
    });
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), { state: "ready" });
  });
  assert.equal(calls.length, 2);
  assert.equal(calls[0]!.name, "company_drive_file_ingress_check");
  assert.equal(calls[0]!.body.p_token_digest, createHash("sha256").update(TOKEN).digest("hex"));
  assert.equal(JSON.stringify(calls).includes(TOKEN), false);
  assert.deepEqual(storageCalls[0], ["storage-users-1$space", `Attachments/${CHANNEL}/${FILE}`, BYTES, SHA]);
  assert.deepEqual(calls[1]!.body, {
    p_token_digest: calls[0]!.body.p_token_digest, p_file: FILE, p_result: "ready",
    p_resource: RESOURCE, p_etag: '"v1"', p_observed_size: BYTES.length,
    p_observed_content_type: "text/plain", p_observed_sha256: SHA,
  });
});

test("download rechecks authority and returns only the pinned bytes", async () => {
  const request = (async () => new Response(JSON.stringify(allowed("download")), {
    status: 200, headers: { "content-type": "application/json" },
  })) as typeof fetch;
  const storageFactory = (async () => ({
    upload: async () => ({ state: "unknown" as const }),
    download: async (...args: unknown[]) => {
      assert.deepEqual(args, ["storage-users-1$space", RESOURCE, '"v1"', BYTES.length, SHA]);
      return BYTES;
    },
  })) as unknown as typeof companyFileStorage;
  await serve(companyFileBroker(config, request, storageFactory), async origin => {
    const response = await fetch(`${origin}/atum/company-files/${FILE}/revisions/1`, {
      headers: { authorization: `Bearer ${TOKEN}` },
    });
    assert.equal(response.status, 200);
    assert.equal(response.headers.get("cache-control"), "private, no-store");
    assert.equal(response.headers.get("x-atum-company-file-sha256"), SHA);
    assert.deepEqual(Buffer.from(await response.arrayBuffer()), BYTES);
  });
});

test("revoked, malformed and wrong-purpose grants never reach storage", async () => {
  let storage = 0;
  const denied = (async () => new Response('{"message":"matrix_denied"}', { status: 403 })) as typeof fetch;
  const storageFactory = (async () => { storage += 1; throw Error("unreachable"); }) as unknown as typeof companyFileStorage;
  await serve(companyFileBroker(config, denied, storageFactory), async origin => {
    for (const [url, init] of [
      [`${origin}/atum/company-files/${FILE}/revisions/1`, { headers: { authorization: `Bearer ${TOKEN}` } }],
      [`${origin}/atum/company-files/${FILE}`, { method: "PUT", headers: { authorization: "Bearer bad", "content-type": "application/octet-stream" }, body: BYTES }],
      [`${origin}/atum/company-files/${FILE}`, { method: "PUT", headers: { authorization: `Bearer ${TOKEN}`, "content-type": "text/plain" }, body: BYTES }],
    ] as Array<[string, RequestInit]>) {
      const response = await fetch(url, init);
      assert.equal(response.status, 403);
      assert.equal(response.headers.get("cache-control"), "private, no-store");
      assert.deepEqual(await response.json(), {
        schemaVersion: 1, status: 403, headers: { cacheControl: "no-store" },
        body: { errcode: "matrix_denied", reason: "denied" },
      });
    }
  });
  assert.equal(storage, 0);
});

test("provider version drift uses the frozen conflict envelope without leaking provider detail", async () => {
  const request = (async () => new Response(JSON.stringify(allowed("download")), {
    status: 200, headers: { "content-type": "application/json" },
  })) as typeof fetch;
  const storageFactory = (async () => ({
    upload: async () => ({ state: "unknown" as const }),
    download: async () => { throw Error("company_file_version_changed"); },
  })) as unknown as typeof companyFileStorage;
  await serve(companyFileBroker(config, request, storageFactory), async origin => {
    const response = await fetch(`${origin}/atum/company-files/${FILE}/revisions/1`, {
      headers: { authorization: `Bearer ${TOKEN}` },
    });
    assert.equal(response.status, 409);
    assert.deepEqual(await response.json(), {
      schemaVersion: 1, status: 409, headers: { cacheControl: "no-store" },
      body: { errcode: "matrix_conflict", reason: "version_conflict" },
    });
  });
});

test("upload create conflict returns the frozen version-conflict envelope without settling unknown", async () => {
  let rpcCalls = 0;
  const request = (async () => {
    rpcCalls += 1;
    return new Response(JSON.stringify(allowed("upload")), {
      status: 200, headers: { "content-type": "application/json" },
    });
  }) as typeof fetch;
  const storageFactory = (async () => ({
    upload: async () => ({ state: "conflict" as const }),
    download: async () => BYTES,
  })) as unknown as typeof companyFileStorage;
  await serve(companyFileBroker(config, request, storageFactory), async origin => {
    const response = await fetch(`${origin}/atum/company-files/${FILE}`, {
      method: "PUT", headers: { authorization: `Bearer ${TOKEN}`, "content-type": "application/octet-stream" }, body: BYTES,
    });
    assert.equal(response.status, 409);
    assert.deepEqual(await response.json(), {
      schemaVersion: 1, status: 409, headers: { cacheControl: "no-store" },
      body: { errcode: "matrix_conflict", reason: "version_conflict" },
    });
  });
  assert.equal(rpcCalls, 1, "provider conflict must not settle as unknown");
});

// ---- Team Space files 1.2 (0279 `_v12`): channel and conversation targets, opaque session/grant bearers ----

const SESSION = "71000000-0000-4000-8000-0000000005e5";
const GRANT = "71000000-0000-4000-8000-0000000006a7";
const TARGET = "71000000-0000-4000-8000-0000000000c1";
const v2config: CompanyFileBrokerConfig = { ...config, ingress: { apiKey: "anon", authorityToken: "ingress-role-jwt" } };

function allowedV2(operation: "upload" | "download", kind: "channel" | "conversation" = "channel") {
  const common = { schemaVersion: 2, fileId: FILE, spaceId: "storage-users-1$space",
    rootResource: { storage: "storage-users-1", space: "space", opaque: "space" },
    name: "brief.txt", contentType: "text/plain", size: BYTES.length, sha256: SHA };
  return operation === "upload"
    ? { ...common, uploadSessionId: SESSION, companyId: COMPANY, audienceKind: kind, audienceTarget: TARGET,
      targetPath: `Attachments/v2/${kind}/${TARGET}/${FILE}` }
    : { ...common, resource: RESOURCE, etag: '"v1"' };
}

for (const kind of ["channel", "conversation"] as const) {
  test(`v2 upload to a ${kind} target checks the session, writes the target path and settles uploaded`, async () => {
    const calls: Array<{ name: string; body: any; headers: Headers }> = [];
    const request = (async (input: URL | RequestInfo, init?: RequestInit) => {
      const name = new URL(String(input)).pathname.split("/").at(-1)!;
      calls.push({ name, body: JSON.parse(String(init?.body)), headers: new Headers(init?.headers) });
      return new Response(JSON.stringify(name.includes("check") ? allowedV2("upload", kind) : true),
        { status: 200, headers: { "content-type": "application/json" } });
    }) as typeof fetch;
    const storageCalls: unknown[] = [];
    const storageFactory = (async () => ({
      upload: async (...args: unknown[]) => { storageCalls.push(args); return { state: "ready" as const, resource: RESOURCE, etag: '"v1"' }; },
      download: async () => BYTES,
    })) as unknown as typeof companyFileStorage;
    await serve(companyFileBroker(v2config, request, storageFactory), async origin => {
      const response = await fetch(`${origin}/atum/company-files/v2/${FILE}`, {
        method: "PUT", headers: { authorization: `Bearer ${SESSION}`, "content-type": "application/octet-stream" }, body: BYTES,
      });
      assert.equal(response.status, 200);
      assert.deepEqual(await response.json(), { schemaVersion: 2, state: "uploaded" });
    });
    assert.deepEqual(calls.map(call => call.name), ["company_drive_file_ingress_check_v12", "company_drive_file_ingress_settle_v12"]);
    assert.deepEqual(calls[0]!.body, { p_upload_session: SESSION, p_file: FILE });
    assert.equal(calls[0]!.headers.get("authorization"), "Bearer ingress-role-jwt");
    assert.equal(calls[0]!.headers.get("apikey"), "anon");
    assert.deepEqual(storageCalls[0], ["storage-users-1$space", `Attachments/v2/${kind}/${TARGET}/${FILE}`, BYTES, SHA,
      `Attachments/v2/.staging/${FILE}/${SESSION}`]);
    assert.deepEqual(calls[1]!.body, {
      p_upload_session: SESSION, p_file: FILE, p_result: "uploaded", p_resource: RESOURCE, p_etag: '"v1"',
      p_observed_size: BYTES.length, p_observed_content_type: "text/plain", p_observed_sha256: SHA,
    });
  });
}

test("v2 download rechecks the grant and returns only the pinned bytes", async () => {
  const calls: Array<{ name: string; body: any }> = [];
  const request = (async (input: URL | RequestInfo, init?: RequestInit) => {
    calls.push({ name: new URL(String(input)).pathname.split("/").at(-1)!, body: JSON.parse(String(init?.body)) });
    return new Response(JSON.stringify(allowedV2("download")), { status: 200, headers: { "content-type": "application/json" } });
  }) as typeof fetch;
  const storageFactory = (async () => ({
    upload: async () => ({ state: "unknown" as const }),
    download: async (...args: unknown[]) => {
      assert.deepEqual(args, ["storage-users-1$space", RESOURCE, '"v1"', BYTES.length, SHA]);
      return BYTES;
    },
  })) as unknown as typeof companyFileStorage;
  await serve(companyFileBroker(v2config, request, storageFactory), async origin => {
    const response = await fetch(`${origin}/atum/company-files/v2/${FILE}/revisions/1`, {
      headers: { authorization: `Bearer ${GRANT}` },
    });
    assert.equal(response.status, 200);
    assert.equal(response.headers.get("cache-control"), "private, no-store");
    assert.equal(response.headers.get("x-atum-company-file-sha256"), SHA);
    assert.deepEqual(Buffer.from(await response.arrayBuffer()), BYTES);
  });
  assert.deepEqual(calls, [{ name: "company_drive_file_download_check_v12", body: { p_grant: GRANT, p_file: FILE } }]);
});

test("v2 refusals use the closed 1.2 reasons and never reach storage", async () => {
  let storage = 0;
  const storageFactory = (async () => { storage += 1; throw Error("unreachable"); }) as unknown as typeof companyFileStorage;
  const cases: Array<[number, string, number, string, string]> = [
    [403, "audience_revoked", 403, "matrix_denied", "audience_revoked"],
    [409, "target_mismatch", 409, "matrix_conflict", "target_mismatch"],
    [409, "audience_generation_stale", 409, "matrix_conflict", "audience_generation_stale"],
    [400, "matrix_denied", 403, "matrix_denied", "denied"],
    [503, "matrix_unavailable", 503, "matrix_unavailable", "provider_unavailable"],
  ];
  for (const [upstream, message, status, errcode, reason] of cases) {
    const request = (async () => new Response(JSON.stringify({ message }), { status: upstream })) as typeof fetch;
    await serve(companyFileBroker(v2config, request, storageFactory), async origin => {
      const response = await fetch(`${origin}/atum/company-files/v2/${FILE}/revisions/1`, { headers: { authorization: `Bearer ${GRANT}` } });
      assert.equal(response.status, status);
      assert.equal(response.headers.get("cache-control"), "private, no-store");
      assert.deepEqual(await response.json(), { schemaVersion: 2, status, headers: { cacheControl: "no-store" }, body: { errcode, reason } });
    });
  }
  assert.equal(storage, 0);
});

test("v2 rejects legacy tokens, forged headers, wrong methods and a missing ingress credential before SQL or storage", async () => {
  let calls = 0;
  const request = (async () => { calls += 1; return new Response("{}"); }) as typeof fetch;
  const storageFactory = (async () => { calls += 1; throw Error("unreachable"); }) as unknown as typeof companyFileStorage;
  await serve(companyFileBroker(v2config, request, storageFactory), async origin => {
    for (const [url, init] of [
      [`${origin}/atum/company-files/v2/${FILE}/revisions/1`, { headers: { authorization: `Bearer ${TOKEN}` } }],
      [`${origin}/atum/company-files/v2/${FILE}/revisions/1`, { headers: { authorization: `Bearer ${GRANT}`, cookie: "forged=1" } }],
      [`${origin}/atum/company-files/v2/${FILE}`, { method: "PUT", headers: { authorization: `Bearer ${SESSION}`, "content-type": "text/plain" }, body: BYTES }],
      [`${origin}/atum/company-files/v2/${FILE}`, { method: "GET", headers: { authorization: `Bearer ${SESSION}` } }],
    ] as Array<[string, RequestInit]>) {
      const response = await fetch(url, init);
      assert.equal(response.status, 403);
      assert.equal((await response.json() as any).schemaVersion, 2);
    }
  });
  assert.equal(calls, 0);
  await serve(companyFileBroker(config, request, storageFactory), async origin => {
    const response = await fetch(`${origin}/atum/company-files/v2/${FILE}/revisions/1`, { headers: { authorization: `Bearer ${GRANT}` } });
    assert.equal(response.status, 503, "without the ingress credential every v2 route is unavailable");
  });
  assert.equal(calls, 0);
});

test("v2 refuses an authority answer whose path is not the file's own target path", async () => {
  const request = (async () => new Response(JSON.stringify({ ...allowedV2("upload"), targetPath: `Attachments/v2/channel/${TARGET}/${COMPANY}` }),
    { status: 200, headers: { "content-type": "application/json" } })) as typeof fetch;
  let storage = 0;
  const storageFactory = (async () => { storage += 1; throw Error("unreachable"); }) as unknown as typeof companyFileStorage;
  await serve(companyFileBroker(v2config, request, storageFactory), async origin => {
    const response = await fetch(`${origin}/atum/company-files/v2/${FILE}`, {
      method: "PUT", headers: { authorization: `Bearer ${SESSION}`, "content-type": "application/octet-stream" }, body: BYTES,
    });
    assert.equal(response.status, 503);
  });
  assert.equal(storage, 0);
});

test("v2 provider conflict and uncertain writes do not settle", async () => {
  for (const [state, status, reason] of [["conflict", 409, "version_conflict"], ["unknown", 503, "provider_unavailable"]] as const) {
    let rpcCalls = 0;
    const request = (async () => { rpcCalls += 1; return new Response(JSON.stringify(allowedV2("upload")), { status: 200 }); }) as typeof fetch;
    const storageFactory = (async () => ({ upload: async () => ({ state }), download: async () => BYTES })) as unknown as typeof companyFileStorage;
    await serve(companyFileBroker(v2config, request, storageFactory), async origin => {
      const response = await fetch(`${origin}/atum/company-files/v2/${FILE}`, {
        method: "PUT", headers: { authorization: `Bearer ${SESSION}`, "content-type": "application/octet-stream" }, body: BYTES,
      });
      assert.equal(response.status, status);
      assert.equal(((await response.json()) as any).body.reason, reason);
    });
    assert.equal(rpcCalls, 1, `${state} must not call the settle function`);
  }
});

test("legacy routes keep the legacy authority credential and function, not the v12 ingress role", async () => {
  const seen: string[] = [];
  const request = (async (input: URL | RequestInfo, init?: RequestInit) => {
    seen.push(`${new URL(String(input)).pathname.split("/").at(-1)} ${new Headers(init?.headers).get("authorization")}`);
    return new Response(JSON.stringify(allowed("download")), { status: 200, headers: { "content-type": "application/json" } });
  }) as typeof fetch;
  const storageFactory = (async () => ({ upload: async () => ({ state: "unknown" as const }), download: async () => BYTES })) as unknown as typeof companyFileStorage;
  await serve(companyFileBroker(v2config, request, storageFactory), async origin => {
    const response = await fetch(`${origin}/atum/company-files/${FILE}/revisions/1`, { headers: { authorization: `Bearer ${TOKEN}` } });
    assert.equal(response.status, 200);
  });
  assert.deepEqual(seen, ["company_drive_file_ingress_check Bearer ingress"]);
});

test("file search indexes a settled upload and leaves downloads read-only", async () => {
  const calls: Array<{ name: string; body: unknown }> = [];
  const request = (async (input: URL | RequestInfo, init?: RequestInit) => {
    const name = new URL(String(input)).pathname.split("/").at(-1)!;
    calls.push({ name, body: JSON.parse(String(init?.body)) });
    if (name === "company_drive_file_ingress_check_v12") return Response.json(allowedV2("upload"));
    if (name === "company_drive_file_download_check_v12") return Response.json(allowedV2("download"));
    return Response.json(true);
  }) as typeof fetch;
  const storageFactory = (async () => ({
    upload: async () => ({ state: "ready" as const, resource: RESOURCE, etag: '"v1"' }),
    download: async () => BYTES,
  })) as unknown as typeof companyFileStorage;

  await serve(companyFileBroker({ ...v2config, indexText: true }, request, storageFactory), async origin => {
    const upload = await fetch(`${origin}/atum/company-files/v2/${FILE}`, {
      method: "PUT", headers: { authorization: `Bearer ${SESSION}`, "content-type": "application/octet-stream" }, body: BYTES,
    });
    assert.equal(upload.status, 200);
    await upload.json();
    const download = await fetch(`${origin}/atum/company-files/v2/${FILE}/revisions/1`, {
      headers: { authorization: `Bearer ${GRANT}` },
    });
    assert.equal(download.status, 200);
    assert.deepEqual(Buffer.from(await download.arrayBuffer()), BYTES);
  });
  assert.deepEqual(calls.map(call => call.name), [
    "company_drive_file_ingress_check_v12", "company_drive_file_ingress_settle_v12",
    "team_space_index_file", "company_drive_file_download_check_v12",
  ]);
  assert.deepEqual(calls[2]!.body, { p_file: FILE, p_version: 2, p_credential: SESSION, p_sha256: SHA, p_text: BYTES.toString() });
});
