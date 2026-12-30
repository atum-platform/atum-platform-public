#!/usr/bin/env node
/** Real concurrent PostgreSQL transactions; synthetic accounts only. */
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import pg from 'pg';
import { isWorkspaceRestrictedOpenRouterAttempt, workspaceRestrictedOpenRouterRoute, workspaceRestrictedOpenRouterModel } from '../apps/shell/src/lib/managed-model-edge.ts';
const databaseUrl = process.env.CI_DATABASE_URL;
const target = new URL(databaseUrl ?? 'http://missing');
if (!['127.0.0.1', 'localhost'].includes(target.hostname)
  || !['55322', '56322', '57322'].includes(target.port)
  || !/^\/(postgres|atum_hiring_[a-f0-9]+)$/.test(target.pathname)) throw new Error('explicit_local_database_required');
const clients = await Promise.all([1, 2, 3].map(async () => {
  const client = new pg.Client({ connectionString: databaseUrl });
  await client.connect();
  await client.query("set statement_timeout='15s'");
  return client;
}));
const [control, a, b] = clients;
const scalar = async (client, sql, values = []) => (await client.query(sql, values)).rows[0]?.value;
const buy = 'select atum.desktop_hire_agent($1,$2,$3,1,$4,true) value';
const renew = 'select atum_private.renew_agent_hire($1) value';
const paused = 'select atum_private.agent_hire_active(h) value from atum_private.agent_hires h where id=$1';
let passed = 0;
async function scenario(name, fn) { await fn(); passed++; console.log(`PASS ${name}`); }
async function fixture(balance = 5000) {
  const user = randomUUID(), assistant = randomUUID(), identity = randomUUID(), offer = randomUUID(), item = `test/hiring-${randomUUID()}`;
  await control.query('insert into auth.users(id) values($1)', [user]);
  await control.query("insert into atum.account_memberships(user_id,status,email_verified) values($1,'active',true)", [user]);
  await control.query('insert into atum_private.proton_wallets(user_id,balance_protons,funded) values($1,$2,true)', [user,balance]);
  await control.query('insert into atum_private.proton_trial_grants(user_id,amount_protons,subsidy_microcredits) values($1,10000,1)', [user]);
  await control.query("insert into atum.assistants(id,owner_user_id,identity_id,display_name) values($1,$2,$3,'Fixture employee')", [assistant,user,identity]);
  await control.query(`insert into atum_private.catalog_items(kind,id,title,summary,detail,glyph,accent,source,sort_order,state,updated_reason)
    values('agent',$1,'{"vi":"Fixture"}','{"vi":"Fixture"}','{"description":{"vi":"Fixture"},"try_prompt":{"vi":"Fixture"},"needs":[]}',
    'A','test','{"type":"cloud_agent"}',999,'listed','synthetic_hiring_test')`,[item]);
  await control.query("insert into atum_private.catalog_offers(id,kind,item_id,price_protons,version,updated_reason) values($1,'agent',$2,1000,1,'synthetic_hiring_test')",[offer,item]);
  await control.query('insert into atum_private.catalog_offer_versions(offer_id,version,price_protons) values($1,1,1000)',[offer]);
  await control.query("select atum.publish_protected_catalog_revision('agent',$1,$2,$3::jsonb)",
    [item,'Synthetic employee instructions',JSON.stringify({preferred:[],requiredCapabilities:[]})]);
  return {user,assistant,identity,offer,item};
}
async function hire(f, client = control, key = randomUUID()) { return scalar(client,buy,[f.user,f.assistant,f.offer,key]); }
async function due(id, balance, user, age = '1 hour') {
  await control.query(`update atum_private.agent_hires set billing_anchor=now()-interval '1 month'-$2::interval,
    period_number=1,period_start=now()-interval '1 month'-$2::interval,period_end=now()-$2::interval,
    next_attempt_at=now()-$2::interval where id=$1`,[id,age]);
  if (balance !== undefined) await control.query('update atum_private.proton_wallets set balance_protons=$2 where user_id=$1',[user,balance]);
}
// Hold the existing wallet lock until BOTH independent backends are blocked
// inside their real RPCs. This proves overlap without relying on timing sleeps.
async function race(user, left, right) {
  await control.query('begin');
  await control.query('select 1 from atum_private.proton_wallets where user_id=$1 for update',[user]);
  const run = (client, call) => call(client).then(value=>({value}),error=>({error: error.message}));
  const one = run(a,left), two = run(b,right);
  let overlapping = false;
  try {
    const deadline = Date.now()+5000;
    while(Date.now()<deadline) {
      const waiting = await scalar(control, "select count(*)::integer value from pg_stat_activity where pid=any($1) and wait_event_type='Lock'",[[a.processID,b.processID]]);
      if(waiting===2) { overlapping=true; break; }
      await new Promise(resolve=>setTimeout(resolve,20));
    }
  } finally { await control.query('commit'); }
  const results=await Promise.all([one,two]);
  assert.ok(overlapping,'both RPCs must overlap at a real database lock');
  return results;
}
const original = (await control.query('select spending_enabled from atum_private.proton_commercial_settings where singleton')).rows[0];
try {
  await control.query('update atum_private.proton_commercial_settings set spending_enabled=true where singleton');
  await scenario('lost response and concurrent hire charge one paid period',async()=>{
    const f=await fixture(),key=randomUUID();
    const results=await race(f.user,c=>hire(f,c,key),c=>hire(f,c,key));
    assert.ok(results.every(r=>!r.error));
    assert.equal(results[0].value.purchase.id,results[1].value.purchase.id);
    const replay=await hire(f,control,key);
    assert.equal(replay.purchase.id,results[0].value.purchase.id);
    assert.equal(await scalar(control,'select balance_protons::integer value from atum_private.proton_wallets where user_id=$1',[f.user]),4000);
  });
  await scenario('concurrent renewals debit once and preserve calendar period',async()=>{
    const f=await fixture(),h=await hire(f); await due(h.subscription.id);
    const results=await race(f.user,c=>scalar(c,renew,[h.subscription.id]),c=>scalar(c,renew,[h.subscription.id]));
    assert.deepEqual(results.map(r=>r.value).sort(),['not_due','renewed']);
    assert.equal(await scalar(control,'select count(*)::integer value from atum_private.agent_hire_periods where hire_id=$1',[h.subscription.id]),2);
    assert.equal(await scalar(control,'select balance_protons::integer value from atum_private.proton_wallets where user_id=$1',[f.user]),3000);
  });
  await scenario('cancellation and renewal serialize without a charge after completed cancellation',async()=>{
    const f=await fixture(),h=await hire(f); await due(h.subscription.id);
    const results=await race(f.user,c=>scalar(c,'select atum.desktop_cancel_agent_hire($1,$2) value',[f.user,h.subscription.id]),c=>scalar(c,renew,[h.subscription.id]));
    assert.ok(results.every(r=>!r.error));
    assert.equal(await scalar(control,renew,[h.subscription.id]),'not_due');
    assert.equal(await scalar(control,'select renewal_enabled value from atum_private.agent_hires where id=$1',[h.subscription.id]),false);
    const balance=await scalar(control,'select balance_protons::integer value from atum_private.proton_wallets where user_id=$1',[f.user]);
    assert.ok(balance===3000||balance===4000); // Whichever transaction acquired the lock first wins.
  });
  await scenario('renewal and actual model admission cannot spend the same wallet balance',async()=>{
    const f=await fixture(1000000),h=await hire(f);
    await a.query("select set_config('request.jwt.claim.sub',$1,false)",[f.user]);
    await a.query("select set_config('request.jwt.claims',$1,false)",[JSON.stringify({sub:f.user,role:'authenticated'})]);
    const controlState=(await control.query('select dispatch_enabled from atum.owner_managed_model_control where singleton')).rows[0];
    await control.query('update atum.owner_managed_model_control set dispatch_enabled=true where singleton');
    let results, quote;
    try {
      const request=randomUUID();
      const reservation=await scalar(a,"select atum.reserve_managed_turn('binh-minh',$1) value",[request]);
      // Reserving a queued identity holds zero. Race the *admission* that
      // actually funds inference, with enough money for either charge alone.
      quote=Number(await scalar(control,`select atum_private.proton_charge(
        (((100::bigint+4096)*r.rate_cache_miss_100_picodollars
          +r.max_aggregate_output_tokens::bigint*r.rate_output_100_picodollars)+9999)/10000,
        h.usd_vnd_rate,h.markup_bps) value
        from atum.owner_managed_reservations r join atum_private.proton_usage_holds h on h.reservation_id=r.id where r.id=$1`,[reservation.reservation_id]));
      assert.ok(quote>0);
      await due(h.subscription.id,Math.max(1000,quote),f.user);
      results=await race(f.user,c=>scalar(c,'select atum.authorize_managed_request($1,$2,$3,100,$4,$5) value',
        [request,reservation.reservation_id,f.user,'a'.repeat(64),reservation.claim_id]),c=>scalar(c,renew,[h.subscription.id]));
    } finally { await control.query('update atum.owner_managed_model_control set dispatch_enabled=$1 where singleton',[controlState.dispatch_enabled]); }
    // Compare exact numerics: an integer cast rounds a fractional hold (116.721 read as 117),
    // which failed whenever admission, not renewal, won the race.
    const row=(await control.query('select balance_protons::text balance,atum_private.proton_held(user_id)::text held from atum_private.proton_wallets where user_id=$1',[f.user])).rows[0];
    const wallet={balance:Number(row.balance),held:Number(row.held)};
    assert.ok(wallet.balance>=wallet.held);
    const admitted=results[0].value?.state==='authorized';
    assert.ok(admitted || results[0].error==='insufficient_protons',JSON.stringify(results));
    assert.equal(results[1].value,admitted?'insufficient_protons':'renewed',JSON.stringify(results));
    assert.equal(wallet.held,admitted?quote:0);
  });
  await scenario('failed renewal pauses execution, retries after funding, and never back-bills',async()=>{
    const f=await fixture(),h=await hire(f); await due(h.subscription.id,0,f.user);
    assert.equal(await scalar(control,renew,[h.subscription.id]),'insufficient_protons');
    assert.equal(await scalar(control,paused,[h.subscription.id]),false);
    await control.query('update atum_private.proton_wallets set balance_protons=1000 where user_id=$1',[f.user]);
    await control.query('update atum_private.agent_hires set next_attempt_at=now() where id=$1',[h.subscription.id]);
    assert.equal(await scalar(control,renew,[h.subscription.id]),'renewed');
    await due(h.subscription.id,2000,f.user,'4 days');
    assert.equal(await scalar(control,renew,[h.subscription.id]),'renewal_expired');
    assert.equal(await scalar(control,'select balance_protons::integer value from atum_private.proton_wallets where user_id=$1',[f.user]),2000);
  });
  await scenario('refund and rehire preserve employee identity and purchase history',async()=>{
    const f=await fixture(),h=await hire(f);
    await scalar(control,'select atum.refund_catalog_purchase($1,$2) value',[h.purchase.id,'synthetic refund acceptance']);
    assert.equal(await scalar(control,paused,[h.subscription.id]),false);
    const rehire=await hire(f);
    assert.equal(rehire.subscription.id,h.subscription.id);
    assert.notEqual(rehire.purchase.id,h.purchase.id);
    assert.equal(await scalar(control,'select identity_id value from atum.assistants where id=$1',[f.assistant]),f.identity);
    assert.equal(await scalar(control,'select count(*)::integer value from atum_private.agent_hire_periods where hire_id=$1',[h.subscription.id]),2);
    assert.equal(await scalar(control,'select balance_protons::integer value from atum_private.proton_wallets where user_id=$1',[f.user]),4000);
  });
  await scenario('renewal batch releases earlier wallets before waiting on another employee',async()=>{
    const first=await fixture(1000000),second=await fixture(),unrelated=await fixture(1000000);
    const one=await hire(first),two=await hire(second);
    await due(one.subscription.id); await due(two.subscription.id);
    await control.query(`update atum_private.agent_hires set next_attempt_at=now()-interval '2 days'+
      case when id=$1 then interval '0 seconds' else interval '1 second' end where id=any($2)`,[one.subscription.id,[one.subscription.id,two.subscription.id]]);
    const enabled=await scalar(control,'select dispatch_enabled value from atum.owner_managed_model_control where singleton');
    await control.query('update atum.owner_managed_model_control set dispatch_enabled=true where singleton');
    await control.query('begin');
    await control.query('select 1 from atum_private.agent_hires where id=$1 for update',[two.subscription.id]);
    const batch=a.query('call atum.renew_due_agent_hires(100)').then(()=>null,error=>error);
    try {
      let waiting=false;
      const deadline=Date.now()+5000;
      while(Date.now()<deadline) {
        waiting=await scalar(control,"select wait_event_type='Lock' value from pg_stat_activity where pid=$1",[a.processID]);
        if(waiting) break;
        await new Promise(resolve=>setTimeout(resolve,20));
      }
      assert.ok(waiting,'batch must overlap the second employee row lock');
      await b.query("set statement_timeout='2s'");
      await b.query("select set_config('request.jwt.claim.sub',$1,false)",[first.user]);
      await b.query("select set_config('request.jwt.claims',$1,false)",[JSON.stringify({sub:first.user,role:'authenticated'})]);
      const reservation=await scalar(b,"select atum.reserve_managed_turn('binh-minh',$1) value",[randomUUID()]);
      assert.ok(reservation.reservation_id,'earlier wallet must be usable while the batch waits');
      await b.query("select set_config('request.jwt.claim.sub',$1,false)",[unrelated.user]);
      await b.query("select set_config('request.jwt.claims',$1,false)",[JSON.stringify({sub:unrelated.user,role:'authenticated'})]);
      assert.ok((await scalar(b,"select atum.reserve_managed_turn('binh-minh',$1) value",[randomUUID()])).reservation_id);
      assert.equal(await scalar(b,'select count(*)::integer value from atum_private.agent_hire_periods where hire_id=$1',[one.subscription.id]),2);
    } finally {
      await control.query('commit');
      const error=await batch;
      await b.query("set statement_timeout='15s'");
      await control.query('update atum.owner_managed_model_control set dispatch_enabled=$1 where singleton',[enabled]);
      if(error) throw error;
    }
  });
  await scenario('SQL private-route candidates agree with the actual TypeScript dispatch guard',async()=>{
    await control.query('begin');
    try {
      const f=await fixture(1000000); await hire(f);
      await scalar(control,'select atum.desktop_start_agent_task($1,$2,$3,null) value',[f.user,f.assistant,'privacy-seam']);
      await control.query(`update atum.owner_managed_model_aliases set enabled=true,provider='openrouter',
        provider_route=$1,provider_model=$2,updated_reason='privacy_seam_fixture' where access_alias='binh-minh'`,
        [workspaceRestrictedOpenRouterRoute,workspaceRestrictedOpenRouterModel]);
      const options='select atum.execution_model_options($1,$2,$3,null,$4) value';
      for(const route of [workspaceRestrictedOpenRouterRoute,'google-vertex','together']) {
        await control.query("update atum.owner_managed_model_aliases set provider_route=$1 where access_alias='binh-minh'",[route]);
        const all=await scalar(control,options,[f.user,f.identity,'privacy-seam',false]);
        const restricted=await scalar(control,options,[f.user,f.identity,'privacy-seam',true]);
        const expected=all.candidates.filter(c=>isWorkspaceRestrictedOpenRouterAttempt(c.snapshot)).map(c=>c.alias).sort();
        if(route===workspaceRestrictedOpenRouterRoute) assert.ok(expected.includes('binh-minh'),'exercise the positive route too');
        assert.deepEqual(restricted.candidates.map(c=>c.alias).sort(),expected);
      }
    } finally { await control.query('rollback'); }
  });
  console.log(`PASS ${passed} concurrent/lifecycle scenarios`);
} finally {
  await control.query('update atum_private.proton_commercial_settings set spending_enabled=$1 where singleton',[original.spending_enabled]);
  await Promise.all(clients.map(client=>client.end()));
}
