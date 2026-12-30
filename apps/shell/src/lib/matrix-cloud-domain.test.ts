import assert from "node:assert/strict";
import { test } from "node:test";

import { cloudBody, cloudFailure, matrixCloudDomain } from "./matrix-cloud-domain.ts";
import { CloudAuthorityError, cloudRpcError } from "./cloud-execution-authority.ts";
import { MatrixAuthorityError, unavailable, type DomainIdentity, type MasAuthority } from "./matrix-authority.ts";

const owner: DomainIdentity = {
  issuer: "https://authority.test/",
  subject: "owner-subject",
  principal: "15900000-0000-4000-8000-000000000001",
};
const agent = "15900000-0000-4000-8000-000000000002";
const enrollment = "15900000-0000-4000-8000-000000000003";
const requestId = "15900000-0000-4000-8000-000000000004";

function post(value: unknown): Request {
  return new Request("https://api.test/matrix/cloud", {
    method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(value),
  });
}

function fixture(gates: { ownerAllowed?(principal: string): boolean; readerAllowed?(principal: string): boolean } = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const sessions: Array<{ action: string; binding: unknown }> = [];
  let mappings = 0;
  const mas: MasAuthority = {
    introspect: async () => null,
    agentUser: async () => ({ id: "", matrixUser: "" }),
    userStatus: async () => "active",
    session: async (action, binding) => { sessions.push({ action, binding }); return null; },
  };
  const rpc = async (name: string, args: Record<string, unknown>) => {
    calls.push({ name, args });
    switch (name) {
      case "cloud_disclosure": return { kind: "cloud", version: 7 };
      case "cloud_trial_decide": return { trial: { status: "preparing" } };
      case "cloud_wallet_funding_set": return { wallet: { walletForCloud: true } };
      case "cloud_enrollment_create": return { enrollment: { enrollmentId: enrollment, state: "provisioning" } };
      case "cloud_owner_reader_enrollment_create": return { enrollment: { enrollmentId: enrollment, state: "provisioning", kind: "owner_reader" } };
      case "cloud_file_status": return { agents: [{ agentPrincipal: agent, available: true }] };
      case "cloud_file_grant_issue": return { grantId: enrollment, mode: "read", expiresAt: Date.now()+60000 };
      case "cloud_enrollment_revoke": return { enrollment: { enrollmentId: enrollment, state: "revoking" } };
      case "cloud_enrollment_revocation_binding": return { executorId: "15900000-0000-4000-8000-000000000005", sessionId: "KnownSession" };
      case "cloud_enrollment_revoked": return { enrollment: { enrollmentId: enrollment, state: "revoked" } };
      case "drive_mapping_provision_begin":
        mappings += 1;
        // As 0160's SQL answers: a new mapping is `provisioning` until the provisioner runs.
        return { state: mappings === 1 ? "provisioning" : "active" };
      default: throw new Error(`unexpected RPC ${name}`);
    }
  };
  return {
    calls, sessions,
    handle: matrixCloudDomain(rpc, { enabled: () => true, driveEnabled: () => true, driveServerUrl: "https://drive.test/", mas: () => mas,
      store: { env: { ATUM_STORE_CLOUD_DELIVERY: "true" } }, ...gates }),
  };
}

test("owner cloud disclosure, trial, funding, and enrollment use the resolved owner only", async () => {
  const f = fixture();
  const disclosure = await f.handle(owner, new Request("https://api.test/matrix/cloud/disclosure"), "cloud-disclosure");
  assert.equal(disclosure.status, 200);
  assert.deepEqual(await disclosure.json(), { kind: "cloud", version: 7 });

  const trial = await f.handle(owner, post({ requestId, operation: "accept", offerVersion: 7, disclosureVersion: 7 }), "cloud-trial");
  assert.deepEqual(await trial.json(), { trial: { status: "preparing" } });
  const funding = await f.handle(owner, post({ requestId, walletForCloud: true }), "cloud-funding");
  assert.deepEqual(await funding.json(), { wallet: { walletForCloud: true } });
  const created = await f.handle(owner, post({ requestId, kind: "cloud", agentPrincipal: agent, ownerDevice: "OWNER", disclosureVersion: 7 }), "cloud-enrollments");
  assert.equal(created.status, 200);

  for (const name of ["cloud_disclosure", "cloud_trial_decide", "cloud_wallet_funding_set", "cloud_enrollment_create"]) {
    const call = f.calls.find(value => value.name === name);
    assert.equal(call?.args.p_owner, owner.principal);
  }
  assert.equal(created.headers.get("cache-control"), "no-store");
});

