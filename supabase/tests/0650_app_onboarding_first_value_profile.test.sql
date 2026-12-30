-- 0650: First-value profile as server policy on atum_private.app_bots and
-- immutable delivery snapshot on atum_private.app_onboarding_first_value_deliveries
-- (Plug-and-Play Platform Architecture Wave A, Slice A2, PR 2).
-- 100% self-contained in begin; ... rollback; makes no assumptions about prior
-- bot_api_apps state for moon/andy.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(72);

\set owner '65000000-0000-4000-8000-000000000001'
\set host '65000000-0000-4000-8000-0000000000f1'
\set inst '65000000-0000-4000-8000-0000000000f2'
\set moon '00000000-0000-4000-8000-000000000002'
\set andy '00000000-0000-4000-8000-000000000003'
\set moon_ver '65000000-0000-4000-8000-000000000012'
\set andy_ver '65000000-0000-4000-8000-000000000013'
\set acme '65000000-0000-4000-8000-0000000000a1'
\set acme_ver '65000000-0000-4000-8000-0000000000a2'
\set beta '65000000-0000-4000-8000-0000000000b1'
\set beta_ver '65000000-0000-4000-8000-0000000000b2'

-- 1. Schema, backfill, indexes, and client-trust privileges --------------------------------------
select has_column('atum_private','app_bots','first_value_profile',
  'app_bots has server-owned first_value_profile column');
select has_column('atum_private','app_onboarding_first_value_deliveries','first_value_profile',
  'app_onboarding_first_value_deliveries has immutable first_value_profile snapshot column');

select is((select first_value_profile from atum_private.app_bots where slug='moon'),
  'teaser_v1','Moon first_value_profile backfilled to teaser_v1');
select is((select first_value_profile from atum_private.app_bots where slug='andy'),
  'welcome_v1','Andy first_value_profile backfilled to welcome_v1');
select is((select first_value_profile from atum_private.app_bots where slug='skinexa'),
  null::text,'Skinexa first_value_profile defaults to null');
select is((select count(*)::integer from atum_private.app_bots
    where slug not in ('moon','andy') and first_value_profile is not null),
  0,'all other seeded bots default to null first_value_profile');

select ok(exists(
  select 1 from pg_indexes
  where schemaname='atum_private' and tablename='app_onboarding_first_value_deliveries'
    and indexname='app_onboarding_first_value_pending_idx'
    and indexdef like '%WHERE (state = ''pending''::text)%'
), 'pending partial index stays intact and scoped to pending');
select ok(exists(
  select 1 from pg_indexes
  where schemaname='atum_private' and tablename='app_onboarding_first_value_deliveries'
    and indexname='app_onboarding_first_value_lease_idx'
    and indexdef like '%WHERE (state = ''delivering''::text)%'
), 'lease partial index stays intact and scoped to delivering');

