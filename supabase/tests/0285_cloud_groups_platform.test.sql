begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(51);
\ir ../../scripts/cloud-file-test-fixture.sql

select set_config('g.controller','16100000-0000-4000-8000-000000000001',true);
select set_config('g.agent_user','@file-agent:authority.test',true);
select set_config('g.owner_user','@owner:authority.test',true);
select set_config('g.room','!cloud-group:authority.test',true);

create function pg_temp.ms() returns bigint language sql volatile as $$
  select floor(extract(epoch from clock_timestamp())*1000)::bigint
$$;
create function pg_temp.caps(p_enabled boolean default true) returns jsonb language sql immutable as $$
  select jsonb_build_object('memoryRead',p_enabled,'memoryWrite',p_enabled,'files',p_enabled,'terminal',p_enabled,
    'code',p_enabled,'web',p_enabled,'browser',p_enabled,'google',p_enabled,'devices',p_enabled,
    'sessionSearch',p_enabled,'ownerChats',p_enabled,'skills',p_enabled,'cron',p_enabled,'mcp',p_enabled,
    'messaging',p_enabled,'delegation',p_enabled)
$$;
create function pg_temp.claim_facts(p_event text,p_epoch bigint,p_patch jsonb default '{}') returns jsonb language sql stable as $$
  select jsonb_build_object('roomId',current_setting('g.room'),'eventId',p_event,
    'agentUserId',current_setting('g.agent_user'),'encrypted',false,'agentMembership','join','ownerMembership','join',
    'senderKind','owner','senderVerified',true,'eventKind','text','mentionsAgent',true,
    'mentionsOtherOwnAgent',false,'mentionsRoom',false,'replyTarget','none','eventAlreadyInvoked',false,
    'members','[]'::jsonb,'audienceComplete',true,'audienceEpoch',p_epoch,
    'freshness',jsonb_build_object('source','authoritative'))||p_patch
$$;
create function pg_temp.claim(p_invocation uuid,p_event text,p_epoch bigint,p_patch jsonb default '{}') returns jsonb language sql volatile as $$
  select atum.cloud_group_claim(current_setting('g.controller')::uuid,current_setting('f.executor')::uuid,repeat('c',64),
    jsonb_build_object('invocationId',p_invocation,'roomId',current_setting('g.room'),'eventId',p_event,
      'agentUserId',current_setting('g.agent_user')),
    pg_temp.claim_facts(p_event,p_epoch,p_patch),pg_temp.caps(),pg_temp.ms())
$$;
create function pg_temp.observe(p_events jsonb) returns jsonb language sql volatile as $$
  select atum.cloud_group_audience_observe(current_setting('g.controller')::uuid,current_setting('f.executor')::uuid,
    repeat('c',64),current_setting('g.agent_user'),current_setting('g.owner_user'),current_setting('g.room'),
    p_events,100,100,'s100','s100')
$$;
create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text;
begin execute p_sql; return 'no error';
exception when others then get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text; return v_state||':'||v_msg; end $$;
create function pg_temp.canonical(p_op text,p_event text,p_fence text default null) returns jsonb language sql volatile as $$
  select atum.matrix_participant_invocation(current_setting('f.owner')::uuid,
    jsonb_strip_nulls(jsonb_build_object('operation',p_op,'roomId',current_setting('g.room'),'eventId',p_event,
      'requestHash',repeat('b',64),'senderDevice','OWNER','executorId',current_setting('f.executor'),
      'invocationId',p_fence)),null,null)
$$;
create function pg_temp.fence(p_invocation uuid,p_event text,p_effect text,p_freshness jsonb default '{"source":"authoritative"}') returns jsonb
language sql volatile as $$
  select atum.cloud_group_fence(current_setting('g.controller')::uuid,current_setting('f.executor')::uuid,repeat('c',64),
    jsonb_build_object('invocationId',p_invocation,'roomId',current_setting('g.room'),'eventId',p_event,
      'agentUserId',current_setting('g.agent_user'),'effect',p_effect),
    jsonb_build_object('roomId',current_setting('g.room'),'eventId',p_event,'agentUserId',current_setting('g.agent_user'),
      'encrypted',false,'agentMembership','join','ownerMembership','join','effect',p_effect,
      'invocationProfile',(select invocation_profile from atum_private.cloud_group_runs where invocation=p_invocation),
      'claimEpoch',(select claim_epoch from atum_private.cloud_group_runs where invocation=p_invocation),
      'audienceEpoch',(select audience_epoch from atum_private.cloud_group_rooms where room=current_setting('g.room')),
      'freshness',p_freshness))
