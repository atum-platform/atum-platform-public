begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

select has_table('atum','owner_managed_model_control','managed model control exists');
select has_table('atum','owner_managed_grants','owner grant exists');
select has_table('atum','owner_managed_reservations','reservation authority exists');
select has_table('atum','owner_managed_dispatch_claims','dispatch claims exist');
select has_table('atum','owner_managed_allowance_events','append-only allowance ledger exists');
select has_table('atum','owner_managed_provider_attempts','per-call provider authority exists');
select ok((select not dispatch_enabled from atum.owner_managed_model_control where singleton),
  'kill switch starts blocking');
select is((select count(*)::integer from atum.owner_managed_grants),0,'migration seeds no grant');
select ok(not has_table_privilege('service_role','atum.owner_managed_grants','INSERT'),
  'service role cannot mint grants directly');
select ok(not has_table_privilege('authenticated','atum.owner_managed_reservations','SELECT'),
  'authenticated users cannot inspect reservation rows');
select ok(has_function_privilege('service_role','atum.configure_owner_managed_access(uuid,text)','EXECUTE'),
  'service role owns configuration');
select ok(not has_function_privilege('authenticated','atum.configure_owner_managed_access(uuid,text)','EXECUTE'),
  'clients cannot configure the owner');
select ok(has_function_privilege('authenticated','atum.reserve_owner_managed_run()','EXECUTE'),
  'authenticated owner may request a server-authored reservation');
select ok(not has_function_privilege('anon','atum.reserve_owner_managed_run()','EXECUTE'),
  'anonymous callers cannot reserve');
select ok(has_function_privilege('service_role','atum.authorize_managed_request(uuid,uuid,uuid,integer,text,uuid)','EXECUTE'),
  'provider edge may authorize a bounded call');
select ok(not has_function_privilege('authenticated','atum.authorize_owner_managed_provider_call(uuid,uuid,integer)','EXECUTE'),
  'clients cannot author provider-call evidence');
select ok(has_function_privilege('service_role','atum.void_owner_managed_provider_attempt(uuid,text)','EXECUTE')
  and not has_function_privilege('authenticated','atum.void_owner_managed_provider_attempt(uuid,text)','EXECUTE'),
  'only the provider edge can void a provably unbilled attempt');
select ok(has_function_privilege('service_role','atum.owner_managed_reconciliation_snapshot(uuid)','EXECUTE')
  and not has_function_privilege('authenticated','atum.owner_managed_reconciliation_snapshot(uuid)','EXECUTE'),
  'only the service role can inspect correction snapshots');
-- No Atum function may derive a secret in PostgreSQL (keyed or reversible
-- primitives) or read one from the vault, except the enumerated set. The set
-- is asserted exactly, so a new reader fails until it is listed on purpose,
-- and a rename fails with it. (The older form matched only
-- `digest|hmac|encrypt|pgp_`, which missed the vault read below.)
select is(
  (select coalesce(array_agg(distinct procedure.proname::text order by procedure.proname::text), array[]::text[])
   from pg_proc procedure join pg_namespace namespace on namespace.oid=procedure.pronamespace
   where namespace.nspname='atum'
     and (procedure.prosrc ~* '(hmac|encrypt|decrypt|crypt|gen_salt|pgp_[a-z_]*)\s*\('
       or procedure.prosrc ~* '(pgsodium|vault)\s*\.')),
  array['invoke_specialist_turn_reconciler'],
  'only the turn reconciler reaches key material in PostgreSQL, and it derives nothing');

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values (
  '57000000-0000-4000-8000-000000000001',
  '00000000-0000-0000-0000-000000000000',
  'authenticated', 'authenticated', 'm57-owner@example.test', '', now(), '{}', '{}', now(), now()
);
insert into atum.account_memberships(user_id, status, email_verified)
values ('57000000-0000-4000-8000-000000000001', 'active', true);

