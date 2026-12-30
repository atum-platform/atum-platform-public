begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(58);
\ir fixtures/0467_company_host.seed.sql
create function pg_temp.g(k text) returns uuid language sql as $$select current_setting('d0.'||k)::uuid$$;
update atum_private.company_funding_policy set task_limit=1000,company_daily_limit_micro_protons=500000,
  requester_daily_limit_micro_protons=300000 where company=pg_temp.g('company');
insert into atum_private.company_s2_markers(marker) values ('g1'),('b0');
insert into atum_private.company_s2_policy(company,shared,pairs,brain,model_alias)
  values(pg_temp.g('company'),true,true,true,'nguyet-thuc');
insert into atum_private.company_runtime_cutovers(company,agent,kind,executor,state,partition_channel,partition_room,inventory,retained_digest)
  select company,agent,'company',executor,'serving',pg_temp.g('channel'),room,'{}',repeat('a',64)
  from atum_private.company_ai_agents a join atum_private.company_channel_rooms r using(company)
  where agent=pg_temp.g('agent') and channel=pg_temp.g('channel');
insert into atum_private.company_runtime_cutovers(company,agent,kind,executor,state,member,membership_incarnation,partition_room,inventory,retained_digest)
  select company,agent,'member',executor,'serving',member,membership_incarnation,room,'{}',repeat('a',64)
  from atum_private.company_private_cos_bindings where agent=pg_temp.g('pair');
-- The legacy enrollment is revoked after a serving 0655 cutover.
update atum_private.cloud_enrollments set state='revoked',trust='recovery_needed' where owner=pg_temp.g('company');

-- Pins from pg_proc on the 0659 replay, before applying 0660.
select is((select md5(prosrc) from pg_proc where pronamespace='atum'::regnamespace and proname=fn), expected,
  fn || ' unchanged') from (values
  ('company_s2_session_begin','f6c360c6761cf8bdc10e08c4f9db576c'),
  ('company_s2_session_record','cc1c8f5746d8f536a649146a239034fb'),
  ('company_s2_session_revoked','df2df2a0fd25501cfc9fa2020d7b16de'),
  ('company_s2_sessions_revoke_begin','50dff444c3897d115fd8845890fffa01'),
  ('company_s2_sessions','89f671d57de29ed9115bdc5fcc2427fd'),
  ('host_company_brain','93b78eda3079b2016d3ef938c6a02e55')
) pins(fn,expected);

select is(has_function_privilege(r,fn,'execute'), r='service_role' and exposed, r||' grant for '||fn)
from unnest(array['public','anon','authenticated','service_role']) r cross join (values
  ('atum_private.company_s2_session_withdraw_reason(uuid)',false),
  ('atum.company_s2_session_withdrawal_claim(uuid,integer)',true),
  ('atum.company_s2_session_withdrawal_pending()',true)
) f(fn,exposed);
select throws_ok(format('select atum.company_s2_session_withdrawal_claim(null,%L)',n),'P0001','matrix_invalid',
  'reject limit '||coalesce(n::text,'null')) from unnest(array[null,0,33]) n;
select is(atum.company_s2_session_withdrawal_claim(null,16),
  '{"schemaVersion":1,"items":[],"next":null,"busy":0}'::jsonb,'empty ledger');
select is((select count(*) from atum_private.company_s2_matrix_sessions),0::bigint,'no write');
select is(atum_private.company_s2_session_withdraw_reason(pg_temp.g(k)),null,k||' eligible')
  from unnest(array['agent','pair']) k;
select is(atum.agent_runtime_matrix_session('d0-company-runtime')->>'companyRole','company-cos','shared session allowed');
select is(atum.agent_runtime_matrix_session('d0-pair-runtime')->>'companyRole','member-pair','pair session allowed');

-- Roll each independent denial fixture back before the next one. Verify against
-- the actual credential path, including the revoked predecessor enrollment.
create function pg_temp.denial(k text, change_sql text) returns text language plpgsql as $$
declare reason text; outcome text := 'allowed';
begin
  begin
    execute change_sql;
    reason := atum_private.company_s2_session_withdraw_reason(pg_temp.g(k));
    begin
      perform atum.agent_runtime_matrix_session(case when k='agent' then 'd0-company-runtime' else 'd0-pair-runtime' end);
    exception when raise_exception then outcome := sqlerrm;
    end;
    raise exception sqlstate 'U1400';
  exception when sqlstate 'U1400' then return reason||'/'||outcome;
  end;
