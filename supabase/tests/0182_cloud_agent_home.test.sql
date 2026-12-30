begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(104);
\ir ../../scripts/cloud-file-test-fixture.sql

-- Cloud home predates saved execution policies and this suite switches the
-- legacy answering mode only to exercise queue eligibility. Keep 0361's normal
-- policy authority outside this compatibility fixture; transaction rollback
-- restores the trigger state.
-- Finish the usable identity fixture before altering unrelated legacy triggers.
set constraints all immediate;
set constraints all deferred;
do $$ begin
  if exists(select 1 from pg_trigger where tgname='matrix_execution_policy_default_assistant') then
    alter table atum.assistants disable trigger matrix_execution_policy_default_assistant;
    alter table atum.matrix_agents disable trigger matrix_execution_policy_default_agent;
    alter table atum_private.device_services disable trigger matrix_execution_policy_default_device;
    alter table atum.matrix_executors disable trigger matrix_execution_policy_default_executor;
    execute 'delete from atum_private.matrix_execution_policies where owner=$1 and agent=$2'
      using current_setting('f.owner')::uuid,current_setting('f.agent')::uuid;
  end if;
end $$;

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;
create function pg_temp.agent(p_input jsonb,p_digest text default repeat('c',64)) returns jsonb language sql as $$
  select atum.cloud_controller_agent('16100000-0000-4000-8000-000000000001',p_digest,current_setting('f.executor')::uuid,
    jsonb_build_object('executorId',current_setting('f.executor'))||p_input) $$;
create function pg_temp.agent_err(p_input jsonb) returns text language sql as $$
  select pg_temp.err(format('select pg_temp.agent(%L)',p_input)) $$;
create function pg_temp.acquire() returns jsonb language sql as $$
  select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','acquire','executorId',current_setting('f.executor'),
    'protocol',3,'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7))) $$;
create function pg_temp.lease() returns text language sql as $$ select current_setting('t.lease') $$;
create function pg_temp.gen() returns bigint language sql as $$ select current_setting('t.gen')::bigint $$;
create function pg_temp.matrix(p_event text,p_hash text default repeat('5',64),p_origin jsonb default '{"kind":"other"}') returns jsonb language sql as $$
  select jsonb_build_object('operation','enqueue','source','matrix','roomId','!files:test','eventId',p_event,'requestHash',p_hash,'hashVersion',2,
    'senderDevice','PHONE4TQ2N','origin',p_origin) $$;
create function pg_temp.outbox(p_id uuid,p_kind text default 'answer',p_status text default null) returns jsonb language sql as $$
  select jsonb_strip_nulls(jsonb_build_object('outboxId',p_id,'kind',p_kind,'statusCode',p_status,'bodySha256',repeat('0b',32),
    'bodyKey','v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/outbox/'||p_id)) $$;
create function pg_temp.home(p_generation bigint) returns jsonb language sql as $$
  select jsonb_build_object('generation',p_generation,'manifestKey','v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/generations/'||p_generation||'.manifest',
    'manifestSha256',repeat(to_hex(p_generation%16),64),'sizeBytes',1835008,'imageDigest','sha256:'||repeat('a1',32),'configDigest','sha256:'||repeat('c1',32),'quiesced',true) $$;
create function pg_temp.commit(p_seq bigint,p_invocation text,p_expected bigint,p_home bigint,p_outbox uuid,p_lease text default null,p_gen bigint default null) returns jsonb language sql as $$
  select pg_temp.agent(jsonb_build_object('operation','commit','seq',p_seq,'leaseToken',coalesce(p_lease,pg_temp.lease()),'leaseGeneration',coalesce(p_gen,pg_temp.gen()),
    'invocationId',p_invocation,'outcome','answered','usage',jsonb_build_object('computeSeconds',3),'expectedGeneration',p_expected,
    'outbox',pg_temp.outbox(p_outbox))||case when p_home is null then '{}'::jsonb else jsonb_build_object('home',pg_temp.home(p_home)) end) $$;
create function pg_temp.dispatch_turn(p_event text,p_hash text default repeat('5',64)) returns text language plpgsql as $$
declare c jsonb;
begin
  c:=atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','claim','executorId',current_setting('f.executor'),
    'protocol',3,'admission','automatic','leaseToken',pg_temp.lease(),'roomId','!files:test','eventId',p_event,'requestHash',p_hash,'senderDevice','PHONE4TQ2N'));
  perform atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','dispatch','executorId',current_setting('f.executor'),
    'protocol',3,'admission','automatic','leaseToken',pg_temp.lease(),'roomId','!files:test','eventId',p_event,'requestHash',p_hash,'senderDevice','PHONE4TQ2N',
    'invocationId',c->>'invocationId'));
  return c->>'invocationId';
end $$;