select atum.configure_owner_managed_access('57000000-0000-4000-8000-000000000001','owner fixture');
update atum_private.proton_commercial_settings set spending_enabled=true;
select set_config('request.jwt.claim.sub','57000000-0000-4000-8000-000000000001',true);
select set_config('test.owner_grant',atum_private.ensure_managed_usage_context()::text,true);
select is((select issued_microcredits from atum.owner_managed_grants
  where id=current_setting('test.owner_grant')::uuid),0::bigint,'usage context issues no free allowance');
select is((select count(*)::integer from atum.owner_managed_allowance_events where event_type='issue'),0,
  'account usage context issues no legacy allowance event');
select is(atum_private.ensure_managed_usage_context(),current_setting('test.owner_grant')::uuid,
  'grant provisioning is idempotent');

select set_config('request.jwt.claim.sub','57000000-0000-4000-8000-000000000002',true);
select is(atum.owner_managed_access_state()->>'state','denied','a different authenticated subject is denied');
select throws_ok($$select atum.reserve_owner_managed_run()$$,'42501','owner_managed_denied',
  'a different authenticated subject cannot reserve');

select set_config('request.jwt.claim.sub','57000000-0000-4000-8000-000000000001',true);
select is(atum.owner_managed_access_state()->>'state','service_paused','owner sees the blocking switch distinctly');
select throws_ok($$select atum.reserve_owner_managed_run()$$,'55000','owner_managed_kill_switch',
  'kill switch blocks before reservation');
select atum.set_owner_managed_dispatch_enabled(true,'local owner proof');
select is(atum.owner_managed_access_state()->>'state','ready','funded enabled owner is ready');

select set_config('test.owner_reservation',(atum.reserve_owner_managed_run()->>'reservation_id'),true);
select is((select quoted_microcredits from atum.owner_managed_reservations
  where id=current_setting('test.owner_reservation')::uuid),6774::bigint,'server computes the bounded conservative quote');
select is((atum.owner_managed_access_state()->>'held_protons')::numeric::bigint,0::bigint,
  'waiting reservation holds no Protons');
select ok((atum.reserve_owner_managed_run()->>'reservation_id') is not null,
  'independent turns can reserve concurrently');
select set_config('test.owner_claim',(select id::text from atum.owner_managed_dispatch_claims
  where reservation_id=current_setting('test.owner_reservation')::uuid),true);
select is((atum.consume_owner_managed_dispatch_claim(current_setting('test.owner_claim')::uuid)->>'audience'),
  'atum_managed_model_edge','claim is bound to the provider-neutral managed-model edge audience');
select throws_ok(format('select atum.consume_owner_managed_dispatch_claim(%L::uuid)',current_setting('test.owner_claim')),
  '22023','owner_managed_claim_replayed','a dispatch claim is single use');

select set_config('test.provider_attempt_1',(atum.authorize_owner_managed_provider_call(
  current_setting('test.owner_reservation')::uuid,'57000000-0000-4000-8000-000000000001',1000)->>'attempt_id'),true);
select atum.record_owner_managed_provider_usage(current_setting('test.provider_attempt_1')::uuid,jsonb_build_object(
  'provider_request_id','edge-fixture-1','provider_model','deepseek-v4-flash','prompt_tokens',120,
  'prompt_cache_hit_tokens',80,'prompt_cache_miss_tokens',40,'completion_tokens',30,'reasoning_tokens',20,'total_tokens',150));
select set_config('test.provider_attempt_2',(atum.authorize_owner_managed_provider_call(
  current_setting('test.owner_reservation')::uuid,'57000000-0000-4000-8000-000000000001',1200)->>'attempt_id'),true);
select atum.record_owner_managed_provider_usage(current_setting('test.provider_attempt_2')::uuid,jsonb_build_object(
  'provider_request_id','edge-fixture-2','provider_model','deepseek-v4-flash','prompt_tokens',160,
  'prompt_cache_hit_tokens',100,'prompt_cache_miss_tokens',60,'completion_tokens',20,'reasoning_tokens',5,'total_tokens',180));