end $$;
select is(pg_temp.denial('agent',$$update atum_private.company_ai_agents set enabled=false where agent=pg_temp.g('agent')$$),
  'audience_off/matrix_denied','paused shared agent');
select is(pg_temp.denial('pair',$$update atum_private.company_s2_policy set pairs=false where company=pg_temp.g('company')$$),
  'audience_off/matrix_denied','pairs switch off');
select is(pg_temp.denial('agent',$$update atum_private.company_runtime_cutovers set state='prepared' where agent=pg_temp.g('agent')$$),
  'audience_off/matrix_denied','cutover not serving');
select is(pg_temp.denial('agent',$$delete from atum_private.company_runtime_cutovers where agent=pg_temp.g('agent')$$),
  'audience_off/matrix_denied','cutover removed');
select is(pg_temp.denial('pair',$$insert into atum_private.company_private_cos_erasure_intents
  (membership_incarnation,company,member,agent,executor,home,placement_revision,home_epoch,object_prefix)
  select membership_incarnation,company,member,agent,executor,home,1,1,'v1/'||company||'/'||agent||'/'
    from atum_private.company_private_cos_bindings where agent=pg_temp.g('pair')$$),
  'audience_off/matrix_denied','erasure intent');
select is(pg_temp.denial('agent',$$insert into atum_private.agent_home_tombstones
  (home_id,erasure_id,owner_principal,agent_principal,erase_epoch,requested_locations,status)
  values(gen_random_uuid(),gen_random_uuid(),pg_temp.g('company'),pg_temp.g('agent'),1,'[]','complete')$$),
  'audience_off/matrix_denied','home tombstone');
select is(pg_temp.denial('pair',$$update atum_private.company_private_cos_pairs set state='retired',
  retired_at=statement_timestamp(),purge_at=statement_timestamp()+interval '30 days'
  where company=pg_temp.g('company') and member=pg_temp.g('member')$$),'pair_retired/matrix_denied','pair retired');
select is(pg_temp.denial('pair',$$update atum_private.company_memberships set state='removed'
  where company=pg_temp.g('company') and member=pg_temp.g('member')$$),'pair_retired/matrix_denied','membership removed');
select is(pg_temp.denial('pair',$$update atum_private.company_private_cos_pairs set membership_epoch=membership_epoch+1
  where company=pg_temp.g('company') and member=pg_temp.g('member')$$),'pair_retired/matrix_denied','membership epoch changed');
select is(pg_temp.denial('agent',$$update atum_private.company_workspaces set retired_at=now() where principal=pg_temp.g('company')$$),
  'company_retired/matrix_denied','workspace retired');
select is(pg_temp.denial('agent',$$update atum.principals set state='suspended' where id=pg_temp.g('company')$$),
  'company_retired/matrix_denied','organization suspended');
select is(pg_temp.denial('agent',$$update atum.principals set state='suspended' where id=pg_temp.g('agent')$$),
  'agent_inactive/matrix_denied','agent suspended');

create function pg_temp.add_session(k text, st text, sid text default null) returns void language sql as $$
  insert into atum_private.company_s2_matrix_sessions(agent,company,device_id,generation,computer,incarnation,state,mas_session_id)
    select agent,owner,'ATUM_HERMES_'||replace(agent::text,'-',''),generation,computer,incarnation,st,sid
      from atum_private.agent_runtime where agent=pg_temp.g(k)
