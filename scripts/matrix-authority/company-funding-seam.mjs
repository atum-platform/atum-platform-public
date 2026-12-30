#!/usr/bin/env node
// Isolated loopback SQL proof, including real native HTTP -> MAS -> service SQL.
// Synthetic financial records stay immutable until the disposable DB is destroyed.
// No live payment, Matrix room, model or cloud execution is involved.
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import pg from 'pg';
import { setTimeout as delay } from 'node:timers/promises';
import { matrixDomainHandler, matrixRpcError } from '../../apps/shell/src/lib/matrix-authority.ts';
import { matrixCompanyWorkspace } from '../../apps/shell/src/lib/matrix-company-workspace.ts';

const databaseUrl = process.env.ATUM_COMPANY_PROOF_DATABASE_URL;
assert.ok(databaseUrl, 'Explicitly disposable ATUM_COMPANY_PROOF_DATABASE_URL required');
assert.ok(['localhost','127.0.0.1','[::1]'].includes(new URL(databaseUrl).hostname), 'loopback only');
const db = new pg.Client({connectionString:databaseUrl,statement_timeout:10_000});
const second = new pg.Client({connectionString:databaseUrl,statement_timeout:10_000});
const nonce=randomUUID(), issuer=`https://funding-seam.invalid/${nonce}`;
const query=async (sql,args=[]) => (await db.query(sql,args)).rows[0]?.r;
await db.connect();
try {
  await second.connect();
  const people=[];
  for(const subject of ['ceo','employee','other-ceo','non-roster-admin']) {
    people.push(await query('select atum.matrix_resolve_principal($1,$2) r',[issuer,subject]));
  }
  const [ceo,employee,other,admin]=people;
  await db.query('set role service_role');
  await second.query('set role service_role');
  const allowed={matrix_resolve_principal:['p_issuer','p_subject'],company_workspace_command:['p_actor','p_operation','p_company','p_input'],
    company_wallet:['p_actor','p_company'],company_funding_configure:['p_actor','p_company','p_request','p_enabled','p_task_limit']};
  const rpc=async (name,args) => {
    assert.ok(Object.hasOwn(allowed,name),'HTTP cannot enter personal provisioning or trusted financial actions');
    assert.deepEqual(Object.keys(args),allowed[name]);
    try { return await query(`select atum.${name}(${allowed[name].map((_,i)=>`$${i+1}`).join(',')}) r`,Object.values(args)); }
    catch(error) { throw matrixRpcError(error); }
  };
  const handle=matrixDomainHandler({issuer,nativeClientId:'company-native'}, {
    async introspect(token) { const person=people.find(p=>p.subject===token); return {
      active:!!person,sub:person?.subject,client_id:'company-native',token_type:'access_token',scope:'openid',
      nbf:Date.now()/1000-5,exp:Date.now()/1000+60}; },
    async session(){throw new Error('no executor/session creation');},async agentUser(){throw new Error('no agent provision');},
    async userStatus(){throw new Error('no personal agent operation');},
  },rpc,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,matrixCompanyWorkspace(rpc,true,true));
  const call=async (actor,action,company,body,headers={}) => {
    const response=await handle(new Request('https://funding-seam.invalid/api/matrix/v1/companies',{
      method:['list','read','wallet'].includes(action)?'GET':'POST',
      headers:{authorization:`Bearer ${actor.subject}`,...(body?{'content-type':'application/json'}:{}),...headers},
      ...(body?{body:JSON.stringify(body)}:{}),
    }),{kind:'company',action,...(company?{id:company}:{})});
    return {status:response.status,body:await response.json()};
  };
  const mutate=(actor,action,company,body) => call(actor,action,company,{requestId:randomUUID(),...body});
  const company=(await mutate(ceo,'create',undefined,{displayName:'Funding company one'})).body.company.id;
  let projectView=(await mutate(ceo,'create-project',company,{displayName:'Funded project'})).body;
  const project=projectView.projects[0].id;
  const invitation=async (actor,role) => {
    assert.equal((await mutate(ceo,'invite',company,{memberPrincipal:actor.principal,role})).status,200);
    const pending=(await call(actor,'list')).body.invitations.find(i=>i.companyId===company);
    assert.equal((await mutate(actor,'accept',company,{invitationId:pending.id})).status,200);
  };
  await invitation(employee,'member'); await invitation(admin,'admin');
  projectView=(await mutate(ceo,'project-member',company,{projectId:project,memberPrincipal:employee.principal,included:true})).body;
  let generation=projectView.company.authorityGeneration;
  const untouched=await call(ceo,'wallet',company);
  assert.equal(untouched.status,200);
  // 0395: the first admitted human member's private Chief of Staff pair creates the default
  // funding policy (default automatic; the wallet still starts at zero). This proof runs as
  // service_role, which cannot read atum_private, so it checks the route's own projection.
  const untouchedFunding=untouched.body.funding;
  if (untouchedFunding.revision===0) assert.deepEqual(untouchedFunding,{enabled:false,taskLimit:null,revision:0});
  else assert.equal(untouchedFunding.revision===1&&untouchedFunding.enabled===true&&
    Number.isSafeInteger(untouchedFunding.taskLimit)&&untouchedFunding.taskLimit>0,true,'the 0395 default policy is enabled at revision 1');
  assert.equal(untouched.body.balances.available,0);
  assert.equal((await call(employee,'wallet',company)).status,403);
  assert.equal((await call(other,'wallet',company)).status,403);
  assert.equal((await call(ceo,'wallet',company,undefined,{cookie:'forged=true'})).status,403);
  assert.equal((await mutate(ceo,'funding',company,{enabled:true,taskLimit:100,payer:ceo.principal})).status,400);
  const configured={requestId:randomUUID(),enabled:true,taskLimit:100};
  assert.equal((await call(ceo,'funding',company,configured)).status,200);
  assert.equal((await call(ceo,'funding',company,configured)).body.funding.revision,untouched.body.funding.revision+1);
  assert.equal((await call(ceo,'funding',company,{...configured,taskLimit:99})).status,409);
  const reserve=(client,actor,companyId,projectId,audience,request,amount) => client.query(
    'select atum.company_funding_reserve($1,$2,$3,$4,$5,$6) r',[actor,companyId,projectId,audience,request,amount]);
  // A funded employee cannot rescue an empty company wallet.
  await query('select ledger.topup($1,100,$2,$3) r',[ceo.principal,`employee-${nonce}`,`employee-${nonce}`]);
  await assert.rejects(reserve(db,ceo.principal,company,project,generation,randomUUID(),60),/ledger_insufficient_protons/);
  const creditRequest=randomUUID();
  const credit=await query('select atum.company_funding_credit($1,100,$2,$3) r',[company,`payment-${nonce}`,creditRequest]);
  assert.equal(credit.principal,company);
  assert.deepEqual(await query('select atum.company_funding_credit($1,100,$2,$3) r',[company,`payment-${nonce}`,creditRequest]),credit);
  await assert.rejects(reserve(db,employee.principal,company,project,generation,randomUUID(),10),/matrix_denied/);
  await assert.rejects(reserve(db,admin.principal,company,project,generation,randomUUID(),10),/matrix_denied/);
  const companyTwo=(await mutate(other,'create',undefined,{displayName:'Funding company two'})).body.company.id;
  const otherProject=(await mutate(other,'create-project',companyTwo,{displayName:'Other project'})).body.projects[0].id;
  await assert.rejects(reserve(db,ceo.principal,company,otherProject,generation,randomUUID(),10),/matrix_denied/);
  const intent=randomUUID();
  const same=await Promise.all([reserve(db,ceo.principal,company,project,generation,intent,10),
    reserve(second,ceo.principal,company,project,generation,intent,10)]);
  const first=same[0].rows[0].r;
  assert.equal(first.reservationId,same[1].rows[0].r.reservationId,'exact concurrent retry makes one hold');
  assert.equal(first.payer,company);
  await assert.rejects(reserve(db,ceo.principal,company,project,generation,intent,11),/matrix_request_conflict/);
  const changed=(await mutate(ceo,'create-project',company,{displayName:'Another project'})).body;
  const recovered=(await reserve(db,ceo.principal,company,project,generation,intent,10)).rows[0].r;
  assert.equal(recovered.reservationId,first.reservationId,'a lost reply keeps its immutable id after C1 changes');
  assert.equal(recovered.state,'revoked','recovery cannot authorize a stale audience');
  await assert.rejects(query('select atum.company_funding_check($1) r',[first.reservationId]),/matrix_denied/);
  await query('select atum.company_funding_settle($1,0) r',[first.reservationId]);
  generation=changed.company.authorityGeneration;
  // A committed disable must serialize ahead of a reserve waiting on its row.
  const blockedPid=await query('select pg_backend_pid() r');
  await second.query('begin');
  await second.query('select atum.company_funding_configure($1,$2,$3,false,100)',[ceo.principal,company,randomUUID()]);
  const deniedReserve=reserve(db,ceo.principal,company,project,generation,randomUUID(),10);
  const deniedResult=assert.rejects(deniedReserve,/matrix_denied/);
  let blocked=false;
  for(let i=0;i<250;i++) {
    blocked=(await second.query("select exists(select 1 from pg_locks where pid=$1 and not granted and locktype='transactionid') r",[blockedPid])).rows[0].r;
    if(blocked) break;
    await delay(20);
  }
  assert.ok(blocked,'reserve waits behind the policy update, not merely a sequential test');
  await second.query('commit');
  await deniedResult;
  assert.equal((await mutate(ceo,'funding',company,{enabled:true,taskLimit:100})).status,200);
  const raceRequests=[randomUUID(),randomUUID()];
  const race=await Promise.allSettled([reserve(db,ceo.principal,company,project,generation,raceRequests[0],60),
    reserve(second,ceo.principal,company,project,generation,raceRequests[1],60)]);
  assert.equal(race.filter(r=>r.status==='fulfilled').length,1,'two parallel 60 holds cannot spend 100');
  assert.match(race.find(r=>r.status==='rejected').reason.message,/ledger_insufficient_protons/);
  const winner=race.find(r=>r.status==='fulfilled').value.rows[0].r;
  const winnerRequest=raceRequests[race.findIndex(r=>r.status==='fulfilled')];
  assert.equal((await query('select atum.company_funding_check($1) r',[winner.reservationId])).state,'reserved');
  assert.equal((await call(ceo,'wallet',company)).body.balances.available,40);
  assert.equal((await mutate(ceo,'funding',company,{enabled:false,taskLimit:100})).status,200);
  await assert.rejects(query('select atum.company_funding_check($1) r',[winner.reservationId]),/matrix_denied/);
  const revoked=(await reserve(db,ceo.principal,company,project,generation,winnerRequest,60)).rows[0].r;
  assert.equal(revoked.reservationId,winner.reservationId);
  assert.equal(revoked.state,'revoked','policy revocation keeps recovery separate from admission');
  assert.equal((await call(ceo,'funding',company,configured)).body.funding.enabled,false,'old consent replay cannot reenable spending');
  // Existing holds settle financially even after the company principal is suspended.
  await db.query('reset role');
  await db.query("update atum.principals set state='suspended' where id=$1",[company]);
  await db.query('set role service_role');
  assert.deepEqual(await query('select atum.company_funding_credit($1,100,$2,$3) r',[company,`payment-${nonce}`,creditRequest]),credit,
    'verified credit response replay remains available after suspension');
  const settled=await query('select atum.company_funding_settle($1,20) r',[winner.reservationId]);
  assert.equal(settled.state,'closed'); assert.equal(settled.charged,20);
  assert.deepEqual(await query('select atum.company_funding_settle($1,20) r',[winner.reservationId]),settled);
  await assert.rejects(query('select atum.company_funding_settle($1,21) r',[winner.reservationId]),/matrix_request_conflict/);
  assert.equal((await query('select ledger.balances($1) r',[ceo.principal])).available,100,'employee balance never pays company work');
  await assert.rejects(query('select ledger.hold($1,1,\'usage\',$2) r',[company,randomUUID()]),/ledger_unknown_principal/);
  await assert.rejects(query('select * from atum_private.company_funding_reservations'),/permission denied/);
  await db.query('reset role');
  assert.equal(await query('select not exists(select 1 from ledger.holds where principal=any($1::uuid[])) r',[[ceo.principal,employee.principal,admin.principal]]),true);
  assert.equal(await query('select not exists(select 1 from ledger.principal_accounts where principal=any($1::uuid[])) r',[[employee.principal,admin.principal]]),true);
  assert.equal(await query("select bool_and(ok) r from ledger.check_invariants() where check_name<>'holds_resolved_within_1h'"),true);
  console.log('COMPANY_FUNDING_SEAM_OK: authenticated admin HTTP, service-only real ledger credit, company-only payer, same-intent replay, concurrent insufficient funds, explicit policy revocation, post-suspension settlement; no live cloud/Matrix/payment proof');
} finally {
  await second.end(); await db.end();
}