select ok(has_function_privilege('service_role','atum.cloud_controller_agent(uuid,text,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('anon','atum.cloud_controller_agent(uuid,text,uuid,jsonb)','EXECUTE')
  and not has_table_privilege('service_role','atum_private.cloud_agent_queue','SELECT')
  and not has_table_privilege('service_role','atum_private.cloud_agent_outbox','SELECT')
  and not has_function_privilege('service_role','atum_private.cloud_agent_home_write(uuid,uuid,jsonb,bigint,uuid)','EXECUTE'),
  'the agent home is a controller capability; its tables stay private');
select is(atum_private.lease_token_hash('6d5c4b3a-2f1e-4d0c-9b8a-7f6e5d4c3b2a'),
  replace(translate(encode(extensions.digest('6d5c4b3a-2f1e-4d0c-9b8a-7f6e5d4c3b2a','sha256'),'base64'),'+/','-_'),'=',''),
  'leaseTokenHash is b64u(sha256(utf8(token)))');

-- ── Only a cloud-answering agent has a cloud queue ──────────────────────────────────
-- The shared fixture's agent answers in the cloud (0214); this file starts it local again.
select atum.matrix_agent_set_answering_mode(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'local','cloud');
select is(pg_temp.agent_err(pg_temp.matrix('$files',repeat('a',64))),'P0001:matrix_denied:not_eligible','a locally answering agent cannot be enqueued');
select is(pg_temp.agent_err(jsonb_build_object('operation','home','agentPrincipal',current_setting('f.agent'))),'P0001:matrix_invalid:invalid',
  'the controller never names the agent');
select is(pg_temp.err($$select pg_temp.agent('{"operation":"home"}',repeat('f',64))$$),'P0001:matrix_denied','a stale controller credential reads nothing');
select is(pg_temp.agent('{"operation":"home"}'),'{"generation":0,"manifestKey":null,"manifestSha256":null,"committedAt":null}'::jsonb,'a new agent has no home yet');
-- The owner's MacBook device service (0180), which device-origin items name.
insert into atum_private.cloud_controller_signing_keys(key_id,controller,public_key,state)
  values(atum_private.key_id(decode('MCowBQYDK2VwAyEAnrQg2n17oVay5fm66qtS9evHUu664MYQ6tZNNndIgIY=','base64')),'16100000-0000-4000-8000-000000000001',
    decode('MCowBQYDK2VwAyEAnrQg2n17oVay5fm66qtS9evHUu664MYQ6tZNNndIgIY=','base64'),'active');
select atum.device_service_enroll(current_setting('f.owner')::uuid,jsonb_build_object('deviceServiceId','b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c','displayName','MacBook Pro',
  'platform','macos','osVersion','26.6.2','identityKey','MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEn7MS_Ta1NcBesRiLAERvMa8mF_C4HIXDTWMQNKoAG53QotMH0l6fM9PMoM3sLL9Fss8ZWenswDiW5Fod98NpNg',
  'approvalKey','MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEzQA1jzcQW-YCPTcj-Z8_Jl0nUInMgICzWUqAudHJQ70kwSRyJu8CrB760jBeO10g_h2M4NNBV3kr-Km2RkhBtQ',
  'matrix',jsonb_build_object('userId','@owner:authority.test','deviceId','MACBOOKQ7ZK','fingerprint','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho'),
  'enrollmentEpoch',1,'scopes','["terminal","files","computer","send_file"]'::jsonb,'controllerKeys','["plJGzaJ5hHeUynWfTlm_C9mDvu1-KPgOm21oBLYWsxg"]'::jsonb,
  'issuedAt',1791014400000),false);
select atum.matrix_agent_set_answering_mode(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'cloud','local');
select set_config('t.lease',pg_temp.acquire()->>'leaseToken',true);
select set_config('t.gen',(select generation::text from atum_private.cloud_lease_generations where agent=current_setting('f.agent')::uuid),true);
select ok(pg_temp.lease() ~ '^[0-9a-f-]{36}$','the cloud holder takes the lease after the switch');

-- ── Enqueue ─────────────────────────────────────────────────────────────────────────
create temporary table qa on commit drop as select pg_temp.agent(pg_temp.matrix('$files',repeat('a',64),
  '{"kind":"device","deviceServiceId":"b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c","assertionHash":"o4n7hY3cB0kT2xW9vR5mL8qJ1fD6sA3zE0pU7iK4gN2"}')) r;
select is((select r-'seq' from qa),'{"state":"queued","duplicate":false}'::jsonb,'a Matrix turn is queued');
select is(pg_temp.agent(pg_temp.matrix('$files',repeat('a',64),
  '{"kind":"device","deviceServiceId":"b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c","assertionHash":"o4n7hY3cB0kT2xW9vR5mL8qJ1fD6sA3zE0pU7iK4gN2"}')),
  (select r||'{"duplicate":true}' from qa),'enqueue is idempotent on (agent, room, event)');
select is(pg_temp.agent_err(pg_temp.matrix('$files',repeat('b',64))),'P0001:matrix_invalid:invalid','a different request under the same event is refused');
select is(pg_temp.agent_err(pg_temp.matrix('$v1')||'{"hashVersion":1}'),'P0001:matrix_invalid:invalid','request hash v1 is not accepted');
select is(pg_temp.agent_err(pg_temp.matrix('$bad','5a5a','{"kind":"other"}')),'P0001:matrix_invalid:invalid','a request hash is 64 hex characters');
select is(pg_temp.agent_err(pg_temp.matrix('$bad',repeat('5',64),'{"kind":"device"}')),'P0001:matrix_invalid:invalid','a device origin names its service and assertion');
select is(pg_temp.agent_err(pg_temp.matrix('$bad',repeat('5',64),
  '{"kind":"device","deviceServiceId":"d7c2e5f4-9a83-4b2c-9e5d-4f6a8b0c2d3e","assertionHash":"o4n7hY3cB0kT2xW9vR5mL8qJ1fD6sA3zE0pU7iK4gN2"}')),
  'P0001:matrix_invalid:invalid','a device origin must be one of this owner''s registered device services');
select is(pg_temp.agent(jsonb_build_object('operation','receipt','seq',(select r->'seq' from qa),'originReceiptEvent','$files')),'{"ok":true}'::jsonb,
  'the device''s origin receipt is recorded');
select is(pg_temp.agent_err(jsonb_build_object('operation','receipt','seq',(select r->'seq' from qa),'originReceiptEvent','$other')),'PT409:matrix_conflict:wrong_state',
  'a different receipt for the same item is refused');
create temporary table qb on commit drop as select pg_temp.agent(pg_temp.matrix('$b')) r;

-- ── Take: FIFO, one turn at a time ──────────────────────────────────────────────────
create temporary table t1 on commit drop as select pg_temp.agent(jsonb_build_object('operation','take','leaseToken',pg_temp.lease())) r;
select is((select r->'item'->'seq' from t1),(select r->'seq' from qa),'take returns the oldest queued item');
select is((select (r->'item')-'enqueuedAt' from t1),jsonb_build_object('seq',(select r->'seq' from qa),'source','matrix','roomId','!files:test','eventId','$files',
  'requestHash',repeat('a',64),'hashVersion',2,'senderDevice','PHONE4TQ2N','origin',jsonb_build_object('kind','device',
  'deviceServiceId','b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c','assertionHash','o4n7hY3cB0kT2xW9vR5mL8qJ1fD6sA3zE0pU7iK4gN2'),
  'originReceiptEvent','$files','takenLeaseGeneration',pg_temp.gen()),'the item is the queued_item shape, taken by this generation');
select is((select r->'stale' from t1),'[]'::jsonb,'nothing is stale');
select is((select r->'staleItems' from t1),'[]'::jsonb,'1.1 returns an empty identity list alongside the empty seq list');
select is(pg_temp.agent(jsonb_build_object('operation','take','leaseToken',pg_temp.lease()))->'item'->'seq',(select r->'seq' from qa),
  'while an item is taken, take returns it again and takes nothing else');
select is(pg_temp.agent_err(jsonb_build_object('operation','take','leaseToken',gen_random_uuid())),'P0001:matrix_denied:stale_term','only the current term takes');

-- ── Dispatched and release ──────────────────────────────────────────────────────────
select is(pg_temp.agent_err(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from qa),'leaseToken',pg_temp.lease(),'invocationId',gen_random_uuid())),
  'P0001:matrix_invalid:invalid','dispatched names the item''s own dispatched invocation');
