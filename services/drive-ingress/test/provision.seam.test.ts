import assert from "node:assert/strict";
import { createServer, type Server } from "node:http";
import test from "node:test";
import { createServer as createHttp2Server, type Http2Server } from "node:http2";
import { drainDriveProvisioning, driveProvisionConfig, driveProvisionWorkerConfig, ProvisioningError, runOneDriveProvisioning } from "../src/provision.ts";

const work = {
  id: "00000000-0000-4000-8000-000000000001", leaseToken: "00000000-0000-4000-8000-000000000002",
  action: "provision", principal: "00000000-0000-4000-8000-000000000003", issuer: "https://issuer.example/",
  subject: "01JDRVCMPNXQ7R8S9T0V2W3X4Y", username: "01JDRVCMPNXQ7R8S9T0V2W3X4Y",
  storageIdentity: "00000000-0000-4000-8000-000000000004", mappingState: "provisioning", principalKind: "human", principalState: "active",
};

async function listen(server: Server): Promise<string> {
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  if (!address || typeof address === "string") throw new Error("address");
  return `http://127.0.0.1:${address.port}/`;
}
async function close(server: Server) { await new Promise<void>((resolve, reject) => server.close(error => error ? reject(error) : resolve())); }

function config(graphOrigin: string, supabaseUrl: string, gatewayUrl: string) {
  return driveProvisionConfig({ ATUM_DRIVE_MAS_ISSUER: work.issuer, ATUM_DRIVE_GRAPH_ORIGIN: graphOrigin, ATUM_DRIVE_CS3_GATEWAY_URL: gatewayUrl,
    ATUM_DRIVE_SERVICE_ACCOUNT_ID: "service-id", ATUM_DRIVE_SERVICE_ACCOUNT_SECRET: "fixture-secret", ATUM_DRIVE_MACHINE_AUTH_KEY: "fixture-machine-key",
    ATUM_DRIVE_SUPABASE_URL: supabaseUrl, ATUM_DRIVE_SUPABASE_SERVICE_ROLE_KEY: "private-service-key" }, { allowInsecureTransport: true });
}

// A real HTTP/2 transport fixture for the pinned CS3 auth/home wire seam.
function field(id: number, text: string | Buffer): Buffer {
  const b = Buffer.isBuffer(text) ? text : Buffer.from(text);
  const v = (n: number) => { const out: number[]=[]; do {out.push((n&127)|(n>127?128:0)); n>>>=7;} while(n); return Buffer.from(out); };
  return Buffer.concat([v((id<<3)|2),v(b.length),b]);
}
async function gateway(userId="graph-user-001", username=work.username) {
  const calls: string[]=[];
  const folders = new Set<string>();
  const server = createHttp2Server();
  server.on("stream", (stream, headers) => {
    const method=String(headers[":path"]).split("/").pop()!; calls.push(method);
    const chunks: Buffer[]=[];
    stream.on("data", chunk=>chunks.push(chunk));
    stream.on("end", ()=>{
      const input=Buffer.concat(chunks).toString();
      const service=input.includes("serviceaccounts");
      const status=field(1,Buffer.from([8,1]));
      const id=Buffer.concat([field(1,"none"),field(2,service?"service-id":userId),Buffer.from([24,service?3:1])]);
      const user=Buffer.concat([field(1,id),field(2,service?"":username)]);
      let container = status;
      if (method === 'Stat' || method === 'CreateContainer') {
        const raw = Buffer.concat(chunks).subarray(5);
        const key = raw.toString('hex');
        if (method === 'CreateContainer') folders.add(key);
        container = folders.has(key) ? Buffer.concat([status, field(3, Buffer.concat([
          Buffer.from([16,2]), field(3, Buffer.concat([field(1,'storage'),field(2,'folder'),field(3,'personal-space-001')])),
          field(11,field(2,userId))]))]) : field(1,Buffer.from([8,6]));
      }
      const payload=method==="Authenticate"?Buffer.concat([status,field(3,"private-service-jwt"),field(4,user)]):container;
      const frame=Buffer.alloc(5); frame.writeUInt32BE(payload.length,1);
      stream.respond({":status":200,"content-type":"application/grpc"},{waitForTrailers:true});
      stream.on("wantTrailers", ()=>stream.sendTrailers({"grpc-status":"0"}));
      stream.end(Buffer.concat([frame,payload]));
    });
  });
  await new Promise<void>(resolve=>server.listen(0,"127.0.0.1",resolve));
  const address=server.address(); if(!address||typeof address==="string")throw new Error("address");
  return {server,calls,url:`http://127.0.0.1:${address.port}/`};
}
async function closeGateway(server: Http2Server) { await new Promise<void>(resolve=>server.close(()=>resolve())); }