select ok(not has_table_privilege(r,'atum_private.app_onboarding_first_value_deliveries','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege(r,'atum_private.app_bots','SELECT,INSERT,UPDATE,DELETE'),
  r||' has no direct access to app_bots or first-value deliveries')
from unnest(array['anon','authenticated','service_role']) r;

select ok(not has_function_privilege(r,'atum_private.enqueue_app_onboarding_first_value()','EXECUTE')
  and not has_function_privilege(r,'atum_private.guard_app_onboarding_first_value_profile()','EXECUTE'),
  r||' cannot execute private first-value triggers')
from unnest(array['anon','authenticated','service_role']) r;

select ok(not has_function_privilege(r,'atum.claim_app_onboarding_first_value_delivery(integer,text)','EXECUTE')
  and not has_function_privilege(r,'atum.prepare_app_onboarding_first_value_delivery(uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege(r,'atum.settle_app_onboarding_first_value_delivery(uuid,uuid,boolean,text,text,text,text,integer)','EXECUTE')
  and not has_function_privilege(r,'atum.app_bot_onboarding_first_value(uuid,text,text,uuid,text,uuid,uuid,text)','EXECUTE'),
  r||' has zero execute privilege on first-value RPCs')
from unnest(array['anon','authenticated']) r;

select ok(has_function_privilege('service_role','atum.claim_app_onboarding_first_value_delivery(integer,text)','EXECUTE')
  and has_function_privilege('service_role','atum.prepare_app_onboarding_first_value_delivery(uuid,uuid,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.settle_app_onboarding_first_value_delivery(uuid,uuid,boolean,text,text,text,text,integer)','EXECUTE')
  and has_function_privilege('service_role','atum.app_bot_onboarding_first_value(uuid,text,text,uuid,text,uuid,uuid,text)','EXECUTE'),
  'service_role retains execute on all four public first-value RPCs');

-- 2. Bot policy CHECK constraint -----------------------------------------------------------------
insert into atum.apps(id,slug,display_name,verification_tier,status) values
  (:'acme','acme','Acme','unverified','disabled'),
  (:'beta','beta','Beta','unverified','disabled');
select atum.app_bot_enroll('0650 tap',:'acme','/specialists/acme-bot.png',repeat('a',64),1,'purchase',false);
select atum.app_bot_enroll('0650 tap',:'beta','/specialists/beta-bot.png',repeat('b',64),1,'purchase',false);

select is((select first_value_profile from atum_private.app_bots where slug='acme'),
  null::text,'newly enrolled synthetic bot starts with null first_value_profile');

select throws_ok(format($$update atum_private.app_bots set first_value_profile=%L where slug='acme'$$,bad),
  '23514',null,'app_bots.first_value_profile rejects '||bad)
from unnest(array['','unknown_v1','TEASER_V1','WELCOME_V1','teaser_v1 ','atum.app-onboarding-first-value/1']) bad;

-- 3. Fixture setup for owner, host, Moon, Andy, Acme (null profile), Beta (welcome_v1) -----------
insert into atum.principals(id,kind,state) values(:'owner','human','active');
insert into atum.principal_identities(issuer,subject,principal)
values('https://tap0650.example','TAP0650',:'owner');
insert into atum_private.human_matrix_users(principal,issuer,mas_user,matrix_user)
values(:'owner','https://tap0650.example','TAP0650','@person0650:atumplatform.com');
select atum.app_bot_host_add('0650 tap',:'host',repeat('e',64));

insert into atum.app_versions(
  id,app_id,version,runtime_kind,protocol_version,config_digest,status,
  conformance_status,conformance_evidence_digest,conformance_checked_at,approved_at)
values
  (:'moon_ver',:'moon','650.moon.1','internal',2,repeat('1',64),'approved','passed',repeat('2',64),clock_timestamp(),clock_timestamp()),
  (:'andy_ver',:'andy','650.andy.1','internal',2,repeat('3',64),'approved','passed',repeat('4',64),clock_timestamp(),clock_timestamp()),
  (:'acme_ver',:'acme','650.acme.1','internal',2,repeat('5',64),'approved','passed',repeat('6',64),clock_timestamp(),clock_timestamp()),
  (:'beta_ver',:'beta','650.beta.1','internal',2,repeat('7',64),'approved','passed',repeat('8',64),clock_timestamp(),clock_timestamp());

update atum.apps set active_version_id=:'moon_ver',status='active',launch_policy='linked_only',connection_required=true where id=:'moon';
update atum.apps set active_version_id=:'andy_ver',status='active',launch_policy='linked_only',connection_required=true where id=:'andy';
update atum.apps set active_version_id=:'acme_ver',status='active',launch_policy='linked_only',connection_required=true where id=:'acme';
update atum.apps set active_version_id=:'beta_ver',status='active',launch_policy='linked_only',connection_required=true where id=:'beta';

insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri) values
  (:'moon',:'moon_ver','https://moon.example/linked'),
  (:'andy',:'andy_ver','https://andy.example/linked'),
  (:'acme',:'acme_ver','https://acme.example/linked'),
  (:'beta',:'beta_ver','https://beta.example/linked');

select atum.configure_app_launch_eligibility(app_id,true,'0650 tap',false)
from (values (:'moon'::uuid),(:'andy'::uuid),(:'acme'::uuid),(:'beta'::uuid)) v(app_id);

update atum_private.app_bots
  set issuer='https://mas.tap0650/',
      mas_user='TAP0650'||upper(slug),
      matrix_user='@app-'||slug||':atumplatform.com',
      state='active',
      lease_holder=:'inst',
      lease_expires_at=clock_timestamp()+interval '10 minutes'
  where slug in ('moon','andy','acme','beta');

-- Record current disclosure consent and canonical rooms for all four bots.
select atum.app_bot_consent(:'owner',b.slug,b.disclosure_version,'vi','ios')
from atum_private.app_bots b where b.slug in ('moon','andy','acme','beta');
select atum_private.canonical_room_record(:'owner',b.app_id,null,'!'||b.slug||'0650:atumplatform.com')
from atum_private.app_bots b where b.slug in ('moon','andy','acme','beta');

-- Helper to run a full guarded link confirmation and mark lifecycle delivered.
create function pg_temp.confirm_link(p_app uuid, p_ver uuid, p_slug text, p_tag text)
returns jsonb language plpgsql as $$
declare
  init_id uuid;
  v_claim_id uuid;
  disc integer;
  h1 text := encode(extensions.digest(p_tag||':1','sha256'),'hex');
  h2 text := encode(extensions.digest(p_tag||':2','sha256'),'hex');
  h3 text := encode(extensions.digest(p_tag||':3','sha256'),'hex');
  h4 text := encode(extensions.digest(p_tag||':4','sha256'),'hex');
  h5 text := encode(extensions.digest(p_tag||':5','sha256'),'hex');
  res jsonb;
begin
  select disclosure_version into disc from atum_private.app_bots where app_id=p_app;
  init_id := (atum.matrix_issue_app_link_initiation_v2(
    '65000000-0000-4000-8000-000000000001',p_app,'ios',h1,h2,
    'https://api.atumplatform.com/atum/app-link/'||repeat(substr(h1,1,1),43),120,1800)->>'initiation_id')::uuid;
  perform atum.bind_app_link_initiation_v2(h1,h2,true);
  v_claim_id := (atum.create_bound_app_claim(
    p_app,p_ver,repeat(substr(h2,1,1),43),'0650-'||p_tag,600,
    'https://'||p_slug||'.example/linked',h3,h4,h2)->>'claim_id')::uuid;
  perform atum.matrix_attach_app_claim(h3,h5);
  res := atum.matrix_confirm_app_link_guarded(
    '65000000-0000-4000-8000-000000000001',p_app,init_id,h5,'ios',disc,'provider_page');
  update atum.app_claim_lifecycle_outbox set delivered_at=clock_timestamp()
    where atum.app_claim_lifecycle_outbox.claim_id=v_claim_id
      and event_type='claim.redeemed';
  return jsonb_build_object('initiation_id',init_id,'claim_id',v_claim_id,'replay',res->>'replay');
end $$;

-- 4. Synthetic 3rd bot (`acme`) with NULL profile produces NO job --------------------------------
select set_config('t650.acme_link', pg_temp.confirm_link(:'acme',:'acme_ver','acme','acme-null')::text, true);
select is((current_setting('t650.acme_link')::jsonb)->>'replay','false',
  'unsupported bot link confirms normally');
select is((select count(*)::integer from atum_private.app_onboarding_first_value_deliveries where app_id=:'acme'),
  0,'bot with null first_value_profile enqueues zero first-value delivery jobs');

-- 5. Pending null-snapshot row is never claimed, reconciles to skipped_unsupported, and CHECK enforces shape
create function pg_temp.insert_acme_delivery(p_profile text) returns void language sql as $$
insert into atum_private.app_onboarding_first_value_deliveries(
  principal,app_id,app_version_id,initiation_id,claim_id,installation_id,link_epoch,pairwise_subject,first_value_profile)
select c.principal,c.app_id,c.app_version_id,
  ((current_setting('t650.acme_link')::jsonb)->>'initiation_id')::uuid,
  c.id,c.installation_id,1,c.pairwise_subject,p_profile
from atum.app_claims c
where c.id=((current_setting('t650.acme_link')::jsonb)->>'claim_id')::uuid;
$$;

-- Exercise the column CHECK at insert; subsequent changes are rejected by the trigger.
select throws_ok(format('select pg_temp.insert_acme_delivery(%L)',bad),
  '23514',null,'deliveries.first_value_profile rejects '||bad)
from unnest(array['','unknown_v1','TEASER_V1','WELCOME_V1']) bad;

select pg_temp.insert_acme_delivery(null);
select is(atum.claim_app_onboarding_first_value_delivery(60,'acme'),null::jsonb,
  'claim never picks up a pending delivery whose first_value_profile snapshot is null');

select throws_ok($$
  update atum_private.app_onboarding_first_value_deliveries
     set first_value_profile='teaser_v1' where app_id='65000000-0000-4000-8000-0000000000a1'
$$, '55000', 'app_onboarding_first_value_profile_immutable',
  'a null delivery snapshot cannot be retroactively assigned a profile');

-- Reconcile null-snapshot pending row to skipped_unsupported.
select lives_ok($$
  update atum_private.app_onboarding_first_value_deliveries
    set state='skipped_unsupported', last_error_code='profile_unsupported', updated_at=clock_timestamp()
  where app_id='65000000-0000-4000-8000-0000000000a1' and state='pending' and first_value_profile is null
$$, 'pending null-snapshot row transitions cleanly to skipped_unsupported with profile_unsupported');

select is((select state||'|'||last_error_code from atum_private.app_onboarding_first_value_deliveries where app_id=:'acme'),
  'skipped_unsupported|profile_unsupported','reconciled row retains exact skipped_unsupported shape');

-- Reject invalid state name and every invalid skipped_unsupported row shape.
select throws_ok($$
  update atum_private.app_onboarding_first_value_deliveries
    set state='bogus_state' where app_id='65000000-0000-4000-8000-0000000000a1'
$$, '23514', null, 'state CHECK rejects unknown state bogus_state');

select throws_ok($$
  update atum_private.app_onboarding_first_value_deliveries
    set last_error_code=null where app_id='65000000-0000-4000-8000-0000000000a1'
$$, '23514', null, 'skipped_unsupported requires last_error_code = profile_unsupported (not null)');

select throws_ok($$
  update atum_private.app_onboarding_first_value_deliveries
    set last_error_code='other_reason' where app_id='65000000-0000-4000-8000-0000000000a1'
$$, '23514', null, 'skipped_unsupported rejects non-profile_unsupported last_error_code');

select throws_ok($$
  update atum_private.app_onboarding_first_value_deliveries
    set lease_token=gen_random_uuid() where app_id='65000000-0000-4000-8000-0000000000a1'
$$, '23514', null, 'skipped_unsupported forbids lease_token');

select throws_ok($$
  update atum_private.app_onboarding_first_value_deliveries
    set lease_expires_at=clock_timestamp() where app_id='65000000-0000-4000-8000-0000000000a1'
$$, '23514', null, 'skipped_unsupported forbids lease_expires_at');

select throws_ok($$
  update atum_private.app_onboarding_first_value_deliveries
    set delivered_at=clock_timestamp() where app_id='65000000-0000-4000-8000-0000000000a1'
$$, '23514', null, 'skipped_unsupported forbids delivered_at');

select throws_ok($$
  update atum_private.app_onboarding_first_value_deliveries
    set event_id='$bad' where app_id='65000000-0000-4000-8000-0000000000a1'
$$, '23514', null, 'skipped_unsupported forbids event_id');

select throws_ok($$
  update atum_private.app_onboarding_first_value_deliveries
    set marker='welcome' where app_id='65000000-0000-4000-8000-0000000000a1'
$$, '23514', null, 'skipped_unsupported forbids marker');

select throws_ok($$
  update atum_private.app_onboarding_first_value_deliveries
    set response_digest=repeat('a',64) where app_id='65000000-0000-4000-8000-0000000000a1'
$$, '23514', null, 'skipped_unsupported forbids response_digest');

-- 6. Moon enqueue copies immutable snapshot, claim projects it, drift refuses at prepare/authorize/settle
select set_config('t650.moon_link', pg_temp.confirm_link(:'moon',:'moon_ver','moon','moon-1')::text, true);
select is((select first_value_profile from atum_private.app_onboarding_first_value_deliveries
  where claim_id=((current_setting('t650.moon_link')::jsonb)->>'claim_id')::uuid),
  'teaser_v1','Moon link confirmation copies teaser_v1 into delivery snapshot');

-- Snapshot immutability once populated.
select throws_ok($$
  update atum_private.app_onboarding_first_value_deliveries
    set first_value_profile='welcome_v1'
  where claim_id=((current_setting('t650.moon_link')::jsonb)->>'claim_id')::uuid
$$, '55000', 'app_onboarding_first_value_profile_immutable',
  'delivery first_value_profile snapshot cannot be mutated to another profile');

select throws_ok($$
  update atum_private.app_onboarding_first_value_deliveries
    set first_value_profile=null
  where claim_id=((current_setting('t650.moon_link')::jsonb)->>'claim_id')::uuid
$$, '55000', 'app_onboarding_first_value_profile_immutable',
  'delivery first_value_profile snapshot cannot be cleared to null');

-- Claim projects first_value_profile alongside unchanged lease envelope profile.
select set_config('t650.moon_claim',
  atum.app_bot_onboarding_first_value(:'host',repeat('e',64),'moon',:'inst','claim')::text, true);
select is((current_setting('t650.moon_claim')::jsonb)->>'profile','atum.app-onboarding-first-value/1',
  'claim keeps lease envelope profile untouched');
select is((current_setting('t650.moon_claim')::jsonb)->>'first_value_profile','teaser_v1',
  'claim projects first_value_profile from delivery snapshot');

-- Drift at prepare (changed to welcome_v1, and cleared to null).
update atum_private.app_bots set first_value_profile='welcome_v1' where slug='moon';
select throws_ok($$
  select atum.prepare_app_onboarding_first_value_delivery(
    ((current_setting('t650.moon_claim')::jsonb)->>'delivery_id')::uuid,
    ((current_setting('t650.moon_claim')::jsonb)->>'lease_token')::uuid,
    jsonb_build_object(
      'msgtype','m.text','body','Lá số của bạn đã sẵn sàng',
      'com.atum.app_onboarding',jsonb_build_object(
        'profile','atum.app-onboarding-first-value/1',
        'delivery_id',(current_setting('t650.moon_claim')::jsonb)->>'delivery_id',
        'app_slug','moon','marker','fresh_teaser',
        'actions',jsonb_build_array(jsonb_build_object('route_id','readings','label','Xem lá số'))
      )
    )
  )
$$, '42501', 'app_onboarding_first_value_profile_mismatch',
  'prepare refuses with profile_mismatch when bot profile drifts to welcome_v1');

update atum_private.app_bots set first_value_profile=null where slug='moon';
select throws_ok($$
  select atum.prepare_app_onboarding_first_value_delivery(
    ((current_setting('t650.moon_claim')::jsonb)->>'delivery_id')::uuid,
    ((current_setting('t650.moon_claim')::jsonb)->>'lease_token')::uuid,
    jsonb_build_object(
      'msgtype','m.text','body','Lá số của bạn đã sẵn sàng',
      'com.atum.app_onboarding',jsonb_build_object(
        'profile','atum.app-onboarding-first-value/1',
        'delivery_id',(current_setting('t650.moon_claim')::jsonb)->>'delivery_id',
        'app_slug','moon','marker','fresh_teaser',
        'actions',jsonb_build_array(jsonb_build_object('route_id','readings','label','Xem lá số'))
      )
    )
  )
$$, '42501', 'app_onboarding_first_value_profile_mismatch',
  'prepare refuses with profile_mismatch when bot profile drifts to null');

-- Failure settlement (delivered=false) still succeeds during drift to release the lease with profile_mismatch.
select is(atum.settle_app_onboarding_first_value_delivery(
  ((current_setting('t650.moon_claim')::jsonb)->>'delivery_id')::uuid,
  ((current_setting('t650.moon_claim')::jsonb)->>'lease_token')::uuid,
  false,null,null,null,'profile_mismatch',5),
  'retry_scheduled','failure settlement records profile_mismatch cleanly during drift');
select is((select state||'|'||last_error_code||'|'||first_value_profile
  from atum_private.app_onboarding_first_value_deliveries
  where delivery_id=((current_setting('t650.moon_claim')::jsonb)->>'delivery_id')::uuid),
  'pending|profile_mismatch|teaser_v1','failure settlement preserves immutable snapshot');

-- Restore Moon profile, re-claim, verify wrong marker rejected on prepare, then prepare valid content.
update atum_private.app_bots set first_value_profile='teaser_v1' where slug='moon';
update atum_private.app_onboarding_first_value_deliveries
  set next_attempt_at=clock_timestamp()-interval '1 second'
  where delivery_id=((current_setting('t650.moon_claim')::jsonb)->>'delivery_id')::uuid;
select set_config('t650.moon_claim2',
  atum.app_bot_onboarding_first_value(:'host',repeat('e',64),'moon',:'inst','claim')::text, true);

select throws_ok($$
  select atum.prepare_app_onboarding_first_value_delivery(
    ((current_setting('t650.moon_claim2')::jsonb)->>'delivery_id')::uuid,
    ((current_setting('t650.moon_claim2')::jsonb)->>'lease_token')::uuid,
    jsonb_build_object(
      'msgtype','m.text','body','wrong marker',
      'com.atum.app_onboarding',jsonb_build_object(
        'profile','atum.app-onboarding-first-value/1',
        'delivery_id',(current_setting('t650.moon_claim2')::jsonb)->>'delivery_id',
        'app_slug','moon','marker','welcome','actions','[]'::jsonb
      )
    )
  )
$$, '22023', 'app_onboarding_first_value_content_invalid',
  'prepare rejects welcome marker for teaser_v1 delivery snapshot');

select is(atum.prepare_app_onboarding_first_value_delivery(
  ((current_setting('t650.moon_claim2')::jsonb)->>'delivery_id')::uuid,
  ((current_setting('t650.moon_claim2')::jsonb)->>'lease_token')::uuid,
  jsonb_build_object(
    'msgtype','m.text','body','Lá số của bạn đã sẵn sàng',
    'com.atum.app_onboarding',jsonb_build_object(
      'profile','atum.app-onboarding-first-value/1',
      'delivery_id',(current_setting('t650.moon_claim2')::jsonb)->>'delivery_id',
      'app_slug','moon','marker','fresh_teaser',
      'actions',jsonb_build_array(jsonb_build_object('route_id','readings','label','Xem lá số'))
    )
  )
), true, 'prepare succeeds with matching profile and teaser_v1 marker');

-- Drift at authorize (changed to welcome_v1, and cleared to null).
update atum_private.app_bots set first_value_profile='welcome_v1' where slug='moon';
select throws_ok($$
  select atum.app_bot_onboarding_first_value(
    '65000000-0000-4000-8000-0000000000f1',repeat('e',64),'moon',
    '65000000-0000-4000-8000-0000000000f2','authorize',
    ((current_setting('t650.moon_claim2')::jsonb)->>'delivery_id')::uuid,
    ((current_setting('t650.moon_claim2')::jsonb)->>'lease_token')::uuid
  )
$$, '42501', 'app_onboarding_first_value_profile_mismatch',
  'authorize refuses with profile_mismatch when bot profile drifts to welcome_v1');

update atum_private.app_bots set first_value_profile=null where slug='moon';
select throws_ok($$
  select atum.app_bot_onboarding_first_value(
    '65000000-0000-4000-8000-0000000000f1',repeat('e',64),'moon',
    '65000000-0000-4000-8000-0000000000f2','authorize',
    ((current_setting('t650.moon_claim2')::jsonb)->>'delivery_id')::uuid,
    ((current_setting('t650.moon_claim2')::jsonb)->>'lease_token')::uuid
  )
$$, '42501', 'app_onboarding_first_value_profile_mismatch',
  'authorize refuses with profile_mismatch when bot profile drifts to null');

-- Restore Moon profile -> authorize succeeds and projects first_value_profile.
update atum_private.app_bots set first_value_profile='teaser_v1' where slug='moon';
select set_config('t650.moon_auth',
  atum.app_bot_onboarding_first_value(
    :'host',repeat('e',64),'moon',:'inst','authorize',
    ((current_setting('t650.moon_claim2')::jsonb)->>'delivery_id')::uuid,
    ((current_setting('t650.moon_claim2')::jsonb)->>'lease_token')::uuid
  )::text, true);
select is((current_setting('t650.moon_auth')::jsonb)->>'first_value_profile','teaser_v1',
  'authorize projects first_value_profile from delivery snapshot');

-- Drift at settle (both direct settle RPC and host wrapper settle).
update atum_private.app_bots set first_value_profile='welcome_v1' where slug='moon';
select throws_ok($$
  select atum.settle_app_onboarding_first_value_delivery(
    ((current_setting('t650.moon_claim2')::jsonb)->>'delivery_id')::uuid,
    ((current_setting('t650.moon_claim2')::jsonb)->>'lease_token')::uuid,
    true,'$moon-drift','fresh_teaser',(current_setting('t650.moon_auth')::jsonb)->>'content_digest',null,30
  )
$$, '42501', 'app_onboarding_first_value_profile_mismatch',
  'direct settle refuses with profile_mismatch when bot profile drifts to welcome_v1');

update atum_private.app_bots set first_value_profile=null where slug='moon';
select throws_ok($$
  select atum.app_bot_onboarding_first_value(
    '65000000-0000-4000-8000-0000000000f1',repeat('e',64),'moon',
    '65000000-0000-4000-8000-0000000000f2','settle',
    ((current_setting('t650.moon_claim2')::jsonb)->>'delivery_id')::uuid,
    ((current_setting('t650.moon_claim2')::jsonb)->>'lease_token')::uuid,
    '$moon-drift-null'
  )
$$, '42501', 'app_onboarding_first_value_profile_mismatch',
  'host wrapper settle refuses with profile_mismatch when bot profile drifts to null');

-- Restore Moon profile -> host wrapper settle succeeds.
update atum_private.app_bots set first_value_profile='teaser_v1' where slug='moon';
select is(atum.app_bot_onboarding_first_value(
  :'host',repeat('e',64),'moon',:'inst','settle',
  ((current_setting('t650.moon_claim2')::jsonb)->>'delivery_id')::uuid,
  ((current_setting('t650.moon_claim2')::jsonb)->>'lease_token')::uuid,
  '$moon-0650-ok'
)->>'state', 'delivered', 'Moon settles cleanly once bot profile matches snapshot');

-- 7. Andy end-to-end with welcome_v1 snapshot ----------------------------------------------------
select set_config('t650.andy_link', pg_temp.confirm_link(:'andy',:'andy_ver','andy','andy-1')::text, true);
select is((select first_value_profile from atum_private.app_onboarding_first_value_deliveries
  where claim_id=((current_setting('t650.andy_link')::jsonb)->>'claim_id')::uuid),
  'welcome_v1','Andy link confirmation copies welcome_v1 into delivery snapshot');
select set_config('t650.andy_claim',
  atum.app_bot_onboarding_first_value(:'host',repeat('e',64),'andy',:'inst','claim')::text, true);
select is((current_setting('t650.andy_claim')::jsonb)->>'first_value_profile','welcome_v1',
  'Andy claim projects welcome_v1');
select is(atum.prepare_app_onboarding_first_value_delivery(
  ((current_setting('t650.andy_claim')::jsonb)->>'delivery_id')::uuid,
  ((current_setting('t650.andy_claim')::jsonb)->>'lease_token')::uuid,
  jsonb_build_object(
    'msgtype','m.text','body','Liên kết xong rồi. Bạn đang bận lòng điều gì? Cứ kể mình nghe nhé.',
    'com.atum.app_onboarding',jsonb_build_object(
      'profile','atum.app-onboarding-first-value/1',
      'delivery_id',(current_setting('t650.andy_claim')::jsonb)->>'delivery_id',
      'app_slug','andy','marker','welcome','actions','[]'::jsonb
    )
  )
), true, 'Andy prepare succeeds with welcome_v1 marker');
select is(atum.app_bot_onboarding_first_value(
  :'host',repeat('e',64),'andy',:'inst','settle',
  ((current_setting('t650.andy_claim')::jsonb)->>'delivery_id')::uuid,
  ((current_setting('t650.andy_claim')::jsonb)->>'lease_token')::uuid,
  '$andy-0650-ok'
)->>'state', 'delivered', 'Andy settles cleanly with welcome_v1');

-- 8. Snapshot-driven marker validation with zero slug hardcoding (synthetic bots acme & beta) ----
-- Configure acme as teaser_v1 (disconnecting its previous null-profile link first) and beta as welcome_v1.
select atum.matrix_member_disconnect_app_account(:'owner',:'acme');
update atum_private.app_bots set first_value_profile='teaser_v1' where slug='acme';
select set_config('t650.acme_t', pg_temp.confirm_link(:'acme',:'acme_ver','acme','acme-teaser')::text, true);
select is((select first_value_profile from atum_private.app_onboarding_first_value_deliveries
  where claim_id=((current_setting('t650.acme_t')::jsonb)->>'claim_id')::uuid),
  'teaser_v1','synthetic bot acme with teaser_v1 enqueues delivery with teaser_v1 snapshot');
select set_config('t650.acme_claim',
  atum.claim_app_onboarding_first_value_delivery(60,'acme')::text, true);
select is((current_setting('t650.acme_claim')::jsonb)->>'first_value_profile','teaser_v1',
  'synthetic bot acme claim projects teaser_v1');
select throws_ok($$
  select atum.settle_app_onboarding_first_value_delivery(
    ((current_setting('t650.acme_claim')::jsonb)->>'delivery_id')::uuid,
    ((current_setting('t650.acme_claim')::jsonb)->>'lease_token')::uuid,
    true,'$acme-bad','welcome',repeat('e',64),null,30
  )
$$, '22023', 'app_onboarding_first_value_receipt_invalid',
  'settle checks teaser_v1 snapshot (not slug) and rejects welcome marker on acme');
select is(atum.settle_app_onboarding_first_value_delivery(
  ((current_setting('t650.acme_claim')::jsonb)->>'delivery_id')::uuid,
  ((current_setting('t650.acme_claim')::jsonb)->>'lease_token')::uuid,
  true,'$acme-ok','returning',repeat('e',64),null,30),
  'delivered','settle accepts returning marker for synthetic non-moon bot with teaser_v1 snapshot');

update atum_private.app_bots set first_value_profile='welcome_v1' where slug='beta';
select set_config('t650.beta_w', pg_temp.confirm_link(:'beta',:'beta_ver','beta','beta-welcome')::text, true);
select is((select first_value_profile from atum_private.app_onboarding_first_value_deliveries
  where claim_id=((current_setting('t650.beta_w')::jsonb)->>'claim_id')::uuid),
  'welcome_v1','synthetic bot beta with welcome_v1 enqueues delivery with welcome_v1 snapshot');
select set_config('t650.beta_claim',
  atum.claim_app_onboarding_first_value_delivery(60,'beta')::text, true);
select is((current_setting('t650.beta_claim')::jsonb)->>'first_value_profile','welcome_v1',
  'synthetic bot beta claim projects welcome_v1');
select throws_ok($$
  select atum.settle_app_onboarding_first_value_delivery(
    ((current_setting('t650.beta_claim')::jsonb)->>'delivery_id')::uuid,
    ((current_setting('t650.beta_claim')::jsonb)->>'lease_token')::uuid,
    true,'$beta-bad','fresh_teaser',repeat('f',64),null,30
  )
$$, '22023', 'app_onboarding_first_value_receipt_invalid',
  'settle checks welcome_v1 snapshot (not slug) and rejects fresh_teaser marker on beta');
select is(atum.settle_app_onboarding_first_value_delivery(
  ((current_setting('t650.beta_claim')::jsonb)->>'delivery_id')::uuid,
  ((current_setting('t650.beta_claim')::jsonb)->>'lease_token')::uuid,
  true,'$beta-ok','welcome',repeat('f',64),null,30),
  'delivered','settle accepts welcome marker for synthetic non-andy bot with welcome_v1 snapshot');

select * from finish();
rollback;