select is((select count(*)::integer from atum.owner_managed_provider_attempts
  where reservation_id=current_setting('test.owner_reservation')::uuid and status='completed'),2,
  'every provider continuation has completed authoritative usage');

create temporary table owner_shadow(payload jsonb);
insert into owner_shadow values(jsonb_build_object(
  'idempotency_key','owner-control-shadow-0001','internal_subject_id','57000000-0000-4000-8000-000000000001',
  'owner_reservation_id',current_setting('test.owner_reservation'),
  'run_mode','fixture','gateway','litellm','access_alias','binh-minh','alias_version','binh-minh-2026-08-20.1',
  'provider','deepseek','provider_model','deepseek-v4-flash',
  'provider_price_book_version','deepseek-v4-flash-2026-08-20-usd',
  'rates_100_picodollars_per_token',jsonb_build_object('cache_hit_input',28,'cache_miss_input',1400,'output',2800),
  'wholesale_cost_100_picodollars','285040',
  'canonical_usage',jsonb_build_object('input_tokens',100,'output_tokens',50,'cache_read_tokens',180,
    'cache_write_tokens',0,'reasoning_tokens',25,'prompt_tokens',280,'total_tokens',330,'request_count',1),
  'tool_call_count',1,'raw_provider_usage',jsonb_build_array(
    jsonb_build_object('provider_request_id','owner-fixture-1','provider_model','deepseek-v4-flash','raw_usage',
      jsonb_build_object('prompt_tokens',280,'prompt_cache_hit_tokens',180,'prompt_cache_miss_tokens',100,
        'completion_tokens',50,'completion_tokens_details',jsonb_build_object('reasoning_tokens',25),'total_tokens',330))),
  'result_sha256',repeat('a',64),'hermes_source_commit',repeat('b',40),
  'provider_observed_at','2026-08-20T12:00:00Z','evidence_digest_sha256',repeat('c',64)
));
select set_config('test.owner_shadow',atum.record_commercial_shadow_run((select payload from owner_shadow))::text,true);
select is(atum.settle_owner_managed_provider_run(current_setting('test.owner_reservation')::uuid)->>'state',
  'settled','authoritative per-call provider evidence settles');
select is((select actual_microcredits from atum.owner_managed_reservations where id=current_setting('test.owner_reservation')::uuid),29::bigint,
  'settlement rounds wholesale cost up to one microcredit');
select is((atum.owner_managed_access_state()->>'held_protons')::numeric::bigint,0::bigint,
  'successful settlement releases the complete hold');

select set_config('test.pending_reservation',(atum.reserve_owner_managed_run()->>'reservation_id'),true);
select set_config('test.pending_claim',(select id::text from atum.owner_managed_dispatch_claims
  where reservation_id=current_setting('test.pending_reservation')::uuid),true);
select atum.consume_owner_managed_dispatch_claim(current_setting('test.pending_claim')::uuid);
select atum.authorize_owner_managed_provider_call(current_setting('test.pending_reservation')::uuid,
  '57000000-0000-4000-8000-000000000001',1000);
select is(atum.settle_owner_managed_provider_run(current_setting('test.pending_reservation')::uuid)->>'state',
  'reconciliation_pending','missing settlement evidence retains the hold');
select is(atum.owner_managed_access_state()->>'state','ready','pending reconciliation does not freeze other tasks');
select is((atum.owner_managed_reconciliation_snapshot(current_setting('test.pending_reservation')::uuid)->>'status'),
  'reconciliation_pending','operator snapshot exposes the pending state before correction');
select throws_ok(format('select atum.correct_owner_managed_reconciliation(%L::uuid,10000000001,%L)',
  current_setting('test.pending_reservation'),'mistyped correction'),
  '22023','owner_managed_correction_invalid','correction cannot exceed the per-reservation hard maximum');
