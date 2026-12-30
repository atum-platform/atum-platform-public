import assert from "node:assert/strict";
import { execFile, execFileSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { createServer } from "node:http";
import { createServer as http2 } from "node:http2";
import test from "node:test";
import { promisify } from "node:util";
import { setTimeout as pause } from "node:timers/promises";
import { commitGrantedFile, personalFileReader, readGrantedFile, type FileAuthorization } from "../src/opencloud-files.ts";
import { fields, nested, stringField as field, text } from "../src/opencloud-private.ts";
import { readTaskFile, writeTaskFile } from "../src/task-files.ts";
import { taskFileBroker } from "../src/task-file-broker.ts";

const id={storage:"storage",space:"space",opaque:"node"};
const subject="01JDRVCMPNXQ7R8S9T0V2W3X4Y";
const initial=Buffer.from("approved input");
const grant:FileAuthorization={principal:"00000000-0000-4000-8000-000000000001",userId:"owner",username:subject,
  personalSpaceId:"storage$space",resource:id,etag:"v1",size:initial.length,mode:"read"};
const hash=(data:Buffer)=>createHash("sha256").update(data).digest("hex");
const number=(tag:number,value:number)=>{const out=[tag<<3];do{out.push((value&127)|(value>127?128:0));value>>>=7;}while(value);return Buffer.from(out);};

test("controller broker carries bytes through real DA HTTP and private CS3 without exposing storage custody",async()=>{
  const s=await seam(),controller=randomUUID(),executor=randomUUID(),read=randomUUID(),write=randomUUID(),invocation=randomUUID(),artifact=randomUUID();
  let revoked=false;const operations:string[]=[];
  const da=createServer(async(req,res)=>{
    assert.equal(req.url,`/api/matrix/v1/cloud/controller/executors/${executor}/files`);
    assert.equal(req.headers.authorization,`Bearer ${"c".repeat(43)}`);assert.equal(req.headers["x-atum-controller"],controller);
    const chunks:Buffer[]=[];for await(const chunk of req)chunks.push(Buffer.from(chunk));
    const input=JSON.parse(Buffer.concat(chunks).toString());operations.push(input.operation);
    const active=input.operation==="read"?grant:{...grant,mode:"replace",size:7};
    const result=revoked?{state:"revoked"}:input.operation==="finish"?{state:input.state,artifactId:artifact,receipt:input.receipt}:
      {state:"active",authorization:active,artifactId:input.operation==="read"?null:artifact,admissionId:input.operation==="read"?null:controller};
    res.setHeader("content-type","application/json");res.end(JSON.stringify(result));
  });
  const broker=createServer(taskFileBroker({platformUrl:await address(da),allowInsecureTransport:true,privateFiles:s.config}));
  const origin=await address(broker),path=(g:string,action:string)=>`${origin}atum/task-files/executors/${executor}/grants/${g}/invocations/${invocation}/${action}`;
  const headers={authorization:`Bearer ${"c".repeat(43)}`,"x-atum-controller":controller};
  try {
    const readResponse=await fetch(path(read,"read"),{headers});assert.equal(readResponse.status,200);
    assert.deepEqual(Buffer.from(await readResponse.arrayBuffer()),initial);
    assert.equal(JSON.parse(Buffer.from(readResponse.headers.get("x-atum-file-receipt")!,"base64url").toString()).sha256,hash(initial));
    const writeResponse=await fetch(path(write,`artifacts/${artifact}`),{method:"PUT",headers:{...headers,"content-type":"application/octet-stream"},body:"changed"});
    const written=await writeResponse.json();assert.equal(written.state,"committed");assert.equal(written.receipt.sha256,hash(Buffer.from("changed")));assert.equal(s.state.puts,1);
    assert.equal(JSON.stringify(written).includes("private-"),false);
    assert.equal(operations.filter(op=>op==="admit").length,1);assert.equal(operations.filter(op=>op==="finish").length,1);
    const calls=s.state.calls.length;revoked=true;
    assert.equal((await fetch(path(read,"read"),{headers})).status,403);assert.equal(s.state.calls.length,calls);
    assert.equal((await fetch(path(read,"read"),{headers:{...headers,cookie:"x=1"}})).status,403);assert.equal(s.state.calls.length,calls);
  } finally {await new Promise<void>(resolve=>broker.close(()=>resolve()));await new Promise<void>(resolve=>da.close(()=>resolve()));await s.close();}
});
async function address(server:any) {
  await new Promise<void>(resolve=>server.listen(0,"127.0.0.1",resolve));
  return `http://127.0.0.1:${server.address().port}/`;
}
async function seam() {
  const state={body:Buffer.from(initial),etag:"v1",owner:"owner",calls:[] as string[],puts:0,
    range:undefined as string | undefined,race:false,loseResponse:false,oversize:false,foreignEndpoint:false,exists:true,admissions:0,
    token:"private-machine-token",putChecksum:undefined as string | undefined,omitPutEtag:false};
  let dataOrigin="";
  const data=createServer(async(request,response)=>{
    assert.equal(request.headers["x-access-token"],state.token);
    if(request.method==="GET") {
      assert.equal(request.headers["x-reva-transfer"],"private-download-ticket");
      const body=state.oversize?Buffer.alloc(initial.length+1):state.body;
      state.range=request.headers.range;
      if(state.range==="bytes=0-3") {
        response.writeHead(206,{"content-range":`bytes 0-3/${body.length}`,"content-length":"4"});response.end(body.subarray(0,4));
      } else { response.writeHead(200);response.end(body); }
      if(state.race)state.etag="v-race";
      return;
    }
    assert.equal(request.method,"PUT");assert.equal(request.headers["x-reva-transfer"],"private-upload-ticket");
    const chunks:Buffer[]=[];for await(const chunk of request)chunks.push(Buffer.from(chunk));
    state.puts++;state.body=Buffer.concat(chunks);state.etag="v2";state.exists=true;
    if(state.loseResponse){response.destroy();return;}
    const resHeaders: Record<string, string> = {};
    if (state.putChecksum !== undefined) {
      resHeaders["oc-checksum"] = state.putChecksum;
      if (!state.omitPutEtag) resHeaders["etag"] = state.etag;
    }
    response.writeHead(200, resHeaders);response.end();
  });
  dataOrigin=await address(data);
  const cs3=http2();
  cs3.on("stream",(stream,headers)=>{
    const method=String(headers[":path"]).split("/").pop()!;state.calls.push(method);
    const input:Buffer[]=[];stream.on("data",chunk=>input.push(Buffer.from(chunk)));
    stream.on("end",()=>{
      let result:Buffer;
      const status=field(1,Buffer.from([8,1]));
      if(method==="Authenticate") {
        const body=fields(Buffer.concat(input).subarray(5));
        assert.equal(text(body,2),"machine");assert.equal(text(body,3),"userid:owner");
        const user=Buffer.concat([field(1,Buffer.concat([field(1,"realm"),field(2,"owner"),Buffer.from([24,1])])),field(2,subject)]);
        result=Buffer.concat([status,field(3,state.token),field(4,user)]);
      } else {
        assert.equal(headers["x-access-token"],state.token);
        if(method==="Stat") {
          const reference=nested(fields(Buffer.concat(input).subarray(5)),2);
          const parent=text(reference,2)==="." && state.calls.includes("Authenticate") && !state.exists;
          result=state.exists||parent?Buffer.concat([status,field(3,Buffer.concat([
            field(3,Buffer.concat([field(1,id.storage),field(2,id.opaque),field(3,id.space)])),
            number(2,1),field(5,state.etag),field(6,"text/plain"),field(18,"sample.txt"),number(10,parent?0:state.body.length),field(11,field(2,state.owner))]))]):field(1,Buffer.from([8,6]));
        } else if(method==="InitiateFileDownload") {
          result=Buffer.concat([status,field(3,Buffer.concat([field(2,"spaces"),field(3,state.foreignEndpoint?"http://foreign.invalid/file":dataOrigin+"file"),field(4,"private-download-ticket")]))]);
        } else {
          assert.equal(method,"InitiateFileUpload");
          const body=fields(Buffer.concat(input).subarray(5));
          const entry=nested(nested(body,1),1);
          assert.equal(text(entry,1),"Upload-Length");assert.equal(text(nested(entry,2),1),"plain");
          if(body.get(3)!==1)assert.equal(text(body,4),state.etag);
          const protocol=(name:string)=>field(3,Buffer.concat([field(2,name),field(3,dataOrigin+"file"),field(5,"private-upload-ticket")]));
          result=Buffer.concat([status,protocol("tus"),protocol("simple")]);
        }
      }
      const frame=Buffer.alloc(5);frame.writeUInt32BE(result.length,1);
      stream.respond({":status":200,"content-type":"application/grpc"},{waitForTrailers:true});
      stream.on("wantTrailers",()=>stream.sendTrailers({"grpc-status":"0"}));stream.end(Buffer.concat([frame,result]));
    });
  });
  const config={gatewayUrl:await address(cs3),dataOrigin,serviceAccountId:"unused",serviceAccountSecret:"unused",machineAuthKey:"private-machine-key"};
  return {state,config,close:async()=>{await new Promise<void>(resolve=>cs3.close(()=>resolve()));await new Promise<void>(resolve=>data.close(()=>resolve()));}};
}

test("private read checks identity, mapped owner, exact resource and version across real HTTP/2 and HTTP",async()=>{
  const s=await seam();let checks=0;
  try {
    const result=await readGrantedFile(s.config,async()=>{checks++;return grant;});
    assert.deepEqual(result.bytes,initial);assert.equal(result.receipt.sha256,hash(initial));
    assert.deepEqual(s.state.calls,["Authenticate","Stat","InitiateFileDownload","Stat"]);assert.equal(checks,6);
    s.state.owner="foreign";
    await assert.rejects(readGrantedFile(s.config,async()=>grant),/file_metadata_mismatch/);
  } finally{await s.close();}
});
test("read refuses foreign space before authentication, then refuses version races, oversize streams and foreign tickets",async()=>{
  const s=await seam();
  try {
    await assert.rejects(readGrantedFile(s.config,async()=>({...grant,personalSpaceId:"foreign$space"})),/file_authority_invalid/);
    assert.equal(s.state.calls.length,0);
    s.state.race=true;await assert.rejects(readGrantedFile(s.config,async()=>grant),/file_version_changed/);
    s.state.race=false;s.state.etag="v1";s.state.oversize=true;
    await assert.rejects(readGrantedFile(s.config,async()=>grant),/file_size_limit/);
    s.state.oversize=false;s.state.foreignEndpoint=true;
    await assert.rejects(readGrantedFile(s.config,async()=>grant),/file_endpoint_invalid/);
  } finally{await s.close();}
});
test("one admitted conditional write verifies bytes and version; lost response stays unknown without retry",async()=>{
  for(const loseResponse of [false,true]){
    const s=await seam();s.state.loseResponse=loseResponse;
    const bytes=Buffer.from("admitted output"), authorization={...grant,mode:"replace" as const,size:bytes.length};
    try {
      const result=await commitGrantedFile(s.config,bytes,async payload=>{
        s.state.admissions++;assert.deepEqual(payload,{size:bytes.length,sha256:hash(bytes)});return authorization;
      },async()=>authorization);
      assert.equal(result.state,loseResponse?"unknown":"committed");assert.equal(s.state.puts,1);assert.equal(s.state.admissions,1);
      assert.deepEqual(s.state.body,bytes);
      if(result.state==="committed")assert.equal(result.receipt.sha256,hash(bytes));
      if(loseResponse)assert.equal(s.state.calls.filter(v=>v==="Stat").length,1);
    }finally{await s.close();}
  }
});
test("stop or changed authority after admission cannot perform a PUT",async()=>{
  const s=await seam();let checks=0;const bytes=Buffer.from("output");
  const authorization={...grant,mode:"replace" as const,size:bytes.length};
  try {
    const result=await commitGrantedFile(s.config,bytes,async()=>authorization,async()=>{
      checks++;if(checks>=3)throw Error("stopped");return authorization;
    });
    assert.equal(result.state,"unknown");assert.equal(s.state.puts,0);
    const changed=await commitGrantedFile(s.config,bytes,async()=>authorization,async()=>({...authorization,userId:"foreign"}));
    assert.equal(changed.state,"unknown");assert.equal(s.state.puts,0);
  }finally{await s.close();}
});
test("create admits only a leaf and missing target; existing targets cannot be overwritten",async()=>{
  const s=await seam();const bytes=Buffer.from("created");
  const authorization={...grant,mode:"create" as const,etag:null,size:bytes.length,leafName:"new.txt"};
  try {
    assert.equal((await commitGrantedFile(s.config,bytes,async()=>authorization,async()=>authorization)).state,"conflict");
    assert.equal(s.state.puts,0);s.state.exists=false;
    s.state.owner="foreign";
    assert.equal((await commitGrantedFile(s.config,bytes,async()=>authorization,async()=>authorization)).state,"unknown");
    assert.equal(s.state.puts,0);s.state.owner="owner";
    const result=await commitGrantedFile(s.config,bytes,async()=>authorization,async()=>authorization);
    assert.equal(result.state,"committed");assert.equal(s.state.puts,1);
    await assert.rejects(commitGrantedFile(s.config,bytes,async()=>({...authorization,leafName:"../escape"}),async()=>authorization),/file_authority_invalid/);
  }finally{await s.close();}
});

test("DA-bound service retains a lost finish as unknown and never retries admission or upload",async()=>{
  const s=await seam(), bytes=Buffer.from("output"), artifactId=randomUUID(), admissionId=randomUUID();
  const grantId=randomUUID(), invocationId=randomUUID(), operations:string[]=[];
  try {
    const result=await writeTaskFile(s.config,async input=>{
      operations.push(String(input.operation));
      assert.equal(input.grantId,grantId);assert.equal(input.invocationId,invocationId);
      assert.equal(input.artifactId,artifactId);
      if(input.operation==="finish")throw Error("lost database reply");
      return {state:"active",artifactId,admissionId,authorization:{...grant,mode:"replace",size:bytes.length}};
    },grantId,invocationId,artifactId,bytes);
    assert.deepEqual(result,{state:"unknown",artifactId});
    assert.equal(s.state.puts,1);assert.equal(operations.filter(x=>x==="admit").length,1);
    assert.equal(operations.filter(x=>x==="finish").length,1);
  } finally {await s.close();}
});

test("actual SQL authority crosses private CS3/data bytes and durably retains known and unknown effects",{
  skip: !process.env.ATUM_TASK_FILE_TEST_PORT,
},async()=>{
  const port=process.env.ATUM_TASK_FILE_TEST_PORT!;
  assert.match(port,/^[0-9]{1,5}$/);
  const pg=process.env.ATUM_TASK_FILE_PSQL ?? "/opt/homebrew/opt/postgresql@17/bin/psql";
  assert.equal(process.env.ATUM_TASK_FILE_TEST_DATABASE,"task_files");
  const sql=(input:string)=>execFileSync(pg,["-X","-q","-At","-h","127.0.0.1","-p",port,"-d","task_files","-v","ON_ERROR_STOP=1"],
    {input,encoding:"utf8",maxBuffer:1024*1024});
  // Refuse before writing fixtures unless the runner created this disposable cluster.
  assert.equal(sql("select current_setting('atum.cloud_native_test',true);").trim(),"true");
  const seed=readFileSync(new URL("../../../scripts/cloud-file-test-fixture.sql",import.meta.url),"utf8");
  const seeded=sql("begin; select set_config('f.cs3_owner','owner',true); select set_config('f.personal_space','storage$space',true);\n"+seed+
    "\nselect jsonb_build_object('owner',current_setting('f.owner'),'agent',current_setting('f.agent'),'executor',current_setting('f.executor'),'invocation',current_setting('f.invocation')); commit;");
  const facts=JSON.parse(seeded.trim().split("\n").at(-1)!);
  const literal=(value:unknown)=>"'"+JSON.stringify(value).replaceAll("'","''")+"'::jsonb";
  const operation=async(input:Record<string,unknown>)=>JSON.parse(sql("set role service_role; select atum.cloud_controller_file_operation("+
    "'16100000-0000-4000-8000-000000000001',repeat('c',64),'"+facts.executor+"',"+literal(input)+");").trim());
  const issue=(mode:string,etag:string,size:number)=>JSON.parse(sql("set role service_role; select atum.cloud_file_grant_issue('"+facts.owner+"',"+
    literal({requestId:randomUUID(),agentPrincipal:facts.agent,roomId:"!files:test",eventId:"$files",mode,resource:id,etag,size})+");").trim()).grantId;
  const s=await seam();
  try {
    const read=await readTaskFile(s.config,operation,issue("read","v1",initial.length),facts.invocation);
    assert.deepEqual(read.bytes,initial);assert.equal(read.receipt.sha256,hash(initial));
    const output=Buffer.from("real authority output"), artifactId=randomUUID();
    const writeGrant=issue("replace","v1",100);
    // Two real authority transactions race for this one write grant. Hold the
    // winner after admission and observe the loser waiting on its owner fence.
    const concurrentAdmission=async(input:Record<string,unknown>)=>{
      if(input.operation!=="admit")return operation(input);
      const args=["-X","-q","-At","-h","127.0.0.1","-p",port,"-d","task_files","-v","ON_ERROR_STOP=1"];
      const query=(value:Record<string,unknown>)=>"select atum.cloud_controller_file_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'"+facts.executor+"',"+literal(value)+");";
      const run=promisify(execFile);
      const first=run(pg,[...args,"-c","begin; set statement_timeout='8s'; set application_name='file_admit_first'; set role service_role; "+query(input)+"select pg_sleep(2); commit;"],{maxBuffer:1024*1024});
      const until=Date.now()+4000;
      while(sql("select count(*) from pg_stat_activity where application_name='file_admit_first' and wait_event='PgSleep';").trim()!=="1") {
        assert.ok(Date.now()<until,"first file admission must reach held-lock barrier");await pause(20);
      }
      const second=run(pg,[...args,"-c","set statement_timeout='8s'; set application_name='file_admit_second'; set role service_role; "+query({...input,artifactId:randomUUID()})],{maxBuffer:1024*1024})
        .then(()=>({rejected:false,stderr:""}),error=>({rejected:true,stderr:String(error.stderr)}));
      const waitUntil=Date.now()+1000;
      while(sql("select count(*) from pg_stat_activity where application_name='file_admit_second' and wait_event_type='Lock';").trim()!=="1") {
        assert.ok(Date.now()<waitUntil,"second file admission must wait for the same owner fence");await pause(20);
      }
      const [winner,loser]=await Promise.all([first,second]);
      assert.equal(loser.rejected,true);assert.match(loser.stderr,/matrix_conflict/);
      assert.equal(sql("select count(*) from atum_private.cloud_artifacts where grant_id='"+writeGrant+"';").trim(),"1");
      assert.equal(sql("select consumed_at is not null from atum_private.cloud_file_grants where id='"+writeGrant+"';").trim(),"t");
      const admission=JSON.parse(winner.stdout.trim().split("\n").find(line=>line.startsWith("{"))!);
      assert.equal(admission.state,"active");return admission;
    };
    const write=await writeTaskFile(s.config,concurrentAdmission,writeGrant,facts.invocation,artifactId,output);
    assert.equal(write.state,"committed");assert.equal(write.receipt?.sha256,hash(output));
    assert.equal(s.state.puts,1);assert.deepEqual(s.state.body,output);
    assert.equal(sql("select state from atum_private.cloud_artifacts where id='"+artifactId+"';").trim(),"committed");
    s.state.loseResponse=true;
    const unknownId=randomUUID();
    const unknown=await writeTaskFile(s.config,operation,issue("replace","v2",100),facts.invocation,unknownId,Buffer.from("lost response output"));
    assert.equal(unknown.state,"unknown");assert.equal(s.state.puts,2);
    assert.equal(sql("select state from atum_private.cloud_artifacts where id='"+unknownId+"';").trim(),"unknown");
    const readGrant=issue("read","v2",s.state.body.length);
    sql("set role service_role; select atum.cloud_stop_turn('"+facts.owner+"','"+facts.agent+"','!files:test','$files');");
    const calls=s.state.calls.length;
    await assert.rejects(readTaskFile(s.config,operation,readGrant,facts.invocation),/file_grant_revoked/);
    assert.equal(s.state.calls.length,calls);
  } finally {await s.close();}
});

test("forwarding reuses machine custody for live metadata and one exact HTTP range", async () => {
  const s = await seam();
  try {
    const reader = await personalFileReader(s.config, { userId: "owner", username: subject, resource: id });
    assert.deepEqual(await reader.stat(), { name: "sample.txt", size: initial.length, etag: "v1", contentType: "text/plain" });
    let checked = false;
    const result = await reader.download("bytes=0-3", AbortSignal.timeout(2_000), async () => { checked = true; });
    assert.equal(checked, true);
    assert.equal(result.status, 206);
    assert.equal(await result.text(), "appr");
    assert.equal(s.state.range, "bytes=0-3");
    assert.equal(s.state.puts, 0);
    assert.deepEqual(s.state.calls, ["Authenticate", "Stat", "InitiateFileDownload"]);
    s.state.owner = "foreign";
    assert.equal(await reader.stat(), null);
  } finally { await s.close(); }
});

test("a PUT checksum without a version requires readback of the statted file", async () => {
  const s = await seam();
  const bytes = Buffer.from("versioned upload");
  s.state.omitPutEtag = true;
  s.state.putChecksum = `SHA256:${hash(bytes)}`;
  s.state.race = true;
  const authorization: FileAuthorization = { ...grant, mode: "replace", size: bytes.length };
  try {
    const result = await commitGrantedFile(s.config, bytes, async () => authorization, async () => authorization);
    assert.equal(result.state, "unknown");
    assert.equal(s.state.calls.filter(c => c === "InitiateFileDownload").length, 1);
  } finally { await s.close(); }
});

test("S8: commitGrantedFile skips full-file re-download on verified oc-checksum, fails closed on mismatch, and caches JWT CS3 sessions", async () => {
  const s = await seam();
  const payloadJwt = Buffer.from(JSON.stringify({ exp: Math.floor(Date.now() / 1000) + 600 })).toString("base64url");
  s.state.token = `hdr.${payloadJwt}.sig`;
  const bytes = Buffer.from("verified upload without redownload");
  const expectedSha = hash(bytes);
  s.state.putChecksum = `SHA256:${expectedSha}`;
  const authorization: FileAuthorization = { ...grant, mode: "replace", size: bytes.length };
  try {
    const first = await commitGrantedFile(s.config, bytes, async () => authorization, async () => authorization);
    assert.equal(first.state, "committed");
    if (first.state === "committed") assert.equal(first.receipt.sha256, expectedSha);
    assert.equal(s.state.calls.filter(c => c === "InitiateFileDownload").length, 0);
    assert.equal(s.state.calls.filter(c => c === "Authenticate").length, 1);

    // Second op reuses cached JWT CS3 session (zero additional Authenticate RPCs).
    const readBack = await readGrantedFile(s.config, async () => ({ ...grant, etag: "v2", size: bytes.length, mode: "read" }));
    assert.deepEqual(readBack.bytes, bytes);
    assert.equal(s.state.calls.filter(c => c === "Authenticate").length, 1);

    // Mismatched oc-checksum fails closed as unknown without trusting the upload.
    s.state.putChecksum = `SHA256:${"0".repeat(64)}`;
    const mismatchAuth: FileAuthorization = { ...grant, etag: "v2", mode: "replace", size: bytes.length };
    const mismatch = await commitGrantedFile(s.config, bytes, async () => mismatchAuth, async () => mismatchAuth);
    assert.equal(mismatch.state, "unknown");
  } finally { await s.close(); }
});