test("provisioner reconciles immutable username before one documented Graph create and completes exact IDs", async () => {
  const graphCalls: Array<{ method: string; path: string; authorization?: string }> = [];
  const rpcCalls: Array<{ name: string; body: any }> = [];
  const graph = createServer((request, response) => {
    graphCalls.push({ method: request.method!, path: request.url!, authorization: request.headers["x-access-token"] as string });
    if (request.method === "GET" && request.url === `/graph/v1.0/users/${work.username}`) { response.writeHead(404); return response.end(); }
    if (request.method === "POST" && request.url === "/graph/v1.0/users") { response.setHeader("content-type", "application/json"); return response.end(JSON.stringify({ id: "graph-user-001", onPremisesSamAccountName: work.username })); }
    if (request.method === "GET" && request.url === "/graph/v1.0/users/graph-user-001/drive") { response.setHeader("content-type", "application/json"); return response.end(JSON.stringify({ id: "storage$personal-space-001" })); }
    response.writeHead(500); response.end();
  });
  const rpc = createServer(async (request, response) => {
    assert.equal(request.headers["content-profile"], "atum");
    assert.equal(request.headers["accept-profile"], "atum");
    const body = JSON.parse(await new Response(request as any).text() || "{}");
    const name = request.url!.split("/").pop()!;
    if (name !== "drive_provision_guard") rpcCalls.push({ name, body }); response.setHeader("content-type", "application/json");
    if (name === "drive_provision_guard") return response.end(JSON.stringify(work));
    if (name === "drive_provision_claim") return response.end(JSON.stringify(work));
    if (name === "drive_mapping_provision_finish") return response.end(JSON.stringify({ state: "active" }));
    if (name === "drive_provision_settle") return response.end("true");
    response.writeHead(404); response.end();
  });
  const cs3 = await gateway();
  try {
    const result = await runOneDriveProvisioning(config(await listen(graph), await listen(rpc), cs3.url));
    assert.equal(result, "complete");
    assert.deepEqual(graphCalls.map(call => [call.method, call.path]), [["GET", `/graph/v1.0/users/${work.username}`], ["POST", "/graph/v1.0/users"], ["GET", "/graph/v1.0/users/graph-user-001/drive"]]);
    assert.ok(graphCalls.every(call => call.authorization === "private-service-jwt"));
    assert.deepEqual(rpcCalls.map(call => call.name), ["drive_provision_claim", "drive_mapping_provision_finish", "drive_provision_settle"]);
    assert.deepEqual(rpcCalls[1]!.body, { p_principal: work.principal, p_opencloud_user_id: "graph-user-001", p_personal_space_id: "storage$personal-space-001" });
    assert.equal(rpcCalls[2]!.body.p_result, "complete");
    assert.deepEqual(cs3.calls.slice(0,3), ["Authenticate", "Authenticate", "CreateHome"]);
    assert.ok(cs3.calls.includes("CreateContainer"));
  } finally { await close(graph); await close(rpc); await closeGateway(cs3.server); }
});

test("transient claim failure retries without being reported as an empty queue; credential denial still surfaces", async () => {
  let status = 503;
  const rpc = createServer((_request, response) => {
    response.writeHead(status, { "content-type": "application/json" });
    response.end(status === 200 ? "null" : "{}");
  });
  const settings = config("http://127.0.0.1:1/", await listen(rpc), "http://127.0.0.1:1/");
  try {
    assert.equal(await runOneDriveProvisioning(settings), "retry");
    status = 200;
    assert.equal(await runOneDriveProvisioning(settings), "idle");
    status = 403;
    await assert.rejects(runOneDriveProvisioning(settings), error => error instanceof ProvisioningError && error.code === "authority_http_403");
  } finally { await close(rpc); }
});