select atum.correct_owner_managed_reconciliation(current_setting('test.pending_reservation')::uuid,10,'reviewed fixture correction');
select is((atum.owner_managed_reconciliation_snapshot(current_setting('test.pending_reservation')::uuid)->>'status'),
  'corrected','operator snapshot verifies the correction postcondition');
select is((atum.owner_managed_access_state()->>'held_protons')::numeric::bigint,0::bigint,
  'reasoned correction releases the hold');

select set_config('test.revoked_reservation',(atum.reserve_owner_managed_run()->>'reservation_id'),true);
select set_config('test.revoked_claim',(select id::text from atum.owner_managed_dispatch_claims
  where reservation_id=current_setting('test.revoked_reservation')::uuid),true);
select atum.set_owner_managed_dispatch_enabled(false,'kill switch rehearsal');
select is((select status from atum.owner_managed_reservations where id=current_setting('test.revoked_reservation')::uuid),
  'revoked','kill switch revokes an undispatched reservation');
select ok((select revoked_at is not null from atum.owner_managed_dispatch_claims
  where id=current_setting('test.revoked_claim')::uuid),'kill switch revokes the unconsumed claim');
select is((atum.owner_managed_access_state()->>'held_protons')::numeric::bigint,0::bigint,
  'kill switch releases an undispatched hold');
select throws_ok(format('select atum.consume_owner_managed_dispatch_claim(%L::uuid)',current_setting('test.revoked_claim')),
  '22023','owner_managed_claim_revoked','claim revocation is reported before global dispatch state');

select atum.set_owner_managed_dispatch_enabled(true,'owner rotation setup');
select set_config('test.rotation_reservation',(atum.reserve_owner_managed_run()->>'reservation_id'),true);
select set_config('test.rotation_claim',(select id::text from atum.owner_managed_dispatch_claims
  where reservation_id=current_setting('test.rotation_reservation')::uuid),true);
select atum.configure_owner_managed_access('57000000-0000-4000-8000-000000000002','owner rotation rehearsal');
select is((select status from atum.owner_managed_reservations where id=current_setting('test.rotation_reservation')::uuid),
  'revoked','owner rotation revokes the prior owner reservation');
select throws_ok(format('select atum.consume_owner_managed_dispatch_claim(%L::uuid)',current_setting('test.rotation_claim')),
  '22023','owner_managed_claim_revoked','legacy owner rotation leaves its prior claim unusable');
select atum.configure_owner_managed_access('57000000-0000-4000-8000-000000000001','restore owner fixture');
update atum.owner_managed_grants set status='active' where subject_id='57000000-0000-4000-8000-000000000001';
select atum.set_owner_managed_dispatch_enabled(true,'expiry rehearsal');
select set_config('test.expiring_reservation',(atum.reserve_owner_managed_run()->>'reservation_id'),true);
update atum.owner_managed_reservations set expires_at=now()-interval '1 second'
  where id=current_setting('test.expiring_reservation')::uuid;
update atum.owner_managed_dispatch_claims set expires_at=now()-interval '1 second'
  where reservation_id=current_setting('test.expiring_reservation')::uuid;
select set_config('test.replacement_reservation',(atum.reserve_owner_managed_run()->>'reservation_id'),true);
select is((select status from atum.owner_managed_reservations where id=current_setting('test.expiring_reservation')::uuid),
  'expired','an undispatched expired reservation is released before replacement');
select is((atum.owner_managed_access_state()->>'held_protons')::numeric::bigint,0::bigint,
  'expiry and a waiting replacement retain no Proton hold');
select atum.set_owner_managed_dispatch_enabled(false,'clear expiry replacement');
select atum.set_owner_managed_dispatch_enabled(true,'provider limit rehearsals');

select set_config('test.call_limit_reservation',(atum.reserve_owner_managed_run()->>'reservation_id'),true);
select atum.consume_owner_managed_dispatch_claim((select id from atum.owner_managed_dispatch_claims
  where reservation_id=current_setting('test.call_limit_reservation')::uuid));