test("owner reader enrollment binds only the resolved native issuer and never a client subject", async () => {
  const f = fixture();
  const response = await f.handle(owner, post({requestId,kind:"owner_reader",ownerDevice:"OWNER",disclosureVersion:7}), "cloud-enrollments");
  assert.equal(response.status,200);
  const call=f.calls.find(value=>value.name==="cloud_owner_reader_enrollment_create");
  assert.deepEqual(call?.args,{p_owner:owner.principal,p_issuer:owner.issuer,
    p_input:{requestId,kind:"owner_reader",ownerDevice:"OWNER",disclosureVersion:7}});
});

test("a cloud agent is open for any owner while the owner reader keeps its own owner-by-owner gate", async () => {
  const f = fixture({ ownerAllowed: () => true, readerAllowed: () => false });
  const cloud = await f.handle(owner, post({ requestId, kind: "cloud", agentPrincipal: agent, ownerDevice: "atum-signup", disclosureVersion: 7 }), "cloud-enrollments");
  assert.equal(cloud.status, 200);
  const status = await f.handle(owner, new Request("https://api.test/matrix/cloud/disclosure"), "cloud-disclosure");
  assert.equal(status.status, 200);
  const reader = await f.handle(owner, post({ requestId, kind: "owner_reader", ownerDevice: "OWNER", disclosureVersion: 7 }), "cloud-enrollments");
  assert.equal(reader.status, 503);
  const verification = await f.handle(owner, new Request("https://api.test/matrix/cloud/verification"), { action: "verification", id: enrollment } as never);
  assert.equal(verification.status, 503);
  assert.ok(!f.calls.some(call => call.name === "cloud_owner_reader_enrollment_create" || call.name === "cloud_owner_reader_verification"));
  const closed = fixture({ ownerAllowed: () => false });
  assert.equal((await closed.handle(owner, new Request("https://api.test/matrix/cloud/disclosure"), "cloud-disclosure")).status, 503);
});

test("file readiness is an owner-only, exact two-field agent projection", async () => {
  const f = fixture();
  const response = await f.handle(owner, new Request("https://api.test/matrix/cloud/file-status"), "cloud-file-status");
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { agents: [{ agentPrincipal: agent, available: true }] });
  assert.deepEqual(f.calls, [{ name: "cloud_file_status", args: { p_owner: owner.principal } }]);
});

test("file readiness fails closed when its RPC shape includes private fields", async () => {
  const response = await matrixCloudDomain(async () => ({ agents: [{ agentPrincipal: agent, available: true, leaseToken: "private" }] }),
    { enabled: () => true })(owner, new Request("https://api.test/matrix/cloud/file-status"), "cloud-file-status");
  assert.equal(response.status, 503);
  assert.deepEqual(await response.json(), { error: "matrix_503", details: { reason: "unavailable" } });
});

test("file readiness accepts only its owner GET route", async () => {
  const f = fixture();
  const response = await f.handle(owner, post({}), "cloud-file-status");
  assert.equal(response.status, 400);
  assert.deepEqual(f.calls, []);
});

test("owner enrollment revoke waits for the known MAS session and records its terminal callback", async () => {
  const f = fixture();
  const response = await f.handle(owner, new Request("https://api.test/matrix/cloud/enrollments", { method: "DELETE" }),
    { kind: "cloud-enrollment", id: enrollment, action: "revoke" });
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { enrollment: { enrollmentId: enrollment, state: "revoked" } });
  assert.deepEqual(f.sessions, [{ action: "revoke", binding: { executorId: "15900000-0000-4000-8000-000000000005", sessionId: "KnownSession" } }]);
  assert.deepEqual(f.calls.map(call => call.name), ["cloud_enrollment_revoke", "cloud_enrollment_revocation_binding", "cloud_enrollment_revoked"]);
});