test("suspension and restoration confirm the exact Graph account; superseded events cannot mutate it", async () => {
  const cs3 = await gateway();
  let action = "suspend"; let state = "suspended"; let enabled = true;
  let patches = 0; let settlements = 0;
  const graph = createServer(async (request, response) => {
    assert.equal(request.url, "/graph/v1.0/users/graph-user-001");
    if (request.method === "PATCH") {
      const body = JSON.parse(await new Response(request as any).text());
      enabled = body.accountEnabled; patches++;
    }
    response.setHeader("content-type", "application/json");
    response.end(JSON.stringify({ id: "graph-user-001", onPremisesSamAccountName: work.username, accountEnabled: enabled }));
  });
  const rpc = createServer(async (request, response) => {
    const body = JSON.parse(await new Response(request as any).text() || "{}");
    response.setHeader("content-type", "application/json");
    if (request.url!.endsWith("drive_provision_guard")) return response.end(JSON.stringify({ ...work, mappingState: state, principalState: state }));
    if (request.url!.endsWith("drive_provision_claim")) return response.end(JSON.stringify({ ...work, action, mappingState: state,
      opencloudUserId: "graph-user-001", personalSpaceId: "storage$personal-space-001" }));
    assert.equal(body.p_result, "complete"); settlements++; response.end("true");
  });
  const settings = config(await listen(graph), await listen(rpc), cs3.url);
  try {
    assert.equal(await runOneDriveProvisioning(settings), "complete"); assert.equal(enabled, false);
    action = "restore"; state = "active";
    assert.equal(await runOneDriveProvisioning(settings), "complete"); assert.equal(enabled, true);
    action = "suspend"; // superseded by the current active mapping
    assert.equal(await runOneDriveProvisioning(settings), "complete"); assert.equal(enabled, true);
    assert.equal(patches, 2); assert.equal(settlements, 3);
    assert.deepEqual(cs3.calls, ["Authenticate", "Authenticate"]);
  } finally { await close(graph); await close(rpc); await closeGateway(cs3.server); }
});

test("a suspension without published exact IDs stays blocked before private auth or Graph", async () => {
  let graphCalls = 0; let settled: any;
  const graph = createServer((_request, response) => { graphCalls++; response.writeHead(500); response.end(); });
  const rpc = createServer(async (request, response) => {
    const body = JSON.parse(await new Response(request as any).text() || "{}");
    const name = request.url!.split("/").pop()!; response.setHeader("content-type", "application/json");
    if (name === "drive_provision_guard") return response.end(JSON.stringify(work));
    if (name === "drive_provision_claim") return response.end(JSON.stringify({ ...work, action: "suspend", mappingState: "suspended" }));
    if (name === "drive_provision_settle") { settled = body; return response.end("true"); }
    response.writeHead(500); response.end();
  });
  try {
    const result = await runOneDriveProvisioning(config(await listen(graph), await listen(rpc), "http://127.0.0.1:1/"));
    assert.equal(result, "blocked"); assert.equal(graphCalls, 0);
    assert.deepEqual(settled.p_result, "blocked"); assert.equal(settled.p_error_code, "mapping_not_published");
  } finally { await close(graph); await close(rpc); }
});

test("a private-auth identity mismatch cannot create a home or publish a mapping", async () => {
  const cs3 = await gateway("wrong-user");
  let settled: any; let finishes = 0;
  const graph = createServer((request, response) => {
    response.setHeader("content-type", "application/json");
    response.end(JSON.stringify({ id: "graph-user-001", onPremisesSamAccountName: work.username }));
  });
  const rpc = createServer(async (request, response) => {
    const body = JSON.parse(await new Response(request as any).text() || "{}");
    const name = request.url!.split("/").pop()!;
    response.setHeader("content-type", "application/json");
    if (name === "drive_provision_guard") return response.end(JSON.stringify(work));
    if (name === "drive_provision_claim") return response.end(JSON.stringify(work));
    if (name === "drive_mapping_provision_finish") { finishes++; return response.end('{"state":"active"}'); }
    settled = body; response.end("true");
  });
  try {
    assert.equal(await runOneDriveProvisioning(config(await listen(graph), await listen(rpc), cs3.url)), "blocked");
    assert.equal(finishes, 0);
    assert.deepEqual(cs3.calls, ["Authenticate", "Authenticate"]);
    assert.equal(settled.p_error_code, "cs3_identity_mismatch");
  } finally { await close(graph); await close(rpc); await closeGateway(cs3.server); }
});