update atum.owner_managed_reservations set max_provider_calls=1
  where id=current_setting('test.call_limit_reservation')::uuid;
select atum.authorize_owner_managed_provider_call(current_setting('test.call_limit_reservation')::uuid,
  '57000000-0000-4000-8000-000000000001',1);
select is((atum.authorize_owner_managed_provider_call(current_setting('test.call_limit_reservation')::uuid,
  '57000000-0000-4000-8000-000000000001',1)->>'call_index')::integer,2,
  'legacy per-reservation call ceilings are snapshotted but no longer enforced (0076)');
select atum.mark_owner_managed_reconciliation(current_setting('test.call_limit_reservation')::uuid,'call limit rehearsal');
select atum.correct_owner_managed_reconciliation(current_setting('test.call_limit_reservation')::uuid,0,'call limit rehearsal correction');

select set_config('test.byte_limit_reservation',(atum.reserve_owner_managed_run()->>'reservation_id'),true);
select atum.consume_owner_managed_dispatch_claim((select id from atum.owner_managed_dispatch_claims
  where reservation_id=current_setting('test.byte_limit_reservation')::uuid));
update atum.owner_managed_reservations set max_aggregate_request_bytes=5
  where id=current_setting('test.byte_limit_reservation')::uuid;
select atum.authorize_owner_managed_provider_call(current_setting('test.byte_limit_reservation')::uuid,
  '57000000-0000-4000-8000-000000000001',3);
select throws_ok(format('select atum.authorize_owner_managed_provider_call(%L::uuid,%L::uuid,6)',
  current_setting('test.byte_limit_reservation'),'57000000-0000-4000-8000-000000000001'),
  '22023','owner_managed_provider_limit_exceeded','a single request above the per-call byte cap is rejected (0076)');
select atum.mark_owner_managed_reconciliation(current_setting('test.byte_limit_reservation')::uuid,'byte limit rehearsal');
select atum.correct_owner_managed_reconciliation(current_setting('test.byte_limit_reservation')::uuid,0,'byte limit rehearsal correction');

select set_config('test.output_limit_reservation',(atum.reserve_owner_managed_run()->>'reservation_id'),true);
select atum.consume_owner_managed_dispatch_claim((select id from atum.owner_managed_dispatch_claims
  where reservation_id=current_setting('test.output_limit_reservation')::uuid));
select set_config('test.output_limit_attempt',(atum.authorize_owner_managed_provider_call(
  current_setting('test.output_limit_reservation')::uuid,'57000000-0000-4000-8000-000000000001',1)->>'attempt_id'),true);
select atum.record_owner_managed_provider_usage(current_setting('test.output_limit_attempt')::uuid,jsonb_build_object(
  'provider_request_id','output-limit','provider_model','deepseek-v4-flash','prompt_tokens',0,
  'prompt_cache_hit_tokens',0,'prompt_cache_miss_tokens',0,'completion_tokens',8192,
  'reasoning_tokens',0,'total_tokens',8192));
select set_config('test.output_limit_attempt_2',(atum.authorize_owner_managed_provider_call(
  current_setting('test.output_limit_reservation')::uuid,'57000000-0000-4000-8000-000000000001',1)->>'attempt_id'),true);
select ok(current_setting('test.output_limit_attempt_2')<>'',
  'a full per-call output cap no longer blocks the next continuation call (0076)');
select atum.record_owner_managed_provider_usage(current_setting('test.output_limit_attempt_2')::uuid,jsonb_build_object(
  'provider_request_id','output-limit-2','provider_model','deepseek-v4-flash','prompt_tokens',100000,
  'prompt_cache_hit_tokens',0,'prompt_cache_miss_tokens',100000,'completion_tokens',0,
  'reasoning_tokens',0,'total_tokens',100000));