test("drive account provisioning consults the fresh mapping callback on every request", async () => {
  const f = fixture();
  const first = await f.handle(owner, post({}), "drive-account");
  const second = await f.handle(owner, post({}), "drive-account");
  assert.deepEqual(await first.json(), { state: "provisioning", serverUrl: "https://drive.test" });
  assert.deepEqual(await second.json(), { state: "active", serverUrl: "https://drive.test" });
  const calls = f.calls.filter(call => call.name === "drive_mapping_provision_begin");
  assert.equal(calls.length, 2);
  assert.ok(calls.every(call => call.args.p_issuer === owner.issuer && call.args.p_subject === owner.subject));
});

test("drive account answers every mapping state the SQL can hold, and nothing else", async () => {
  for (const state of ["provisioning", "active", "suspended", "deleting", "deleted"]) {
    const handle = matrixCloudDomain(async () => ({ state }), { enabled: () => true, driveEnabled: () => true, driveServerUrl: "https://drive.test/" });
    const response = await handle(owner, post({}), "drive-account");
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), { state, serverUrl: "https://drive.test" });
  }
  for (const state of ["pending", "ready", undefined]) {
    const handle = matrixCloudDomain(async () => ({ state }), { enabled: () => true, driveEnabled: () => true, driveServerUrl: "https://drive.test/" });
    assert.equal((await handle(owner, post({}), "drive-account")).status, 503);
  }
});

test("drive account has its own gate: open with the cloud off, closed with only the cloud on", async () => {
  const calls: string[] = [];
  const rpc = async (name: string) => { calls.push(name); return { state: "provisioning" }; };
  const driveOnly = matrixCloudDomain(rpc, { enabled: () => false, driveEnabled: () => true, driveServerUrl: "https://drive.test/" });
  const opened = await driveOnly(owner, post({}), "drive-account");
  assert.equal(opened.status, 200);
  assert.deepEqual(await opened.json(), { state: "provisioning", serverUrl: "https://drive.test" });
  assert.equal((await driveOnly(owner, new Request("https://api.test/matrix/cloud/disclosure"), "cloud-disclosure")).status, 503,
    "the cloud routes keep the cloud's own gate");
  assert.deepEqual(calls, ["drive_mapping_provision_begin"]);
  for (const configuration of [
    { enabled: () => true, driveServerUrl: "https://drive.test/" },
    { enabled: () => true, driveEnabled: () => false, driveServerUrl: "https://drive.test/" },
    { enabled: () => false, driveEnabled: () => true },
    { enabled: () => false, driveEnabled: () => true, driveServerUrl: "http://drive.test/" },
    { enabled: () => false, driveEnabled: () => true, driveServerUrl: "https://drive.test/files/" },
  ]) {
    const response = await matrixCloudDomain(rpc, configuration)(owner, post({}), "drive-account");
    assert.equal(response.status, 503, JSON.stringify({ ...configuration, enabled: configuration.enabled(), driveEnabled: configuration.driveEnabled?.() }));
  }
  assert.deepEqual(calls, ["drive_mapping_provision_begin"], "a closed gate or a missing server never reaches SQL");
});

test("SQL cloud denials preserve frozen HTTP status and bounded capacity retry", async () => {
  for (const [reason, status] of [["capacity_unavailable", 503], ["consent_required", 400],
    ["unsupported_kind", 400], ["request_conflict", 409], ["already_dispatched", 403]] as const) {
    const handle = matrixCloudDomain(async name => {
      assert.equal(name, "cloud_enrollment_create");
      throw cloudRpcError({ message: reason === "capacity_unavailable" ? "matrix_capacity" : "matrix_denied", details: reason });
    }, { enabled: () => true, store: { env: { ATUM_STORE_CLOUD_DELIVERY: "true" } } });
    const response = await handle(owner, post({ requestId, kind: "cloud", agentPrincipal: agent, ownerDevice: "OWNER", disclosureVersion: 1 }), "cloud-enrollments");
    assert.equal(response.status, status);
    assert.equal(response.headers.get("retry-after"), status === 503 ? "5" : null);
    assert.deepEqual(await response.json(), { error: `matrix_${status}`, details: { reason } });
  }
  assert.equal(cloudRpcError({ message: "private provider detail" }), undefined);
});