test("published provisioning replay verifies the same IDs without another create or home mutation", async () => {
  const cs3 = await gateway();
  const methods: string[]=[]; let finished: any;
  const graph = createServer((request, response) => {
    methods.push(request.method!);
    response.setHeader("content-type", "application/json");
    response.end(JSON.stringify(request.url!.endsWith("/drive")?{id:"storage$personal-space-001"}:{id:"graph-user-001",onPremisesSamAccountName:work.username}));
  });
  const rpc = createServer(async (request, response) => {
    const body = JSON.parse(await new Response(request as any).text() || "{}");
    const name = request.url!.split("/").pop()!; response.setHeader("content-type", "application/json");
    if (name === "drive_provision_guard") return response.end(JSON.stringify(work));
    if (name === "drive_provision_claim") return response.end(JSON.stringify({...work,mappingState:"active",opencloudUserId:"graph-user-001",personalSpaceId:"storage$personal-space-001"}));
    if (name === "drive_mapping_provision_finish") {finished=body; return response.end('{"state":"active"}');}
    response.end("true");
  });
  try {
    assert.equal(await runOneDriveProvisioning(config(await listen(graph), await listen(rpc), cs3.url)), "complete");
    assert.deepEqual(methods,["GET","GET"]);
    assert.equal(cs3.calls[0],"Authenticate");
    assert.ok(cs3.calls.includes("CreateContainer"));
    assert.equal(finished.p_personal_space_id,"storage$personal-space-001");
  } finally { await close(graph); await close(rpc); await closeGateway(cs3.server); }
});

test("a fresh principal guard stops suspended provisioning before private auth, and suspension after lookup stops user creation",async()=>{
 const cs3=await gateway();let phase="suspended";let state="suspended";let graphCalls=0;let creates=0;let finishes=0;let result:any;
 const graph=createServer((req,res)=>{graphCalls++;if(req.method==="POST")creates++;if(phase==="after_lookup")state="suspended";res.writeHead(404);res.end();});
 const rpcServer=createServer(async(req,res)=>{const data=JSON.parse(await new Response(req as any).text()||"{}");const name=req.url!.split("/").pop()!;res.setHeader("content-type","application/json");
  if(name==="drive_provision_claim")return res.end(JSON.stringify(work));
  if(name==="drive_provision_guard"){assert.equal(data.p_id,work.id);assert.equal(data.p_lease_token,work.leaseToken);return res.end(JSON.stringify(phase==="lost_lease"?null:{...work,principalState:state}));}
  if(name==="drive_mapping_provision_finish"){finishes++;return res.end('{"state":"active"}');}
  result=data;res.end("true");
 });
 const settings=config(await listen(graph),await listen(rpcServer),cs3.url);
 try {
  assert.equal(await runOneDriveProvisioning(settings),"retry");assert.equal(graphCalls,0);assert.equal(cs3.calls.length,0);assert.equal(result.p_error_code,"authority_state_changed");
  phase="after_lookup";state="active";assert.equal(await runOneDriveProvisioning(settings),"retry");assert.equal(graphCalls,1);assert.equal(creates,0);assert.deepEqual(cs3.calls,["Authenticate"]);assert.equal(result.p_error_code,"authority_state_changed");
  phase="lost_lease";state="active";assert.equal(await runOneDriveProvisioning(settings),"retry");assert.equal(graphCalls,1);assert.equal(result.p_error_code,"authority_lease_lost");assert.equal(finishes,0);
 }finally {await close(graph);await close(rpcServer);await closeGateway(cs3.server);}
});

// The per-person quota (G5-13 sizing): OpenCloud stamps OC_SPACES_MAX_QUOTA on every new space;
// the provisioner refuses to publish a new account whose space reports anything else.
function quotaConfig(graphOrigin: string, supabaseUrl: string, gatewayUrl: string, quota = "1073741824") {
  return driveProvisionConfig({ ATUM_DRIVE_MAS_ISSUER: work.issuer, ATUM_DRIVE_GRAPH_ORIGIN: graphOrigin, ATUM_DRIVE_CS3_GATEWAY_URL: gatewayUrl,
    ATUM_DRIVE_SERVICE_ACCOUNT_ID: "service-id", ATUM_DRIVE_SERVICE_ACCOUNT_SECRET: "fixture-secret", ATUM_DRIVE_MACHINE_AUTH_KEY: "fixture-machine-key",
    ATUM_DRIVE_SUPABASE_URL: supabaseUrl, ATUM_DRIVE_SUPABASE_SERVICE_ROLE_KEY: "private-service-key", ATUM_DRIVE_USER_QUOTA_BYTES: quota },
    { allowInsecureTransport: true });
}