select is(pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from qa),'leaseToken',pg_temp.lease(),'invocationId',current_setting('f.invocation'))),
  '{"ok":true}'::jsonb,'the item records its dispatched invocation');
select is(pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from qa),'leaseToken',pg_temp.lease(),'invocationId',current_setting('f.invocation'))),
  '{"ok":true}'::jsonb,'repeating dispatched is idempotent');
select is(pg_temp.agent_err(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from qa),'leaseToken',pg_temp.lease(),'invocationId',gen_random_uuid())),
  'PT409:matrix_conflict:already_dispatched','a dispatched item cannot name another invocation');
select is(pg_temp.agent_err(jsonb_build_object('operation','release','seq',(select r->'seq' from qa),'leaseToken',pg_temp.lease())),
  'PT409:matrix_conflict:already_dispatched','release is refused after dispatch');

-- ── Commit: one transaction, fenced by term and generation ─────────────────────────
select set_config('t.oa','18200000-0000-4000-8000-0000000000a1',true);
select is(pg_temp.err(format('select pg_temp.commit(%s,%L,0,1,%L,%L)',(select r->>'seq' from qa),current_setting('f.invocation'),current_setting('t.oa'),gen_random_uuid())),
  'P0001:matrix_denied:stale_term','a commit without the current lease token is refused');
select is(pg_temp.err(format('select pg_temp.commit(%s,%L,0,1,%L,null,%s)',(select r->>'seq' from qa),current_setting('f.invocation'),current_setting('t.oa'),pg_temp.gen()+1)),
  'P0001:matrix_denied:stale_term','a commit naming another lease generation is refused');
select is(pg_temp.err(format('select pg_temp.commit(%s,%L,5,6,%L)',(select r->>'seq' from qa),current_setting('f.invocation'),current_setting('t.oa'))),
  'PT409:matrix_conflict:stale_generation','a commit from a stale home generation is refused');
select is(pg_temp.err(format('select pg_temp.commit(%s,%L,0,2,%L)',(select r->>'seq' from qa),current_setting('f.invocation'),current_setting('t.oa'))),
  'P0001:matrix_invalid:invalid','the home advances exactly one generation');