test("never-attempted enrollment revocation finishes in SQL without any MAS request", async () => {
  const calls: string[] = [];
  const handle = matrixCloudDomain(async name => {
    calls.push(name);
    assert.equal(name, "cloud_enrollment_revoke");
    return { enrollment: { enrollmentId: enrollment, state: "revoked" } };
  }, { enabled: () => true, mas: () => { throw new Error("MAS must not be consulted"); } });
  const response = await handle(owner, new Request("https://api.test/matrix/cloud/enrollments", { method: "DELETE" }),
    { kind: "cloud-enrollment", id: enrollment, action: "revoke" });
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { enrollment: { enrollmentId: enrollment, state: "revoked" } });
  assert.deepEqual(calls, ["cloud_enrollment_revoke"]);
});

test("scheduled occurrence stop remains unavailable and cannot reach SQL", async () => {
  const handle = matrixCloudDomain(async () => { throw new Error("unexpected SQL"); }, { enabled: () => true });
  const response = await handle(owner, post({ requestId, agentPrincipal: agent, target: { kind: "occurrence", occurrenceId: enrollment } }), "cloud-stop");
  assert.equal(response.status, 400);
  assert.deepEqual(await response.json(), { error: "matrix_400", details: { reason: "invalid" } });
});

test("task-file owner route binds the resolved principal and rejects caller authority or oversized grants",async()=>{
  const input={requestId,agentPrincipal:agent,roomId:"!files:test",eventId:"$files",mode:"read",
    resource:{storage:"storage",space:"space",opaque:"file"},etag:"v1",size:10};
  const f=fixture();
  const response=await f.handle(owner,post(input),"cloud-file-grants");
  assert.equal(response.status,200);
  assert.equal(response.headers.get("cache-control"),"no-store");
  assert.deepEqual(f.calls,[{name:"cloud_file_grant_issue",args:{p_owner:owner.principal,p_input:input}}]);
  for(const invalid of [{...input,owner:agent},{...input,size:5242881},{...input,resource:{...input.resource,token:"private"}},
    {...input,requestId:"1590000A-0000-4000-8000-000000000004"},{...input,mode:{toString:"read"}},{...input,etag:null}]) {
    const before:number=f.calls.length;
    assert.equal((await f.handle(owner,post(invalid),"cloud-file-grants")).status,400);
    assert.equal(f.calls.length,before);
  }
});

test("task-file grants stay disabled with the cloud capability",async()=>{
  let calls=0;
  const handle=matrixCloudDomain(async()=>{calls++;},{enabled:()=>false});
  assert.equal((await handle(owner,post({}),"cloud-file-grants")).status,503);
  assert.equal(calls,0);
});

test("the files body budget accepts 64 KiB while other cloud resources retain 8 KiB", async () => {
  const request = (size: number) => new Request("https://api.test/cloud", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ data: "x".repeat(size) }) });
  assert.equal((await cloudBody(request(60_000), 65_536)).data, "x".repeat(60_000));
  await assert.rejects(() => cloudBody(request(60_000)), CloudAuthorityError);
  await assert.rejects(() => cloudBody(request(65_536), 65_536), CloudAuthorityError);
});

// Reliability R6: closed 503 reasons are for the controller's routes; the phone's keep their bare contract.
test("cloudFailure names a closed 503 reason only when asked, and never overrides a reason of its own",async()=>{
  const mas=unavailable("mas_unavailable");
  assert.deepEqual(await cloudFailure(mas).json(),{error:"matrix_503"});
  assert.deepEqual(await cloudFailure(mas,true).json(),{error:"matrix_503",details:{reason:"mas_unavailable"}});
  assert.deepEqual(await cloudFailure(new CloudAuthorityError(503),true).json(),{error:"matrix_503",details:{reason:"internal"}});
  assert.deepEqual(await cloudFailure(Error("private detail"),true).json(),{error:"matrix_503",details:{reason:"internal"}});
  assert.deepEqual(await cloudFailure(new CloudAuthorityError(503,"capacity_unavailable"),true).json(),{error:"matrix_503",details:{reason:"capacity_unavailable"}});
  assert.deepEqual(await cloudFailure(new CloudAuthorityError(503,"binding_invalid"),true).json(),{error:"matrix_503",details:{reason:"binding_invalid"}});
  assert.deepEqual(await cloudFailure(new MatrixAuthorityError(403),true).json(),{error:"matrix_403"});
  assert.deepEqual(await cloudFailure(new CloudAuthorityError(403,"stale_term"),true).json(),{error:"matrix_403",details:{reason:"stale_term"}});
});