$$;
create function pg_temp.publish(p_invocation uuid,p_event text,p_used text,p_members jsonb default '[]',
  p_freshness jsonb default '{"source":"authoritative"}',p_patch jsonb default '{}') returns jsonb language sql volatile as $$
  select atum.cloud_group_publish(current_setting('g.controller')::uuid,current_setting('f.executor')::uuid,repeat('c',64),
    jsonb_build_object('invocationId',p_invocation,'roomId',current_setting('g.room'),'eventId',p_event,
      'agentUserId',current_setting('g.agent_user'),'profileUsed',p_used),
    jsonb_build_object('roomId',current_setting('g.room'),'eventId',p_event,'agentUserId',current_setting('g.agent_user'),
      'encrypted',false,'agentMembership','join','ownerMembership','join','profileClaimed','full','profileUsed',p_used,
      'members',p_members,'audienceComplete',true,
      'claimEpoch',(select claim_epoch from atum_private.cloud_group_runs where invocation=p_invocation),
      'audienceEpoch',(select audience_epoch from atum_private.cloud_group_rooms where room=current_setting('g.room')),
      'freshness',p_freshness)||p_patch,
    pg_temp.ms())
$$;

select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'atum_private.cloud_group_rooms'::regclass,'atum_private.cloud_group_membership_events'::regclass,
  'atum_private.cloud_group_event_invocations'::regclass,'atum_private.cloud_group_runs'::regclass,
  'atum_private.cloud_group_decisions'::regclass)), 'all group authority tables have RLS defense in depth');
select ok(not has_table_privilege('service_role','atum_private.cloud_group_runs','SELECT')
  and not has_table_privilege('authenticated','atum_private.cloud_group_decisions','SELECT'),
  'neither the controller transport role nor a browser can inspect private decision state');
select ok(has_function_privilege('service_role','atum.cloud_group_claim(uuid,uuid,text,jsonb,jsonb,jsonb,bigint)','EXECUTE')
  and has_function_privilege('service_role','atum.cloud_group_fence(uuid,uuid,text,jsonb,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.cloud_group_membership_unknown(uuid,uuid,text,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.cloud_group_publish(uuid,uuid,text,jsonb,jsonb,bigint)','EXECUTE')
  and not has_function_privilege('authenticated','atum.cloud_group_claim(uuid,uuid,text,jsonb,jsonb,jsonb,bigint)','EXECUTE'),
  'only the service role can call the three controller gates');

select is(pg_temp.observe('[]')->>'audienceEpoch','0','the first authoritative observation initializes epoch zero');

select throws_ok($$select atum_private.cloud_group_profile('[]',null,'{"source":"authoritative"}')$$,
  'P0001','matrix_invalid','cloud_group_profile refuses a NULL completeness fact');
select throws_ok($$select atum_private.cloud_group_profile('[{"userId":"@x:test","membership":"join"}]',true,
  '{"source":"authoritative"}')$$,'P0001','matrix_invalid','cloud_group_profile refuses a member with a missing exact key');
select throws_ok(format($q$select pg_temp.claim(%L,%L,0,'{"senderVerified":null}')$q$,
  '28500000-0000-4000-8000-000000000099'::uuid,'$strict-null'),
  'P0001','matrix_invalid','claim refuses a NULL boolean fact');
select throws_ok(format($q$select pg_temp.claim(%L,%L,0,'{"senderKind":null}')$q$,
  '28500000-0000-4000-8000-000000000097'::uuid,'$strict-null-enum'),
  'P0001','matrix_invalid','claim refuses a NULL enum fact');