select is(pg_temp.agent_err(jsonb_build_object('operation','commit','seq',(select r->'seq' from qa),'leaseToken',pg_temp.lease(),'leaseGeneration',pg_temp.gen(),
  'invocationId',current_setting('f.invocation'),'outcome','answered','usage',jsonb_build_object('computeSeconds',3),'expectedGeneration',0,
  'outbox',pg_temp.outbox(current_setting('t.oa')::uuid)||jsonb_build_object('bodyKey','v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/blobs/'||repeat('01',32)))),
  'P0001:matrix_invalid:invalid','an outbox body lives only under the agent''s outbox prefix');
select is((select count(*) from atum_private.cloud_agent_outbox),0::bigint,'a refused commit writes nothing');
create temporary table ca on commit drop as select pg_temp.commit((select (r->>'seq')::bigint from qa),current_setting('f.invocation'),0,1,current_setting('t.oa')::uuid) r;
select is((select r->'homeGeneration' from ca),'1'::jsonb,'the commit advances the home to generation 1');
select is((select r->>'transactionId' from ca),(select transaction_id::text from atum.matrix_invocations where fence=current_setting('f.invocation')::uuid),
  'the outbox carries the transaction the invocation completion minted');
select is((select outcome||':'||compute_seconds from atum_private.cloud_invocation_outcomes where invocation=current_setting('f.invocation')::uuid),'answered:3',
  'the invocation completed in the same transaction');
select is((select state from atum.cloud_admission_reservations where id=(select reservation from atum_private.cloud_model_grants where invocation=current_setting('f.invocation')::uuid)),
  'settled','the funding settled in the same transaction');
select is((select state||':'||terminal_reason from atum_private.cloud_agent_queue where seq=(select (r->>'seq')::bigint from qa)),'done:answered','the item is done');
select is((select generation||':'||parent_generation||':'||committed_lease_generation from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid),
  '1:0:'||pg_temp.gen(),'the pointer records the generation, its parent and the writing term');
select is((select count(*) from atum_private.cloud_agent_home_history where agent_principal=current_setting('f.agent')::uuid),1::bigint,'each generation is kept in the history');
select is(pg_temp.commit((select (r->>'seq')::bigint from qa),current_setting('f.invocation'),0,1,current_setting('t.oa')::uuid),(select r from ca),
  'a repeated commit returns the recorded result');
select is(pg_temp.err(format('select pg_temp.commit(%s,%L,1,2,%L)',(select r->>'seq' from qa),current_setting('f.invocation'),gen_random_uuid())),
  'PT409:matrix_conflict:wrong_state','a done item cannot commit again');

-- ── The outbox ──────────────────────────────────────────────────────────────────────
create temporary table ob on commit drop as select pg_temp.agent(jsonb_build_object('operation','outbox','leaseToken',pg_temp.lease())) r;
select is((select jsonb_array_length(r->'rows') from ob),1,'the committed answer waits in the outbox');
select is((select (r->'rows'->0)-'createdAt' from ob),jsonb_build_object('outboxId',current_setting('t.oa'),'kind','answer','statusCode',null,
  'bodySha256',repeat('0b',32),'bodyKey','v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/outbox/'||current_setting('t.oa'),
  'transactionId',(select r->>'transactionId' from ca),'queueSeq',(select r->'seq' from qa),'invocationId',current_setting('f.invocation'),'occurrenceId',null,
  'roomId','!files:test','eventId','$files'),'each row is the outbox.response row shape');
select is(pg_temp.agent(jsonb_build_object('operation','published','outboxId',current_setting('t.oa'),'publishedEvent','$reply1')),'{"ok":true}'::jsonb,'publication marks the row');
select is(pg_temp.agent(jsonb_build_object('operation','published','outboxId',current_setting('t.oa'),'publishedEvent','$reply1')),'{"ok":true}'::jsonb,'a repeated publication is idempotent');
select is(pg_temp.agent_err(jsonb_build_object('operation','published','outboxId',current_setting('t.oa'),'publishedEvent','$reply2')),'PT409:matrix_conflict:wrong_state',
  'a published row cannot be published as another event');
select is((select published_event from atum.matrix_invocations where fence=current_setting('f.invocation')::uuid),'$reply1','the ledger records the turn''s publication');
select is(pg_temp.agent(jsonb_build_object('operation','outbox','leaseToken',pg_temp.lease())),'{"rows":[]}'::jsonb,'nothing is left to publish');

-- ── A lease change: the old term is fenced, the new term recovers ─────────────────────
select is(pg_temp.agent(jsonb_build_object('operation','take','leaseToken',pg_temp.lease()))->'item'->'seq',(select r->'seq' from qb),'the next item is taken');
select set_config('t.ib',pg_temp.dispatch_turn('$b'),true);
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from qb),'leaseToken',pg_temp.lease(),'invocationId',current_setting('t.ib')));
select set_config('t.old_lease',pg_temp.lease(),true); select set_config('t.old_gen',pg_temp.gen()::text,true);
select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','release','executorId',current_setting('f.executor'),
  'protocol',3,'leaseToken',pg_temp.lease()));
select set_config('t.lease',pg_temp.acquire()->>'leaseToken',true);
select set_config('t.gen',(select generation::text from atum_private.cloud_lease_generations where agent=current_setting('f.agent')::uuid),true);
select is(pg_temp.gen(),current_setting('t.old_gen')::bigint+1,'a new term is a new lease generation');
select is(pg_temp.err(format('select pg_temp.commit(%s,%L,1,2,%L,%L,%s)',(select r->>'seq' from qb),current_setting('t.ib'),gen_random_uuid(),
  current_setting('t.old_lease'),current_setting('t.old_gen'))),'P0001:matrix_denied:stale_term','the old term''s commit is refused');
