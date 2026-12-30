#!/usr/bin/env node
// Real C1 HTTP -> MAS-native identity boundary -> service-role PostgreSQL.
// The MAS adapter is synthetic; no Matrix or model provider is contacted.
// Only exact random fixtures are cleaned; never reset a database here.
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import pg from 'pg';
import { matrixDomainHandler, matrixRpcError } from '../../apps/shell/src/lib/matrix-authority.ts';
import { matrixCompanyWorkspace } from '../../apps/shell/src/lib/matrix-company-workspace.ts';

const url = process.env.ATUM_COMPANY_PROOF_DATABASE_URL;
assert.ok(url, 'Supply an explicitly disposable ATUM_COMPANY_PROOF_DATABASE_URL');
assert.ok(['localhost','127.0.0.1','[::1]'].includes(new URL(url).hostname), 'loopback proof only');
const db = new pg.Client({connectionString:url,statement_timeout:10_000});
const second = new pg.Client({connectionString:url,statement_timeout:10_000});
const id = randomUUID(), issuer = `https://company-proof.invalid/${id}`;
const people = [], companies = [];
const query = async (sql,args=[]) => (await db.query(sql,args)).rows[0]?.r;
await db.connect();
try {
  await second.connect();
  for (const name of ['ceo','member','other-admin','stranger']) {
    people.push(await query('select atum.matrix_resolve_principal($1,$2) r',[issuer,`${name}-${id}`]));
  }
  const [ceo,member,admin,stranger] = people;
  await db.query('set role service_role');
  await second.query('set role service_role');
  const rpc = async (name,args) => {
    const allowed = {matrix_resolve_principal:['p_issuer','p_subject'],company_workspace_command:['p_actor','p_operation','p_company','p_input']};
    assert.ok(Object.hasOwn(allowed,name),'no personal provision, allowance, wallet or cloud call');
    assert.deepEqual(Object.keys(args),allowed[name]);
    try { return await query(`select atum.${name}(${allowed[name].map((_,i)=>`$${i+1}`).join(',')}) r`,Object.values(args)); }
    catch(error) { throw matrixRpcError(error); }
  };
  const handle = matrixDomainHandler({issuer,nativeClientId:'company-native'}, {
    async introspect(token) {
      const person = people.find(p=>p.subject===token);
      return {active:!!person,sub:person?.subject,client_id:'company-native',token_type:'access_token',scope:'openid',
        nbf:Date.now()/1000-5,exp:Date.now()/1000+60};
    },
    async session(){throw new Error('C1 must not create a session');},
    async agentUser(){throw new Error('C1 must not provision an agent');},
    async userStatus(){throw new Error('C1 does not operate an agent');},
  },rpc,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,matrixCompanyWorkspace(rpc,true));
  const call = async (person,action,company,input,headers={}) => {
    const response = await handle(new Request('https://company-proof.invalid/api/matrix/v1/companies',{
      method:['list','read'].includes(action)?'GET':'POST',
      headers:{authorization:`Bearer ${person.subject}`,...(input?{'content-type':'application/json'}:{}),...headers},
      ...(input?{body:JSON.stringify(input)}:{}),
    }),{kind:'company',action,...(company?{id:company}:{})});
    return {status:response.status,body:await response.json()};
  };
  const mutate = (person,action,company,input) => call(person,action,company,{requestId:randomUUID(),...input});
  const command = (client,actor,operation,company,input) => client.query(
    'select atum.company_workspace_command($1,$2,$3,$4) r',[actor,operation,company,input]);
  assert.deepEqual((await call(ceo,'list')).body,{schemaVersion:1,companies:[],invitations:[]});
  const createInput={requestId:randomUUID(),displayName:'Company One'};
  const created=await call(ceo,'create',undefined,createInput);
  assert.equal(created.status,200);
  const company=created.body.company.id; companies.push(company);
  assert.equal(created.body.company.role,'admin');
  const races=await Promise.all([command(db,ceo.principal,'create',null,createInput),command(second,ceo.principal,'create',null,createInput)]);
  assert.ok(races.every(r=>r.rows[0].r.company.id===company),'concurrent replay keeps one organization');
  assert.equal((await call(ceo,'create',undefined,{...createInput,displayName:'Changed'})).status,409);
  assert.equal((await mutate(ceo,'create',undefined,{displayName:'Forged',payer:ceo.principal})).status,400);
  assert.equal((await call(ceo,'read',company,undefined,{cookie:'legacy=session'})).status,403);
  assert.equal((await call(ceo,'read',company,undefined,{origin:'https://foreign.invalid'})).status,403);
  assert.equal((await mutate(ceo,'invite',company,{memberPrincipal:member.principal,role:'member'})).status,200);
  assert.equal((await call(member,'read',company)).status,403,'an invitation is not membership');
  const pending=(await call(member,'list')).body.invitations[0];
  assert.equal((await mutate(stranger,'accept',company,{invitationId:pending.id})).status,403);
  assert.equal((await mutate(member,'accept',company,{invitationId:pending.id})).status,200);
  assert.equal((await mutate(member,'create-project',company,{displayName:'Forbidden'})).status,403);
  assert.equal((await mutate(member,'invite',company,{memberPrincipal:stranger.principal,role:'admin'})).status,403);
  let snapshot=(await mutate(ceo,'create-project',company,{displayName:'Project One'})).body;
  const project=snapshot.projects[0].id;
  assert.equal(snapshot.projects[0].collaboration,'not_provisioned');
  assert.deepEqual((await call(member,'read',company)).body.projects,[],'company membership is not project audience');
  const stale=snapshot.company.authorityGeneration;
  snapshot=(await mutate(ceo,'project-member',company,{projectId:project,memberPrincipal:member.principal,included:true})).body;
  const authority = (actor,c,p,g) => query('select atum.company_project_authority($1,$2,$3,$4) r',[actor,c,p,g]);
  await assert.rejects(authority(member.principal,company,project,stale),/matrix_denied/);
  assert.deepEqual((await authority(member.principal,company,project,snapshot.company.authorityGeneration)).memberPrincipals.sort(),
    [ceo.principal,member.principal].sort());
  const other=(await mutate(stranger,'create',undefined,{displayName:'Company Two'})).body.company.id; companies.push(other);
  assert.equal((await mutate(stranger,'invite',other,{memberPrincipal:member.principal,role:'member'})).status,200);
  const invitation=(await call(member,'list')).body.invitations.find(i=>i.companyId===other);
  assert.equal((await mutate(member,'accept',other,{invitationId:invitation.id})).status,200);
  const otherProject=(await mutate(stranger,'create-project',other,{displayName:'Project Two'})).body.projects[0].id;
  assert.equal((await mutate(ceo,'project-member',company,{projectId:otherProject,memberPrincipal:member.principal,included:true})).status,404);
  await assert.rejects(authority(member.principal,other,project,snapshot.company.authorityGeneration),/matrix_denied/);
  assert.deepEqual((await call(member,'read',other)).body.projects,[],'a person in two companies carries no project grant');
  assert.equal((await mutate(ceo,'invite',company,{memberPrincipal:admin.principal,role:'admin'})).status,200);
  const adminInvite=(await call(admin,'list')).body.invitations[0];
  assert.equal((await mutate(admin,'accept',company,{invitationId:adminInvite.id})).status,200);
  snapshot=(await call(admin,'read',company)).body;
  assert.deepEqual(snapshot.projects,[],'admin management is not automatic project knowledge access');
  await assert.rejects(authority(admin.principal,company,project,snapshot.company.authorityGeneration),/matrix_denied/);
  const removed=await mutate(ceo,'remove-member',company,{memberPrincipal:member.principal});
  assert.equal(removed.status,200); assert.equal(removed.body.state,'revoking');
  assert.equal((await call(member,'read',company)).status,403);
  assert.equal((await mutate(member,'accept',company,{invitationId:pending.id})).status,403,'accept cannot resurrect removal');
  await assert.rejects(authority(member.principal,company,project,removed.body.authorityGeneration),/matrix_denied/);
  assert.deepEqual((await call(ceo,'read',company)).body.projects[0].memberPrincipals,[ceo.principal]);
  assert.equal((await mutate(ceo,'remove-member',company,{memberPrincipal:admin.principal})).status,200);
  assert.equal((await mutate(ceo,'remove-member',company,{memberPrincipal:ceo.principal})).status,409,'the owner must transfer ownership before leaving (company-workspace 1.3)');
  assert.equal((await mutate(ceo,'invite',company,{memberPrincipal:member.principal,role:'member'})).status,409,
    'pending external revocation cannot be bypassed by reinviting');
  const beforeNoop=(await call(ceo,'read',company)).body.company.authorityGeneration;
  assert.equal((await mutate(ceo,'project-member',company,{projectId:project,memberPrincipal:ceo.principal,included:true})).body.company.authorityGeneration,
    beforeNoop,'a no-op project grant keeps its generation');
  await db.query('reset role');
  await db.query("update atum.principals set state='suspended' where id=$1",[admin.principal]);
  await db.query('set role service_role');
  assert.equal((await call(admin,'list')).status,403,'suspended actor with no active membership cannot list');

  await db.query('reset role');
  await db.query("update atum.principals set state='suspended' where id=$1",[company]);
  await db.query('set role service_role');
  assert.equal((await call(ceo,'read',company)).status,403,'company suspension denies current access');
  await assert.rejects(query('select * from atum_private.company_workspaces'),/permission denied/);
  await db.query('reset role');
  for(const role of ['anon','authenticated','service_role']) {
    const permission=await query("select has_table_privilege($1,'atum_private.company_memberships','SELECT,INSERT,UPDATE,DELETE') r",[role]);
    assert.equal(permission,false);
  }
  for(const role of ['anon','authenticated']) {
    assert.equal(await query("select has_function_privilege($1,'atum.company_workspace_command(uuid,text,uuid,jsonb)','EXECUTE') r",[role]),false);
  }
  await db.query('set role service_role');
  const personalInput={operation:'claim',roomId:'!proof:invalid',eventId:'$proof',requestHash:'a'.repeat(64),senderDevice:'PROOF',executorId:randomUUID()};
  await assert.rejects(query('select atum.matrix_invocation($1,$2) r',[other,personalInput]),/matrix_denied/,
    'a company never bypasses the personal invocation gate');
  console.log('COMPANY_C1_SEAM_OK: authenticated HTTP, real service-role SQL, replay race, accepted membership, two-company/project isolation, revocation, role boundaries; no live Matrix/cloud proof');
} finally {
  await db.query('reset role').catch(()=>{});
  await second.end();
  if(companies.length) {
    await db.query('delete from atum_private.company_requests where result_company=any($1::uuid[])',[companies]);
    await db.query('delete from atum_private.company_project_members where company=any($1::uuid[])',[companies]);
    await db.query('delete from atum_private.company_projects where company=any($1::uuid[])',[companies]);
    // 0248 seeds a default channel on create and later migrations (0277-0279 admissions, invitations,
    // conversations, files) add more company-keyed rows: delete from every company-keyed table, retrying
    // foreign-key refusals until the dependency order settles, so new tables never break the cleanup.
    // The board graph is parent-owned and contains append-only history: leave it intact here so the
    // final workspace delete exercises its sanctioned board/company cascade instead of issuing a
    // forbidden direct event delete.
    let pending=(await db.query(`select c.table_name t from information_schema.columns c
      join information_schema.tables t on t.table_schema=c.table_schema and t.table_name=c.table_name and t.table_type='BASE TABLE'
      where c.table_schema='atum_private' and c.column_name='company' and c.data_type='uuid'
        and c.table_name not in ('company_memberships','company_workspaces')
        and c.table_name not like 'company_board%'`)).rows.map(r=>r.t);
    while(pending.length) {
      const refused=[];
      for(const table of pending) {
        await db.query(`delete from atum_private.${table} where company=any($1::uuid[])`,[companies])
          .catch(error=>{ if(error.code!=='23503') throw error; refused.push(table); });
      }
      if(refused.length===pending.length) throw new Error(`proof cleanup cannot order deletes: ${refused.join(',')}`);
      pending=refused;
    }
    await db.query('delete from atum_private.company_memberships where company=any($1::uuid[])',[companies]);
    await db.query('delete from atum_private.company_workspaces where principal=any($1::uuid[])',[companies]);
    await db.query("update atum.principals set state='suspended' where id=any($1::uuid[])",[companies]);
  }
  const ids=people.map(p=>p.principal);
  await db.query('delete from atum.principal_identities where principal=any($1::uuid[])',[ids]);
  await db.query("update atum.principals set state='suspended' where id=any($1::uuid[])",[ids]);
  await db.end();
}