$$;
select pg_temp.add_session('agent','live','First');
select is(atum.company_s2_session_withdrawal_claim(null,16)->'items','[]'::jsonb,'serving agent skipped');
select is(atum.company_s2_sessions(pg_temp.g('agent'))#>'{open,0}' @> '{"state":"live","sessionId":"First"}',true,'live unchanged');
update atum_private.company_s2_matrix_sessions set state='revoking' where mas_session_id='First';
select pg_temp.add_session('agent','issuing');
select is(atum.company_s2_session_withdrawal_claim(null,16)->'items',
  jsonb_build_array(jsonb_build_object('agent',pg_temp.g('agent'),'reason',null,'revoke',array['First'])),
  'only superseded ID for eligible agent in rotation');
select is((select count(*) from atum_private.company_s2_matrix_sessions where state='issuing'),1::bigint,'issue in flight preserved');
select atum.company_s2_session_revoked(pg_temp.g('agent'),'First');
select pg_temp.add_session('agent','live','Second');
update atum_private.company_ai_agents set enabled=false where agent=pg_temp.g('agent');
select is(atum.company_s2_session_withdrawal_pending(),
  '{"schemaVersion":1,"withdrawableAgents":1,"revoking":0,"oldestRevokingAt":null}'::jsonb,'one agent with two open rows');
select is(atum.company_s2_session_withdrawal_claim(null,16)->'items',
  jsonb_build_array(jsonb_build_object('agent',pg_temp.g('agent'),'reason','audience_off','revoke',array['Second'])),
  'withdraw live session');
select is(atum.company_s2_session_withdrawal_pending(),jsonb_build_object('schemaVersion',1,'withdrawableAgents',0,'revoking',1,
  'oldestRevokingAt',(select created_at from atum_private.company_s2_matrix_sessions where mas_session_id='Second')),
  'pending includes oldest outstanding session');
select is(atum.company_s2_session_revoked(pg_temp.g('agent'),'Second'),'{"schemaVersion":1,"revoked":true}'::jsonb,'ack');
select is(atum.company_s2_sessions(pg_temp.g('agent'))->'open','[]'::jsonb,'issuing discarded and revoked receipt complete');
select is(atum.company_s2_session_withdrawal_pending(),
  '{"schemaVersion":1,"withdrawableAgents":0,"revoking":0,"oldestRevokingAt":null}'::jsonb,'nothing pending');
select pg_temp.add_session('pair','issuing');
select is(atum.company_s2_session_withdrawal_claim(null,16)->'items','[]'::jsonb,'issuing only yields no MAS work');
select is(atum.company_s2_sessions(pg_temp.g('pair'))->'open','[]'::jsonb,'withdrawn issue removed');

-- A 0659 retired reader cannot clear its reset until Shell confirms all IDs.
insert into atum_private.company_brain_instances(company,computer,edge_port)
  select owner,computer,33000 from atum_private.agent_runtime where agent=pg_temp.g('agent');
insert into atum_private.company_brain_context_resets(agent,company,context_epoch,home_computer,home_incarnation,home_generation)
  select agent,owner,1,computer,incarnation,generation from atum_private.agent_runtime where agent=pg_temp.g('agent');
create function pg_temp.report() returns jsonb language sql as $$
  select atum.host_company_brain(computer,incarnation,encode(sha256('d0-host-secret'::bytea),'hex'),owner,
    'retired_reset_report',jsonb_build_object('agent',agent,'generation',generation,'contextEpoch',1,
      'evidence',jsonb_build_object('issued_at',statement_timestamp(),'runtime',jsonb_build_object('agent_id',agent,
        'host_id',computer,'runtime_generation',generation),'items',jsonb_build_array(
        jsonb_build_object('kind','container','state','exited','observed_at',statement_timestamp()),
        jsonb_build_object('kind','conversation_stores','state','deleted','observed_at',statement_timestamp())))))
  from atum_private.agent_runtime where agent=pg_temp.g('agent')
$$;
select pg_temp.add_session('agent','live','Retired');
select is(pg_temp.report()->>'waiting','sessions','0659 initiates revocation and waits for Shell');
select is(atum.company_s2_session_withdrawal_claim(null,16)#>'{items,0,revoke}','["Retired"]'::jsonb,'claim drains 0659 work');
select atum.company_s2_session_revoked(pg_temp.g('agent'),'Retired');
select is(atum.company_brain_status(pg_temp.g('company'))#>>'{resets,0,waiting}','host_report','receipt unblocks host');
select is(pg_temp.report()->>'cleared','true','next host report completes the reset');

select pg_temp.add_session('agent','revoking','Batch'||i) from generate_series(1,65) i;
select pg_temp.add_session('pair','revoking','Pair');
select is(jsonb_array_length(item->'revoke'),64,'at most 64 IDs per agent')
  from jsonb_array_elements(atum.company_s2_session_withdrawal_claim(null,32)->'items') item
  where item->>'agent'=current_setting('d0.agent');
select is(atum.company_s2_session_withdrawal_claim(null,1)->>'next',
  least(pg_temp.g('agent'),pg_temp.g('pair'))::text,'full page advances cursor');
select is(atum.company_s2_session_withdrawal_claim(least(pg_temp.g('agent'),pg_temp.g('pair')),1)#>>'{items,0,agent}',
  greatest(pg_temp.g('agent'),pg_temp.g('pair'))::text,'skip stuck first agent on next page');
select * from finish();
rollback;