-- 0239: the new term may commit the same invocation an earlier term dispatched (adopt, tested in 0239); another one stays refused.
select is(pg_temp.err(format('select pg_temp.commit(%s,%L,1,2,%L)',(select r->>'seq' from qb),gen_random_uuid(),gen_random_uuid())),
  'P0001:matrix_denied:stale_term','the new term cannot commit an item another term took under another invocation');
create temporary table t2 on commit drop as select pg_temp.agent(jsonb_build_object('operation','take','leaseToken',pg_temp.lease())) r;
select is((select r-'staleItems' from t2),jsonb_build_object('item',null,'stale',jsonb_build_array((select r->'seq' from qb))),'take after a lease change returns the stale item');
select is((select r->'staleItems' from t2),jsonb_build_array(jsonb_build_object('seq',(select r->'seq' from qb),'source','matrix',
  'takenLeaseGeneration',current_setting('t.old_gen')::bigint,'dispatched',true,'roomId','!files:test','eventId','$b','invocationId',current_setting('t.ib'))),
  '1.1 names the stale turn and its original dispatch without exposing its lease token');
select ok(atum_private.cloud_agent_outbox_ref_valid(pg_temp.outbox(gen_random_uuid(),'status','reply_unreadable'),current_setting('f.owner')::uuid,current_setting('f.agent')::uuid),
  'reply_unreadable is a valid status reference');
select ok(not atum_private.cloud_agent_outbox_ref_valid(pg_temp.outbox(gen_random_uuid(),'answer','reply_unreadable'),current_setting('f.owner')::uuid,current_setting('f.agent')::uuid),
  'reply_unreadable never widens answer references');
select set_config('t.ob','18200000-0000-4000-8000-0000000000b1',true);
create temporary table ab on commit drop as select pg_temp.agent(jsonb_build_object('operation','abandon','seq',(select r->'seq' from qb),'leaseToken',pg_temp.lease(),
  'leaseGeneration',pg_temp.gen(),'reason','stale','outbox',pg_temp.outbox(current_setting('t.ob')::uuid,'status','reply_unreadable'))) r;
select is((select r-'transactionId' from ab),'{"state":"done","outcome":"uncertain"}'::jsonb,'abandoning a dispatched item completes it as uncertain');
select is((select outcome from atum_private.cloud_invocation_outcomes where invocation=current_setting('t.ib')::uuid),'uncertain','the reservation was settled as uncertain');
select is((select transaction_id::text from atum.matrix_invocations where fence=current_setting('t.ib')::uuid),(select r->>'transactionId' from ab),
  'the status row carries the completion''s transaction');
select is((select kind||':'||status_code from atum_private.cloud_agent_outbox where outbox_id=current_setting('t.ob')::uuid),'status:reply_unreadable','the unreadable reply still reaches the owner as a status');
select is(pg_temp.agent(jsonb_build_object('operation','abandon','seq',(select r->'seq' from qb),'leaseToken',pg_temp.lease(),'leaseGeneration',pg_temp.gen(),
  'reason','stale','outbox',pg_temp.outbox(current_setting('t.ob')::uuid,'status','reply_unreadable'))),(select r from ab),'a repeated abandon returns the recorded result');

-- ── Release before dispatch, and abandon before dispatch ────────────────────────────
create temporary table qc on commit drop as select pg_temp.agent(pg_temp.matrix('$c')) r;
select pg_temp.agent(jsonb_build_object('operation','take','leaseToken',pg_temp.lease()));
select is(pg_temp.agent(jsonb_build_object('operation','release','seq',(select r->'seq' from qc),'leaseToken',pg_temp.lease())),'{"ok":true}'::jsonb,
  'an undispatched item can be released');
select is((select state from atum_private.cloud_agent_queue where seq=(select (r->>'seq')::bigint from qc)),'queued','a released item is queued again');
select is(pg_temp.agent_err(jsonb_build_object('operation','release','seq',(select r->'seq' from qc),'leaseToken',pg_temp.lease())),'PT409:matrix_conflict:not_taken',
  'a queued item cannot be released');
select is(pg_temp.agent(jsonb_build_object('operation','take','leaseToken',pg_temp.lease()))->'item'->'seq',(select r->'seq' from qc),'the released item is taken again');
create temporary table ac on commit drop as select pg_temp.agent(jsonb_build_object('operation','abandon','seq',(select r->'seq' from qc),'leaseToken',pg_temp.lease(),
  'leaseGeneration',pg_temp.gen(),'reason','unfunded','outbox',pg_temp.outbox('18200000-0000-4000-8000-0000000000c1','status','unfunded'))) r;
select is((select r-'transactionId' from ac),'{"state":"dropped","outcome":null}'::jsonb,'abandoning before dispatch drops the item');
select ok((select (r->>'transactionId') ~ '^[0-9a-f-]{36}$' from ac),'a dropped item''s status carries a DA-minted transaction');
select is(pg_temp.agent_err(jsonb_build_object('operation','commit','seq',(select r->'seq' from qc),'leaseToken',pg_temp.lease(),'leaseGeneration',pg_temp.gen(),
  'invocationId',gen_random_uuid(),'outcome','answered','usage','{"computeSeconds":1}'::jsonb,'expectedGeneration',1,
  'outbox',pg_temp.outbox('18200000-0000-4000-8000-0000000000c2'))),'PT409:matrix_conflict:wrong_state','a dropped item never commits');