select is(atum.settle_owner_managed_provider_run(current_setting('test.output_limit_reservation')::uuid)->>'actual_microcredits',
  '16294','settlement bills authoritative usage above the initial hold (0076)');

select set_config('test.void_reservation',(atum.reserve_owner_managed_run()->>'reservation_id'),true);
select atum.consume_owner_managed_dispatch_claim((select id from atum.owner_managed_dispatch_claims
  where reservation_id=current_setting('test.void_reservation')::uuid));
select set_config('test.void_attempt',(atum.authorize_owner_managed_provider_call(
  current_setting('test.void_reservation')::uuid,'57000000-0000-4000-8000-000000000001',1)->>'attempt_id'),true);
select atum.void_owner_managed_provider_attempt(current_setting('test.void_attempt')::uuid,'provider_http_429_unbilled');
select is((select status from atum.owner_managed_provider_attempts where id=current_setting('test.void_attempt')::uuid),
  'voided','a clean provider rejection records an explicit unbilled attempt');
select set_config('test.after_void_attempt',(atum.authorize_owner_managed_provider_call(
  current_setting('test.void_reservation')::uuid,'57000000-0000-4000-8000-000000000001',1)->>'attempt_id'),true);
select atum.record_owner_managed_provider_usage(current_setting('test.after_void_attempt')::uuid,jsonb_build_object(
  'provider_request_id','after-void','provider_model','deepseek-v4-flash','prompt_tokens',1,
  'prompt_cache_hit_tokens',0,'prompt_cache_miss_tokens',1,'completion_tokens',1,
  'reasoning_tokens',0,'total_tokens',2));
select is(atum.settle_owner_managed_provider_run(current_setting('test.void_reservation')::uuid)->>'state',
  'settled','a later completed call settles while ignoring explicit unbilled usage');

select set_config('test.stale_void_reservation',(atum.reserve_owner_managed_run()->>'reservation_id'),true);
select atum.consume_owner_managed_dispatch_claim((select id from atum.owner_managed_dispatch_claims
  where reservation_id=current_setting('test.stale_void_reservation')::uuid));
select set_config('test.stale_void_attempt',(atum.authorize_owner_managed_provider_call(
  current_setting('test.stale_void_reservation')::uuid,'57000000-0000-4000-8000-000000000001',1)->>'attempt_id'),true);
select atum.void_owner_managed_provider_attempt(current_setting('test.stale_void_attempt')::uuid,'provider_http_401_unbilled');
update atum.owner_managed_reservations set expires_at=now()-interval '1 second'
  where id=current_setting('test.stale_void_reservation')::uuid;
select set_config('test.after_stale_void_reservation',(atum.reserve_owner_managed_run()->>'reservation_id'),true);
select is((select status from atum.owner_managed_reservations
  where id=current_setting('test.stale_void_reservation')::uuid),'expired',
  'expired dispatched run with only explicit unbilled attempts releases without reconciliation');
select is((select actual_microcredits from atum.owner_managed_reservations
  where id=current_setting('test.stale_void_reservation')::uuid),0::bigint,
  'unbilled dispatched expiry records zero actual spend');
select ok(exists(select 1 from atum.owner_managed_allowance_events
  where reservation_id=current_setting('test.stale_void_reservation')::uuid
    and event_type='release' and held_delta=-6774),
  'unbilled dispatched expiry releases its hold with append-only evidence');
select atum.set_owner_managed_dispatch_enabled(false,'clear stale void replacement');
select atum.set_owner_managed_dispatch_enabled(true,'resume after stale void rehearsal');

select set_config('test.live_kill_reservation',(atum.reserve_owner_managed_run()->>'reservation_id'),true);
select atum.consume_owner_managed_dispatch_claim((select id from atum.owner_managed_dispatch_claims
  where reservation_id=current_setting('test.live_kill_reservation')::uuid));