select throws_ok(format($q$select atum.cloud_group_claim(%L::uuid,%L::uuid,repeat('c',64),
  jsonb_build_object('invocationId',%L::uuid,'roomId',current_setting('g.room'),'eventId','$strict-missing',
    'agentUserId',current_setting('g.agent_user')),pg_temp.claim_facts('$strict-missing',0)-'mentionsAgent',pg_temp.caps(),pg_temp.ms())$q$,
  current_setting('g.controller'),current_setting('f.executor'),'28500000-0000-4000-8000-000000000098'),
  'P0001','matrix_invalid','claim refuses a missing boolean fact');
select throws_ok($$select atum_private.cloud_group_fence_candidate('{}','{}','full',0,0,0)$$,
  'P0001','matrix_invalid','fence decider refuses missing facts');
select throws_ok($$select atum_private.cloud_group_publish_candidate('{}','{}','full',0,0,0,0)$$,
  'P0001','matrix_invalid','publish decider refuses missing facts');

select set_config('g.full_invocation','28500000-0000-4000-8000-000000000001',true);
select is(pg_temp.claim(current_setting('g.full_invocation')::uuid,'$full',0)->>'profile','full',
  'owner-only addressed claim derives full and records claimEpoch');
select is((select claim_epoch::text||':'||invocation_profile from atum_private.cloud_group_runs
    where invocation=current_setting('g.full_invocation')::uuid),'0:full','the invocation stores its claim epoch and current profile');
create temporary table group_canonical as select pg_temp.canonical('claim','$full') r;
select isnt((select r->>'invocationId' from group_canonical),current_setting('g.full_invocation'),
  'the canonical execution fence remains independent from the group invocation id');
select is((select cloud_group_invocation::text from atum.matrix_invocations where room=current_setting('g.room') and event='$full'),
  current_setting('g.full_invocation'),'the separate canonical column carries the group invocation id');
select set_config('g.old_fence',(select r->>'invocationId' from group_canonical),true);
update atum.matrix_invocations set expires_at=clock_timestamp()-interval '1 second'
  where room=current_setting('g.room') and event='$full' and agent=current_setting('f.agent')::uuid;
select set_config('g.new_fence',pg_temp.canonical('claim','$full')->>'invocationId',true);
select isnt(current_setting('g.new_fence'),current_setting('g.old_fence'),'expired-claim refresh rotates the canonical fence');
select is((select cloud_group_invocation::text from atum.matrix_invocations where room=current_setting('g.room') and event='$full'),
  current_setting('g.full_invocation'),'fence rotation leaves the separate group invocation link untouched');
select is(pg_temp.err(format($q$select pg_temp.canonical('dispatch','$full',%L)$q$,current_setting('g.old_fence'))),
  'P0001:matrix_denied','a zombie executor old token fails dispatch after rotation');
select is(pg_temp.canonical('dispatch','$full',current_setting('g.new_fence'))->>'state','dispatched',
  'the rotated canonical token still dispatches');
select is(pg_temp.err(format($q$select pg_temp.canonical('heartbeat','$full',%L)$q$,current_setting('g.old_fence'))),
  'P0001:matrix_denied','a zombie executor old token fails heartbeat after rotation');
select is(pg_temp.err(format($q$select pg_temp.canonical('complete','$full',%L)$q$,current_setting('g.old_fence'))),
  'P0001:matrix_denied','a zombie executor old token fails complete after rotation');

select is(pg_temp.observe(jsonb_build_array(jsonb_build_object('eventId','$join','userId','@guest:authority.test',
  'membership','join','streamPosition',101)))->>'audienceEpoch','1','a Synapse join event advances the room epoch once');
select is(pg_temp.observe(jsonb_build_array(jsonb_build_object('eventId','$join','userId','@guest:authority.test',
  'membership','join','streamPosition',101)))->>'audienceEpoch','1','the same membership event is idempotent');