-- ── Commit without dispatch, home CAS, learn ────────────────────────────────────────
create temporary table qd on commit drop as select pg_temp.agent(pg_temp.matrix('$d')) r;
select pg_temp.agent(jsonb_build_object('operation','take','leaseToken',pg_temp.lease()));
select is(pg_temp.err(format('select pg_temp.commit(%s,%L,1,2,%L)',(select r->>'seq' from qd),gen_random_uuid(),gen_random_uuid())),
  'PT409:matrix_conflict:wrong_state','an undispatched turn has no reservation to complete');
select set_config('t.id',pg_temp.dispatch_turn('$d'),true);
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from qd),'leaseToken',pg_temp.lease(),'invocationId',current_setting('t.id')));
select is(pg_temp.err(format('select pg_temp.commit(%s,%L,0,1,%L)',(select r->>'seq' from qd),current_setting('t.id'),gen_random_uuid())),
  'PT409:matrix_conflict:stale_generation','the pointer moved since this turn read it');
select is(pg_temp.commit((select (r->>'seq')::bigint from qd),current_setting('t.id'),1,2,'18200000-0000-4000-8000-0000000000d1')->'homeGeneration','2'::jsonb,
  'a commit from the current pointer advances it');
select is(pg_temp.agent(jsonb_build_object('operation','learn','leaseToken',pg_temp.lease(),'leaseGeneration',pg_temp.gen(),'expectedGeneration',2,'home',pg_temp.home(3))),
  '{"homeGeneration":3}'::jsonb,'post-turn learning is a second compare-and-swap');
select is(pg_temp.agent_err(jsonb_build_object('operation','learn','leaseToken',pg_temp.lease(),'leaseGeneration',pg_temp.gen(),'expectedGeneration',2,'home',pg_temp.home(3))),
  'PT409:matrix_conflict:stale_generation','learning from a stale base is refused');
select is(pg_temp.agent_err(jsonb_build_object('operation','learn','leaseToken',current_setting('t.old_lease'),'leaseGeneration',current_setting('t.old_gen')::bigint,
  'expectedGeneration',3,'home',pg_temp.home(4))),'P0001:matrix_denied:stale_term','learning needs the current term');
select is((select r-'committedAt' from (select pg_temp.agent('{"operation":"home"}') r) h),jsonb_build_object('generation',3,
  'manifestKey','v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/generations/3.manifest','manifestSha256',repeat('3',64),'sizeBytes',1835008,
  'imageDigest','sha256:'||repeat('a1',32),'configDigest','sha256:'||repeat('c1',32),'quiesced',true,'parentGeneration',2),'home returns the current pointer');

-- ── An occurrence runs through the same queue ───────────────────────────────────────
create temporary table oc on commit drop as select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
  jsonb_build_object('operation','claim','executorId',current_setting('f.executor'),'protocol',3,'leaseToken',pg_temp.lease(),'scheduleId','morning-brief',
    'occurrenceAt',floor(extract(epoch from clock_timestamp())*1000)::bigint-1000,'definitionDigest',repeat('9',64),'catchupWindowMs',1800000,'roomId','!cron:test')) r;
select is(pg_temp.agent_err(jsonb_build_object('operation','enqueue','source','occurrence','occurrenceId',gen_random_uuid(),'origin','{"kind":"schedule"}'::jsonb)),
  'P0001:matrix_invalid:invalid','an occurrence item names a claimed occurrence of this agent');
create temporary table qo on commit drop as select pg_temp.agent(jsonb_build_object('operation','enqueue','source','occurrence','occurrenceId',(select r->>'occurrenceId' from oc),
  'origin','{"kind":"schedule"}'::jsonb)) r;
select is((select r->>'state' from qo),'queued','the claimed occurrence is queued');
select is((select (r->'item')-'enqueuedAt'-'seq' from (select pg_temp.agent(jsonb_build_object('operation','take','leaseToken',pg_temp.lease())) r) t),
  jsonb_build_object('source','occurrence','roomId','!cron:test','occurrenceId',(select r->>'occurrenceId' from oc),'hashVersion',2,
    'origin','{"kind":"schedule"}'::jsonb,'takenLeaseGeneration',pg_temp.gen()),'the occurrence item carries its schedule origin and room');
select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
  jsonb_build_object('operation','dispatch','executorId',current_setting('f.executor'),'protocol',3,'leaseToken',pg_temp.lease(),'occurrenceId',(select r->>'occurrenceId' from oc)));
select is(pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from qo),'leaseToken',pg_temp.lease(),'invocationId',(select r->>'occurrenceId' from oc))),
  '{"ok":true}'::jsonb,'the occurrence''s ledger row is its dispatched invocation');