test("a new account is published only when its personal space carries the configured quota", async () => {
  // A space without it is never published; the event is retried (a late quota heals, a wrong one
  // stays visible as the outbox's last_error_code). A number sent as a string is the same quota.
  for (const [quota, expected] of [[{ total: 1073741824, used: 0, remaining: 1073741824, state: "normal" }, "complete"],
    [{ total: "1073741824", used: 0 }, "complete"],
    [{ total: 0, used: 0, state: "normal" }, "retry"], [{ total: 2147483648, used: 0 }, "retry"], [{ total: "1 GiB" }, "retry"],
    [undefined, "retry"]] as const) {
    let finishes = 0; let settled: any;
    const graph = createServer((request, response) => {
      response.setHeader("content-type", "application/json");
      if (request.method === "GET" && request.url === `/graph/v1.0/users/${work.username}`) { response.writeHead(404); return response.end(); }
      if (request.method === "POST") return response.end(JSON.stringify({ id: "graph-user-001", onPremisesSamAccountName: work.username }));
      response.end(JSON.stringify({ id: "storage$personal-space-001", ...(quota ? { quota } : {}) }));
    });
    const rpc = createServer(async (request, response) => {
      const body = JSON.parse(await new Response(request as any).text() || "{}");
      const name = request.url!.split("/").pop()!; response.setHeader("content-type", "application/json");
      if (name === "drive_provision_guard" || name === "drive_provision_claim") return response.end(JSON.stringify(work));
      if (name === "drive_mapping_provision_finish") { finishes++; return response.end('{"state":"active"}'); }
      settled = body; response.end("true");
    });
    const cs3 = await gateway();
    try {
      assert.equal(await runOneDriveProvisioning(quotaConfig(await listen(graph), await listen(rpc), cs3.url)), expected, JSON.stringify(quota));
      if (expected === "complete") { assert.equal(finishes, 1); assert.equal(settled.p_result, "complete"); }
      else { assert.equal(finishes, 0, "never published"); assert.deepEqual([settled.p_result, settled.p_error_code], ["retry", "graph_drive_quota_mismatch"]); }
    } finally { await close(graph); await close(rpc); await closeGateway(cs3.server); }
  }
});

test("a replay of an account published before quotas is not re-judged", async () => {
  const cs3 = await gateway();
  const graph = createServer((request, response) => {
    response.setHeader("content-type", "application/json");
    response.end(JSON.stringify(request.url!.endsWith("/drive") ? { id: "storage$personal-space-001" } : { id: "graph-user-001", onPremisesSamAccountName: work.username }));
  });
  const rpc = createServer(async (request, response) => {
    const name = request.url!.split("/").pop()!; response.setHeader("content-type", "application/json");
    if (name === "drive_provision_guard") return response.end(JSON.stringify(work));
    if (name === "drive_provision_claim") return response.end(JSON.stringify({ ...work, mappingState: "active", opencloudUserId: "graph-user-001", personalSpaceId: "storage$personal-space-001" }));
    if (name === "drive_mapping_provision_finish") return response.end('{"state":"active"}');
    response.end("true");
  });
  try { assert.equal(await runOneDriveProvisioning(quotaConfig(await listen(graph), await listen(rpc), cs3.url)), "complete"); }
  finally { await close(graph); await close(rpc); await closeGateway(cs3.server); }
});