select atum.set_owner_managed_dispatch_enabled(false,'live dispatch kill rehearsal');
select throws_ok(format('select atum.authorize_owner_managed_provider_call(%L::uuid,%L::uuid,1)',
  current_setting('test.live_kill_reservation'),'57000000-0000-4000-8000-000000000001'),
  '55000','owner_managed_kill_switch','kill switch blocks a continuation on a dispatched run');
select atum.set_owner_managed_dispatch_enabled(true,'resume after live dispatch kill rehearsal');
select atum.mark_owner_managed_reconciliation(current_setting('test.live_kill_reservation')::uuid,'live kill rehearsal');
select atum.correct_owner_managed_reconciliation(current_setting('test.live_kill_reservation')::uuid,0,'live kill rehearsal correction');

select set_config('test.stale_complete_reservation',(atum.reserve_owner_managed_run()->>'reservation_id'),true);
select atum.consume_owner_managed_dispatch_claim((select id from atum.owner_managed_dispatch_claims
  where reservation_id=current_setting('test.stale_complete_reservation')::uuid));
select set_config('test.stale_complete_attempt',(atum.authorize_owner_managed_provider_call(
  current_setting('test.stale_complete_reservation')::uuid,'57000000-0000-4000-8000-000000000001',1)->>'attempt_id'),true);
select atum.record_owner_managed_provider_usage(current_setting('test.stale_complete_attempt')::uuid,jsonb_build_object(
  'provider_request_id','stale-complete','provider_model','deepseek-v4-flash','prompt_tokens',1,
  'prompt_cache_hit_tokens',0,'prompt_cache_miss_tokens',1,'completion_tokens',1,
  'reasoning_tokens',0,'total_tokens',2));
update atum.owner_managed_reservations set expires_at=now()-interval '1 second'
  where id=current_setting('test.stale_complete_reservation')::uuid;
select set_config('test.stale_replacement',(atum.reserve_owner_managed_run()->>'reservation_id'),true);
select is((select status from atum.owner_managed_reservations where id=current_setting('test.stale_complete_reservation')::uuid),
  'settled','expired dispatched run with complete usage settles before replacement');
select atum.set_owner_managed_dispatch_enabled(false,'clear stale complete replacement');
select atum.set_owner_managed_dispatch_enabled(true,'stale incomplete rehearsal');

select set_config('test.stale_incomplete_reservation',(atum.reserve_owner_managed_run()->>'reservation_id'),true);
select atum.consume_owner_managed_dispatch_claim((select id from atum.owner_managed_dispatch_claims
  where reservation_id=current_setting('test.stale_incomplete_reservation')::uuid));
select atum.authorize_owner_managed_provider_call(current_setting('test.stale_incomplete_reservation')::uuid,
  '57000000-0000-4000-8000-000000000001',1);
update atum.owner_managed_reservations set expires_at=now()-interval '1 second'
  where id=current_setting('test.stale_incomplete_reservation')::uuid;
select ok((atum.reserve_owner_managed_run()->>'reservation_id') is not null,
  'incomplete old evidence does not block a new independent turn');
select is((select status from atum.owner_managed_reservations where id=current_setting('test.stale_incomplete_reservation')::uuid),
  'reconciliation_pending','stale dispatched reconciliation survives the reserve RPC');
select atum.correct_owner_managed_reconciliation(current_setting('test.stale_incomplete_reservation')::uuid,0,
  'stale incomplete rehearsal correction');

update atum_private.proton_wallets set balance_protons=atum_private.proton_held(user_id)
 where user_id='57000000-0000-4000-8000-000000000001';
select is(atum.owner_managed_access_state()->>'state','insufficient_funds','wallet excludes every independent hold');
select throws_ok($$select atum.reserve_owner_managed_run()$$,'22023','insufficient_protons',
 'insufficient Protons reject before claim creation');

select throws_ok(format('update atum.owner_managed_allowance_events set reason=%L where grant_id=%L::uuid',
  'rewrite',current_setting('test.owner_grant')),'22023',null,'allowance evidence is append-only');

select * from finish();
rollback;