create temporary table co on commit drop as select pg_temp.agent(jsonb_build_object('operation','commit','seq',(select r->'seq' from qo),'leaseToken',pg_temp.lease(),
  'leaseGeneration',pg_temp.gen(),'occurrenceId',(select r->>'occurrenceId' from oc),'outcome','answered','usage','{"computeSeconds":2}'::jsonb,'expectedGeneration',3,
  'outbox',pg_temp.outbox('18200000-0000-4000-8000-0000000000e1'))) r;
select is((select r->'homeGeneration' from co),'3'::jsonb,'a commit without a new home keeps the pointer');
select is((select state||':'||transaction_id::text from atum_private.cloud_occurrences where id=(select (r->>'occurrenceId')::uuid from oc)),
  'completed:'||(select r->>'transactionId' from co),'the commit completed the occurrence in the same transaction');
select is((select occurrence_id::text||':'||(invocation_id is null)::text from atum_private.cloud_agent_outbox where outbox_id='18200000-0000-4000-8000-0000000000e1'),
  (select r->>'occurrenceId' from oc)||':true','the outbox row names the occurrence');

-- ── Access that ends mid-turn still reaches the owner ───────────────────────────────
create temporary table qe on commit drop as select pg_temp.agent(pg_temp.matrix('$e')) r;
select pg_temp.agent(jsonb_build_object('operation','take','leaseToken',pg_temp.lease()));
select set_config('t.ie',pg_temp.dispatch_turn('$e'),true);
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from qe),'leaseToken',pg_temp.lease(),'invocationId',current_setting('t.ie')));
-- (A withdrawn disclosure: the ledger refuses with consent_required. Trial expiry would be the
-- natural case, but 0158's expiry update currently violates cloud_trials_check; see the session log.)
update atum_private.cloud_disclosures set active=false where kind='cloud';
select is(pg_temp.err(format('select pg_temp.commit(%s,%L,3,null,%L)',(select r->>'seq' from qe),current_setting('t.ie'),gen_random_uuid())),
  'P0001:matrix_denied:consent_required','after access ends the ledger refuses the completion, so the commit fails');
create temporary table ae on commit drop as select pg_temp.agent(jsonb_build_object('operation','abandon','seq',(select r->'seq' from qe),'leaseToken',pg_temp.lease(),
  'leaseGeneration',pg_temp.gen(),'reason','failed','outbox',pg_temp.outbox('18200000-0000-4000-8000-0000000000e2','status','couldnt_confirm'))) r;
select is((select r-'transactionId' from ae),'{"state":"done","outcome":"uncertain"}'::jsonb,'the abandon still records the outcome for the owner');
select is((select state from atum.matrix_invocations where fence=current_setting('t.ie')::uuid),'dispatched','the refused completion leaves the ledger row to lapse with its claim');
update atum_private.cloud_disclosures set active=true where kind='cloud';

-- ── Follow-ups wait for their device ────────────────────────────────────────────────
select atum.device_service_enroll(current_setting('f.owner')::uuid,jsonb_build_object('deviceServiceId','c6b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d','displayName','Mac mini',
  'platform','macos','osVersion','26.6.2','identityKey','MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEQjVU63wiflmWvfQGcrpZ_2nNjK_mwvrtTqbUQ8fVSkTz1_RCyb2FY3zROKJsO5T9yl3liwfz7e1gS9RBa1P7jQ',
  'approvalKey','MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEmRpzTFmWVhaYPuSty6mKPRcwbM_urMiepxgWvwaDamsDupvmPmJDdrTWQwiQvRq9SIZjZgPCMQzGT2SqrYXECw',
  'matrix',jsonb_build_object('userId','@owner:authority.test','deviceId','MINIR8XLWP','fingerprint','41W57vigScETydWqv95CQJ54SMugzyYelYQOwFMjwTg'),
  'enrollmentEpoch',1,'scopes','["terminal","files","computer","send_file"]'::jsonb,'controllerKeys','["plJGzaJ5hHeUynWfTlm_C9mDvu1-KPgOm21oBLYWsxg"]'::jsonb,
  'issuedAt',1791014400000),false);
create temporary table qf on commit drop as select pg_temp.agent(jsonb_build_object('operation','enqueue','source','followup','roomId','!files:test','eventId','$files',
  'requestHash',repeat('a',64),'hashVersion',2,'parentInvocationId',current_setting('f.invocation'),'waitDeviceServiceId','c6b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d',
  'origin','{"kind":"other"}'::jsonb)) r;
select is((select r-'seq' from qf),'{"state":"waiting_device","duplicate":false}'::jsonb,'a follow-up waits for its device (and may name the same event as its original)');
select is(pg_temp.agent(jsonb_build_object('operation','take','leaseToken',pg_temp.lease()))->'item','null'::jsonb,'a waiting follow-up is not taken');
select is(pg_temp.agent(jsonb_build_object('operation','wake','deviceServiceId','c6b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d')),jsonb_build_object('woken',jsonb_build_array((select r->'seq' from qf))),
  'the device''s Hello wakes it');
select is(pg_temp.agent(jsonb_build_object('operation','take','leaseToken',pg_temp.lease()))->'item'->>'waitDeviceServiceId','c6b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d',
  'the woken follow-up is taken');

-- ── Back to local waits for the taken item ──────────────────────────────────────────
select is(pg_temp.err(format('select atum.matrix_agent_set_answering_mode(%L,%L,%L,%L)',current_setting('f.owner'),current_setting('f.agent'),'local','cloud')),
  'PT409:matrix_conflict:queue_busy','switching back to local is refused while a turn is taken');
select pg_temp.agent(jsonb_build_object('operation','abandon','seq',(select r->'seq' from qf),'leaseToken',pg_temp.lease(),'leaseGeneration',pg_temp.gen(),
  'reason','unsupported','outbox',pg_temp.outbox('18200000-0000-4000-8000-0000000000f1','status','resuming_on_device')));

-- ── Queue limits ────────────────────────────────────────────────────────────────────
select count(pg_temp.agent(pg_temp.matrix('$limit'||n))) from generate_series(1,100) n;
select ok((r->>'seq')::bigint > 0 and r = jsonb_build_object('seq',(r->>'seq')::bigint,
  'state','dropped','duplicate',false,'terminalReason','queue_full'),'at most 100 live items per agent')
from (select pg_temp.agent(pg_temp.matrix('$limit101')) r) refusal;
select is((select count(*) from atum_private.cloud_agent_queue where state in ('queued','waiting_device','taken')),100::bigint,'a refused enqueue adds nothing');
select is(pg_temp.agent(pg_temp.matrix('$limit7'))->>'duplicate','true','a duplicate of a live item still answers when the queue is full');

-- The owner limit must bind across sibling queues even when this agent has space.
-- Seed valid queued rows for siblings through the private test fixture; the enqueue being
-- tested still runs the real controller capability and its owner serialization lock.
create function pg_temp.sibling(n integer) returns uuid language plpgsql as $$
declare req uuid:=gen_random_uuid(); b jsonb; r jsonb;
begin
  if to_regprocedure('atum.matrix_agent_create_begin(uuid,uuid,text,boolean)') is null then
    b:=atum.matrix_agent_create_begin(current_setting('f.owner')::uuid,req,'Cedar '||n);
  else
    execute 'select atum.matrix_agent_create_begin($1,$2,$3,true)' into b
      using current_setting('f.owner')::uuid,req,'Cedar '||n;
  end if;
  r:=atum.matrix_agent_create_finish(current_setting('f.owner')::uuid,req,'https://authority.test/',
    'limit-sibling-'||n,'@'||(b->>'username')||':authority.test');
  return (r->'agent'->>'principal')::uuid;
end $$;
select ledger.topup(current_setting('f.owner')::uuid,120000000000,'0182 sibling hires','0182:sibling-hires');
create temporary table limit_siblings as select pg_temp.sibling(n) agent from generate_series(1,2) n;
delete from atum_private.cloud_agent_queue where agent_principal=current_setting('f.agent')::uuid and seq in
  (select seq from atum_private.cloud_agent_queue where agent_principal=current_setting('f.agent')::uuid and state='queued' order by seq limit 10);
insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,request_hash,origin_kind,sender_device,state)
  select current_setting('f.owner')::uuid,agent,'matrix','!files:test','$sibling'||n,repeat('5',64),'other','PHONE4TQ2N','queued'
  from (select agent,row_number() over() pos from limit_siblings) siblings
  cross join generate_series(1,100) n where siblings.pos=1 or n<=10;