select is(pg_temp.observe(jsonb_build_array(jsonb_build_object('eventId','$display','userId','@guest:authority.test',
  'membership','join','streamPosition',101)))->>'audienceEpoch','1',
  'a display-name or avatar-only membership state event does not advance the epoch');
select is(pg_temp.fence(current_setting('g.full_invocation')::uuid,'$full','files')->>'reason','audience_changed',
  'a join between tool calls refuses the next authority-bearing tool');
select is((select invocation_profile||':'||tainted::text from atum_private.cloud_group_runs
    where invocation=current_setting('g.full_invocation')::uuid),'reply_only:true',
  'the fence downgrade atomically and permanently taints the invocation');
select is(pg_temp.fence(current_setting('g.full_invocation')::uuid,'$full','terminal')->>'reason','profile_reply_only',
  'a later effect cannot upgrade or continue the tainted invocation');

update atum_private.cloud_group_rooms set audience_epoch=1 where room=current_setting('g.room');
select set_config('g.leave_invocation','28500000-0000-4000-8000-000000000002',true);
select is(pg_temp.claim(current_setting('g.leave_invocation')::uuid,'$join-leave',1)->>'profile','full',
  'a new invocation claims from the current stable epoch');
select is(pg_temp.observe(jsonb_build_array(
  jsonb_build_object('eventId','$join2','userId','@visitor:authority.test','membership','join','streamPosition',102),
  jsonb_build_object('eventId','$leave2','userId','@visitor:authority.test','membership','leave','streamPosition',103)
  ))->>'audienceEpoch','2','join then leave advances once and never rolls the epoch back');
select is(pg_temp.publish(current_setting('g.leave_invocation')::uuid,'$join-leave','full',
  '[{"userId":"@visitor:authority.test","membership":"leave","kind":"human"}]')->>'reason','profile_downgraded',
  'join-then-leave remains tainted and withholds the full output');

update atum_private.cloud_group_rooms set audience_epoch=2 where room=current_setting('g.room');
select set_config('g.lag_invocation','28500000-0000-4000-8000-000000000003',true);
select is(pg_temp.claim(current_setting('g.lag_invocation')::uuid,'$lag',2)->>'profile','full','lag fixture starts full');
select is(pg_temp.fence(current_setting('g.lag_invocation')::uuid,'$lag','memoryRead',
  '{"source":"projected","observedStreamPosition":5001,"factsStreamPosition":5000}')->>'reason',
  'membership_lagging','lagging membership facts halt instead of reading private context');

select set_config('g.retry_invocation','28500000-0000-4000-8000-000000000004',true);
create temporary table first_retry as select pg_temp.claim(current_setting('g.retry_invocation')::uuid,'$retry',2) r;
create temporary table loser_retry as select pg_temp.claim(current_setting('g.retry_invocation')::uuid,'$retry',2,
  '{"members":[{"userId":"@late:authority.test","membership":"join","kind":"human"}]}') r;
select is((select r from loser_retry),(select r from first_retry),
  'concurrent-identical retry semantics return the atomic first writer decision, not the loser computation');
select is((select count(*) from atum_private.cloud_group_decisions where invocation=current_setting('g.retry_invocation')::uuid and kind='claim'),
  1::bigint,'the unique request key stores one claim decision');

select set_config('g.event_invocation','28500000-0000-4000-8000-000000000005',true);
select is(pg_temp.claim(current_setting('g.event_invocation')::uuid,'$one-event',2)->>'admitted','true','the first event invocation is admitted');
select is(pg_temp.claim('28500000-0000-4000-8000-000000000006','$one-event',2)->>'reason','event_already_invoked',
  'a second invocation for the same trigger event is refused before every other gate');

select is(pg_temp.claim('28500000-0000-4000-8000-000000000007','$encrypted',2,'{"encrypted":true}')::jsonb->>'reason',
  'encrypted_room','encrypted rooms are refused at claim');

select is((select count(*) from atum_private.cloud_group_event_invocations where event='$encrypted'),0::bigint,
  'an ignored claim does not occupy the trigger-event slot');
select is(pg_temp.claim('28500000-0000-4000-8000-000000000008','$encrypted',2)->>'admitted','true',
  'a later legitimate claim for the formerly ignored event can be admitted');