test("the quota setting is whole bytes between 1 MiB and 16 TiB, or absent", () => {
  assert.equal(quotaConfig("http://127.0.0.1:1/", "http://127.0.0.1:1/", "http://127.0.0.1:1/").userQuotaBytes, 1073741824);
  for (const value of ["", "0", "-1", "1e9", "1073741824.0", " 1073741824", "1048575", "17592186044417", "0x40000000", "unlimited"])
    assert.throws(() => quotaConfig("http://127.0.0.1:1/", "http://127.0.0.1:1/", "http://127.0.0.1:1/", value), /invalid_ATUM_DRIVE_USER_QUOTA_BYTES/, JSON.stringify(value));
  assert.equal(config("http://127.0.0.1:1/", "http://127.0.0.1:1/", "http://127.0.0.1:1/").userQuotaBytes, undefined);
  assert.equal(driveProvisionConfig({ ATUM_DRIVE_MAS_ISSUER: work.issuer,
    ATUM_DRIVE_GRAPH_ORIGIN: "http://127.0.0.1:1/", ATUM_DRIVE_CS3_GATEWAY_URL: "http://127.0.0.1:1/",
    ATUM_DRIVE_SERVICE_ACCOUNT_ID: "service-id", ATUM_DRIVE_SERVICE_ACCOUNT_SECRET: "fixture-secret",
    ATUM_DRIVE_MACHINE_AUTH_KEY: "fixture-machine-key", ATUM_DRIVE_SUPABASE_URL: "https://platform.example/",
    ATUM_DRIVE_SUPABASE_SERVICE_ROLE_KEY: "private-service-key",
    ATUM_DRIVE_COMPANY_SPACE_QUOTA_BYTES: "1073741824", ATUM_DRIVE_COMPANY_FILES_PORT: "21891",
    ATUM_DRIVE_OPENCLOUD_TRANSFER_ORIGIN: "http://127.0.0.1:9140/",
    ATUM_DRIVE_COMPANY_CUSTODIAN_USERNAME: "ATUMDRIVECUSTODIAN",
    ATUM_DRIVE_GRAPH_APPLICATION_ID: "71000000-0000-4000-8000-00000000a001" }).companySpaceQuotaBytes, 1073741824);
  // The worker itself (provision-main.ts) refuses to start without it.
  const env = { ATUM_DRIVE_MAS_ISSUER: work.issuer, ATUM_DRIVE_GRAPH_ORIGIN: "http://127.0.0.1:9120/", ATUM_DRIVE_CS3_GATEWAY_URL: "http://127.0.0.1:9142/",
    ATUM_DRIVE_SERVICE_ACCOUNT_ID: "service-id", ATUM_DRIVE_SERVICE_ACCOUNT_SECRET: "fixture-secret", ATUM_DRIVE_MACHINE_AUTH_KEY: "fixture-machine-key",
    ATUM_DRIVE_SUPABASE_URL: "https://platform.example/", ATUM_DRIVE_SUPABASE_SERVICE_ROLE_KEY: "private-service-key" };
  assert.throws(() => driveProvisionWorkerConfig(env), /missing_ATUM_DRIVE_USER_QUOTA_BYTES/);
  assert.equal(driveProvisionWorkerConfig({ ...env, ATUM_DRIVE_USER_QUOTA_BYTES: "1073741824" }).userQuotaBytes, 1073741824);
});

test("one round drains a burst of first connects; a retry ends the round", async () => {
  let queued = 3; let claims = 0; let failNext = false;
  const graph = createServer((request, response) => {
    response.setHeader("content-type", "application/json");
    response.end(JSON.stringify({ id: "graph-user-001", onPremisesSamAccountName: work.username, accountEnabled: false }));
  });
  const rpc = createServer(async (request, response) => {
    const body = JSON.parse(await new Response(request as any).text() || "{}");
    const name = request.url!.split("/").pop()!; response.setHeader("content-type", "application/json");
    const event = { ...work, action: "suspend", mappingState: "suspended", principalState: "suspended", opencloudUserId: "graph-user-001", personalSpaceId: "storage$personal-space-001" };
    if (name === "drive_provision_claim") { claims++; return response.end(queued > 0 ? JSON.stringify(event) : "null"); }
    if (name === "drive_provision_guard") return response.end(JSON.stringify(event));
    if (name === "drive_provision_settle") {
      if (body.p_result === "complete") queued--;
      if (failNext) { failNext = false; return response.end("false"); }
      return response.end("true");
    }
    response.writeHead(500); response.end();
  });
  const cs3 = await gateway();
  try {
    const settings = config(await listen(graph), await listen(rpc), cs3.url);
    assert.equal(await drainDriveProvisioning(settings), 3, "three events in one round");
    assert.equal(claims, 4, "then the empty queue ends it");
    queued = 2; failNext = true; claims = 0;
    assert.equal(await drainDriveProvisioning(settings), 0, "a lost settle is a retry and ends the round");
    assert.equal(claims, 1);
  } finally { await close(graph); await close(rpc); await closeGateway(cs3.server); }
});