select is((select count(*) from atum_private.cloud_agent_queue where agent_principal=current_setting('f.agent')::uuid and state='queued'),90::bigint,
  'the tested agent has room below its own limit');
select is((select count(*) from atum_private.cloud_agent_queue where owner_principal=current_setting('f.owner')::uuid and state in ('queued','waiting_device','taken')),200::bigint,
  'the owner has 200 live items across three agents');
select ok((r->>'seq')::bigint > 0 and r = jsonb_build_object('seq',(r->>'seq')::bigint,
  'state','dropped','duplicate',false,'terminalReason','queue_full'),'the 200-per-owner bound refuses a sibling queue with space')
from (select pg_temp.agent(pg_temp.matrix('$owner201')) r) refusal;
select is((select count(*) from atum_private.cloud_agent_queue where owner_principal=current_setting('f.owner')::uuid and state in ('queued','waiting_device','taken')),200::bigint,
  'an owner-limit refusal adds no queue row');
delete from atum_private.cloud_agent_queue where agent_principal in (select agent from limit_siblings);
select count(pg_temp.agent(pg_temp.matrix('$restore'||n))) from generate_series(1,10) n;

-- ── Local again ─────────────────────────────────────────────────────────────────────
select is(atum.matrix_agent_set_answering_mode(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'local','cloud')->>'mode','local',
  'with nothing taken, the agent can answer locally again');
select is(pg_temp.agent_err(jsonb_build_object('operation','take','leaseToken',pg_temp.lease())),'P0001:matrix_denied:stale_term','switching back released the cloud term');
select is(pg_temp.agent_err(pg_temp.matrix('$after')),'P0001:matrix_denied:not_eligible','a locally answering agent has no cloud queue');
select is(pg_temp.agent('{"operation":"home"}')->'generation','3'::jsonb,'the home survives the switch');
select is((select count(*) from atum_private.cloud_agent_outbox where state='committed'),6::bigint,'every outcome left exactly one outbox row');
select is((select count(*) from atum_private.cloud_agent_queue where state='queued'),100::bigint,'switching to local retains queued work for a future cloud session');
select * from finish();
rollback;