select throws_ok(format($q$select pg_temp.claim(%L,%L,1)$q$,
  '28500000-0000-4000-8000-000000000009'::uuid,'$stale-claim-epoch'),
  'P0001','matrix_denied','claim refuses a supplied claimEpoch that differs from the stored room epoch');
select throws_ok(format($q$select atum.cloud_group_claim(%L::uuid,%L::uuid,repeat('c',64),
  jsonb_build_object('invocationId',%L::uuid,'roomId','!missing-room:authority.test','eventId','$missing-room',
    'agentUserId',current_setting('g.agent_user')),
  pg_temp.claim_facts('$missing-room',0)||jsonb_build_object('roomId','!missing-room:authority.test'),pg_temp.caps(),pg_temp.ms())$q$,
  current_setting('g.controller'),current_setting('f.executor'),'28500000-0000-4000-8000-00000000000a'),
  'P0001','matrix_denied','claim fails closed when its room epoch row is missing');

select set_config('g.unknown_invocation','28500000-0000-4000-8000-00000000000b',true);
select is(pg_temp.claim(current_setting('g.unknown_invocation')::uuid,'$unknown',2)->>'profile','full',
  'the failed-reader fixture begins as a full invocation');
create temporary table unknown_halt as select atum.cloud_group_membership_unknown(
  current_setting('g.controller')::uuid,current_setting('f.executor')::uuid,repeat('c',64),
  jsonb_build_object('invocationId',current_setting('g.unknown_invocation')::uuid,'roomId',current_setting('g.room'),
    'eventId','$unknown','agentUserId',current_setting('g.agent_user'),'effect','files')) r;
select is((select (r->>'reason')||':'||(r->>'rerun') from unknown_halt),'membership_unknown:reply_only',
  'a failed Synapse read returns the contract membership_unknown halt');
select is((select invocation_profile||':'||tainted::text from atum_private.cloud_group_runs
    where invocation=current_setting('g.unknown_invocation')::uuid),'reply_only:true',
  'the failed-reader halt atomically downgrades and taints the invocation');
select is(atum.cloud_group_membership_unknown(current_setting('g.controller')::uuid,current_setting('f.executor')::uuid,
    repeat('c',64),jsonb_build_object('invocationId',current_setting('g.unknown_invocation')::uuid,
      'roomId',current_setting('g.room'),'eventId','$unknown','agentUserId',current_setting('g.agent_user'),'effect','files')),
  (select r from unknown_halt),'the failed-reader halt replays its stored first-writer decision');

select set_config('g.billing_reservation',(select reservation::text from atum_private.cloud_model_grants
  where invocation=current_setting('f.invocation')::uuid),true);
select is(atum.cloud_admission_model_reserve(current_setting('g.billing_reservation')::uuid,'group-full-request','default',100)->>'state',
  'reserved','the aborted full attempt uses the existing cloud model reservation path');
select is(atum.cloud_admission_charge(current_setting('g.billing_reservation')::uuid,'group-full-request',40)->>'chargedMicroProtons',
  '40','consumed full-attempt usage is charged once by request id');
select is(atum.cloud_admission_charge(current_setting('g.billing_reservation')::uuid,'group-full-request',40)->>'chargedMicroProtons',
  '40','an identical charge retry adds nothing');
select is(atum.cloud_admission_model_reserve(current_setting('g.billing_reservation')::uuid,'group-reply-request','default',100)->>'state',
  'reserved','the reply-only rerun is a second model request under the same invocation reservation');
select is(atum.cloud_admission_charge(current_setting('g.billing_reservation')::uuid,'group-reply-request',25)->>'chargedMicroProtons',
  '25','rerun usage is charged once under its own request id');
select is((select sum(charged_micro_protons)::text from atum.cloud_admission_model_calls
    where reservation=current_setting('g.billing_reservation')::uuid and request_key like 'group-%-request'),
  '65','billing totals only the 40 consumed before downgrade plus the 25 reply-only rerun');

select * from finish();
rollback;
