import test from 'node:test';
import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {randomUUID} from 'node:crypto';
import {once} from 'node:events';
import {mkdtempSync, readFileSync, rmSync, writeFileSync} from 'node:fs';
import {createServer} from 'node:https';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import type {TLSSocket} from 'node:tls';
import {bridgeHeader, bridgeVersion} from './connection-device-flow.ts';
import type {ConnectionRpc} from './connection-receipts.ts';
import {startConnectionServices} from './connection-startup.ts';
import {POST} from '../app/api/host/stop/route.ts';

interface StoredReceipt {
  fingerprint: unknown;
  attempt: string;
  sealed?: string;
}

test('Shell schedule Stop verifies authority, forwards the exact tuple over mTLS and replays terminal receipts', async t => {
  const owner = randomUUID(), agent = randomUUID(), computer = randomUUID(), incarnation = randomUUID();
  const body = {agent,requestId:randomUUID(),source:{kind:'schedule',job:'fixture-job',execution:'fixture-execution'}};
  const dir = mkdtempSync(join(tmpdir(),'shell-schedule-stop-'));
  const key = join(dir,'key.pem'), cert = join(dir,'cert.pem'), credential = join(dir,'credential');
  t.after(()=>rmSync(dir,{recursive:true,force:true}));
  execFileSync('openssl',['req','-x509','-newkey','rsa:2048','-nodes','-keyout',key,'-out',cert,
    '-days','1','-subj','/CN=localhost','-addext','subjectAltName=DNS:localhost'],{stdio:'ignore'});
  writeFileSync(credential,'synthetic_shell_credential_1234567890',{mode:0o600});

  const received: unknown[] = [];
  const reply = (state: string, requestId = body.requestId) => ({
    ok:state!=='unavailable', requestId, state, cancelled:state==='interrupted', interrupted:state==='interrupted',
  });
  let hostResponse = {status:200,body:reply('pending') as object};
  const server = createServer({cert:readFileSync(cert),key:readFileSync(key),ca:readFileSync(cert),
    requestCert:true,rejectUnauthorized:true},async(request,response)=>{
    const chunks: Buffer[] = [];
    for await (const chunk of request) chunks.push(Buffer.from(chunk));
    received.push({
      method:request.method, path:request.url, contract:request.headers[bridgeHeader.toLowerCase()],
      authorized:(request.socket as TLSSocket).authorized, bearer:request.headers.authorization,
      cookie:request.headers.cookie, body:JSON.parse(Buffer.concat(chunks).toString()),
    });
    response.writeHead(hostResponse.status,{[bridgeHeader]:bridgeVersion});
    response.end(JSON.stringify(hostResponse.body));
  });
  server.listen(0,'127.0.0.1');
  await once(server,'listening');
  t.after(()=>new Promise<void>(resolve=>server.close(()=>resolve())));
  const url = `https://localhost:${(server.address() as {port:number}).port}`;

  const rows = new Map<unknown,StoredReceipt>();
  let runtime: unknown = {owner,agent,computer,incarnation,runtime:'hermes'};
  const rpc: ConnectionRpc = async (name, args) => {
    if (name==='agent_runtime_host_enrollments') return [{computer,incarnation,owners:[owner],digest:'a'.repeat(64)}];
    assert.equal(name,'shell_connection_receipt');
    assert.equal(args.p_owner,owner);
    const row = rows.get(args.p_key);
    if (row && row.fingerprint!==args.p_fingerprint) return {state:'conflict'};
    if (args.p_action==='claim') {
      if (row?.sealed) return {state:'completed',sealed:row.sealed};
      if (row && !args.p_retry) return {state:'pending'};
      const attempt = randomUUID();
      rows.set(args.p_key,{fingerprint:args.p_fingerprint,attempt});
      return {state:'claimed',attempt};
    }
    if (!row || row.attempt!==args.p_attempt) return false;
    if (args.p_action==='release') return rows.delete(args.p_key);
    assert.equal(args.p_action,'finish');
    assert.match(String(args.p_sealed),/^v1\./);
    row.sealed = String(args.p_sealed);
    return true;
  };

  assert.equal(startConnectionServices(rpc,{
    runtime:async()=>{if (runtime instanceof Error) throw runtime; return runtime;},
    identities:async()=>{throw new Error('unexpected Matrix identity read');},
    roomEvent:async()=>{throw new Error('unexpected Matrix event read');},
    roomState:async()=>{throw new Error('unexpected Matrix room read');},
  },{
    ATUM_HOST_BRIDGE_URL:url, ATUM_G14_URL:url, ATUM_HOST_BRIDGE_CA_FILE:cert,
    ATUM_SHELL_MTLS_CERT_FILE:cert, ATUM_SHELL_MTLS_KEY_FILE:key, ATUM_SHELL_BRIDGE_CREDENTIAL_FILE:credential,
    ATUM_PROVIDER_CONNECTION_SEALING_KEY:Buffer.alloc(32,7).toString('base64url'),
  },async request=>request.headers.get('authorization')==='Bearer fixture-owner' ? owner : ''),true);
  async function send(input: unknown = body, bearer = 'fixture-owner') {
    const response = await POST(new Request('https://shell.test/api/host/stop',{
      method:'POST',headers:{[bridgeHeader]:bridgeVersion,authorization:`Bearer ${bearer}`,cookie:'synthetic=cookie'},
      body:JSON.stringify(input),
    }));
    assert.equal(response.headers.get('cache-control'),'no-store');
    return {status:response.status,body:await response.json()};
  }

  assert.equal((await send(body,'fixture-foreign')).status,401);
  for (const invalid of [
    {...body,owner}, {...body,agent:[agent]}, {...body,requestId:[body.requestId]}, {...body,operationId:'slot'},
    {...body,source:{...body.source,room:'!room:test',event:'$event'}},
    {...body,source:{...body.source,execution:'invalid:execution'}},
    {...body,source:{...body.source,job:'x'.repeat(513)}},
    {...body,source:{kind:'schedule',job:body.source.job,scheduledAt:123}},
  ]) assert.equal((await send(invalid)).status,400);
  runtime = {owner,agent,computer,incarnation:randomUUID(),runtime:'hermes'};
  assert.equal((await send()).status,403);
  runtime = {owner:agent,agent,computer,incarnation,runtime:'hermes'};
  assert.equal((await send()).status,403);
  assert.deepEqual(received,[]);
  assert.equal(rows.size,0);

  runtime = new Error('fixture runtime unavailable');
  assert.deepEqual(await send(),{status:503,body:reply('unavailable')});
  assert.equal(rows.size,0);
  runtime = {owner,agent,computer,incarnation,runtime:'hermes'};
  assert.deepEqual(await send(),{status:200,body:reply('pending')});
  assert.deepEqual(received[0],{method:'POST',path:'/v1/shell/stop',contract:bridgeVersion,authorized:true,
    bearer:undefined,cookie:undefined,body:{owner,...body}});
  assert.equal((await send({...body,source:{...body.source,job:'other-job'}})).status,409);
  assert.equal((await send({...body,source:{...body.source,execution:'other-execution'}})).status,409);
  assert.equal((await send({...body,source:{room:'!room:test',event:'$turn'}})).status,409);
  const otherAgent = randomUUID();
  runtime = {owner,agent:otherAgent,computer,incarnation,runtime:'hermes'};
  assert.equal((await send({...body,agent:otherAgent})).status,409);
  runtime = {owner,agent,computer,incarnation,runtime:'hermes'};

  hostResponse = {status:200,body:reply('unknown')};
  const reordered = {source:{execution:body.source.execution,job:body.source.job,kind:'schedule'},
    requestId:body.requestId,agent};
  assert.deepEqual(await send(reordered),{status:200,body:reply('unknown')});
  hostResponse = {status:503,body:reply('unavailable')};
  assert.deepEqual(await send(),{status:503,body:reply('unavailable')});
  hostResponse = {status:403,body:{requestId:body.requestId,error:'stop_source_refused',detail:'private'}};
  assert.deepEqual(await send(),{status:403,body:{state:'refused',requestId:body.requestId}});

  for (const invalid of [
    reply('interrupted',randomUUID()), {...reply('interrupted'),cancelled:false},
    {...reply('finished'),interrupted:true}, {...reply('pending'),cancelled:true},
  ]) {
    hostResponse = {status:200,body:invalid};
    assert.deepEqual(await send(),{status:503,body:reply('unavailable')});
  }

  hostResponse = {status:200,body:reply('interrupted')};
  assert.deepEqual(await send(),{status:200,body:reply('interrupted')});
  const forwarded = received.length;
  assert.deepEqual(await send(),{status:200,body:reply('interrupted')});
  assert.equal(received.length,forwarded);
  for (const item of received) assert.deepEqual(item,received[0]);

  const finishedId = randomUUID();
  const finished = {...body,requestId:finishedId,source:{...body.source,execution:'finished-execution'}};
  hostResponse = {status:200,body:reply('finished',finishedId)};
  assert.deepEqual(await send(finished),{status:200,body:reply('finished',finishedId)});
  assert.deepEqual(await send(finished),{status:200,body:reply('finished',finishedId)});
  assert.equal(received.length,forwarded+1);
});
