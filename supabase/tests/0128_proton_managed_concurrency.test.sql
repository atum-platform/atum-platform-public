begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
select ok(to_regprocedure('atum.ensure_public_managed_grant()') is null
 and to_regprocedure('atum.ensure_public_managed_grant_v0108()') is null
 and to_regprocedure('atum.set_owner_managed_grant_allowance(uuid,text,bigint,text)') is null,
 'legacy free-allowance issuers are absent, not dormant fallback');
select ok(not has_function_privilege('service_role','atum.authorize_owner_managed_provider_call(uuid,uuid,integer)','EXECUTE')
 and not has_function_privilege('authenticated','atum.authorize_managed_request(uuid,uuid,uuid,integer,text,uuid)','EXECUTE')
 and not has_table_privilege('authenticated','atum_private.managed_provider_requests','SELECT'),
 'admission evidence and response recovery are service-only');

insert into auth.users(id) values('12800000-0000-4000-8000-000000000001'),('12800000-0000-4000-8000-000000000002');
insert into atum.account_memberships(user_id,status,email_verified)
values('12800000-0000-4000-8000-000000000001','active',true),('12800000-0000-4000-8000-000000000002','active',true);
create temporary table concurrency_cases(label text, passed boolean);
do $$
declare subject uuid:='12800000-0000-4000-8000-000000000001';
 r jsonb; replay jsonb; a jsonb; outcome jsonb; evidence jsonb; baseline numeric; correction_hold numeric;
 reservations uuid[]:='{}'; requests uuid[]:='{}'; claims uuid[]:='{}'; attempts uuid[]:='{}'; req uuid;
begin
 perform atum.set_owner_managed_dispatch_enabled(true,'0128 concurrency fixture');
 update atum.owner_managed_model_control set daily_new_grant_limit=1000,issuance_ceiling_microcredits=10000000000;
 update atum_private.proton_commercial_settings set spending_enabled=true,usd_vnd_rate=27000,ai_markup_bps=15000;
 perform set_config('request.jwt.claim.sub',subject::text,true);
 for i in 1..7 loop
  req:=gen_random_uuid(); requests:=array_append(requests,req);
  r:=atum.reserve_managed_turn('binh-minh',req);
  reservations:=array_append(reservations,(r->>'reservation_id')::uuid);
  claims:=array_append(claims,(r->>'claim_id')::uuid);
  replay:=atum.reserve_managed_turn('binh-minh',req);
  if replay->>'reservation_id'<>r->>'reservation_id' then raise exception 'reservation response loss duplicated turn'; end if;
 end loop;
 if atum_private.proton_held(subject)<>0 then raise exception 'queued employees held wallet funds'; end if;
 if (select issued_microcredits from atum.owner_managed_grants where subject_id=subject)<>0 then raise exception 'new free allowance issued'; end if;
 for i in 1..5 loop
  a:=atum.authorize_managed_request(requests[i],reservations[i],subject,100,repeat('a',64),claims[i]);
  if a->>'state'<>'authorized' then raise exception 'five actual providers not admitted'; end if;
  attempts:=array_append(attempts,(a->>'attempt_id')::uuid);
 end loop;
 a:=atum.authorize_managed_request(requests[6],reservations[6],subject,100,repeat('a',64),claims[6]);
 if a->>'state'<>'queued' then raise exception 'sixth provider bypassed capacity'; end if;
 if (select held_protons from atum_private.proton_usage_holds where reservation_id=reservations[6])<>0 then raise exception 'waiting provider held funds'; end if;
 update atum.owner_managed_reservations set expires_at=clock_timestamp()+interval '1 second' where id=reservations[6];
 a:=atum.authorize_managed_request(requests[6],reservations[6],subject,100,repeat('a',64),claims[6]);
 if a->>'state'<>'queued' or (select expires_at from atum.owner_managed_reservations where id=reservations[6])<clock_timestamp()+interval '4 minutes' then
  raise exception 'live capacity polling did not renew the zero-hold queued task'; end if;
 a:=atum.authorize_managed_request(requests[1],reservations[1],subject,100,repeat('a',64),claims[1]);
 if a->>'state'<>'in_progress' or (select count(*) from atum.owner_managed_provider_attempts where reservation_id=reservations[1])<>1 then
  raise exception 'lost response retried dispatched provider'; end if;
 begin
  perform atum.authorize_managed_request(requests[1],reservations[1],subject,101,repeat('b',64),claims[1]);
  raise exception 'request identity payload substitution accepted';
 exception when sqlstate '22023' then if sqlerrm<>'managed_request_conflict' then raise; end if; end;
 begin
  perform atum.authorize_managed_request(gen_random_uuid(),reservations[1],'12800000-0000-4000-8000-000000000002',100,repeat('a',64),claims[1]);
  raise exception 'cross-account recovery accepted';
 exception when sqlstate '42501' then null; end;
 -- Completed provider releases its slot while the employee can still be doing
 -- a local tool. It retains the turn's money hold until actual settlement.
 evidence:=jsonb_build_object('provider_request_id','test-concurrent-provider',
  'provider_model','deepseek-v4-flash','prompt_tokens',100,'prompt_cache_hit_tokens',0,
  'prompt_cache_miss_tokens',100,'completion_tokens',10,'reasoning_tokens',0,'total_tokens',110);
 perform atum.record_owner_managed_provider_usage(attempts[1],evidence);
 perform atum.record_owner_managed_provider_usage(attempts[1],evidence);
 a:=atum.authorize_managed_request(requests[7],reservations[7],subject,100,repeat('a',64),claims[7]);
 if a->>'state'<>'queued' then raise exception 'new task jumped live FIFO queue'; end if;
 a:=atum.authorize_managed_request(requests[6],reservations[6],subject,100,repeat('a',64),claims[6]);
 if a->>'state'<>'authorized' then raise exception 'queued provider did not start after slot freed'; end if;
 -- Expiry and pending money are scoped to this turn, not all account tasks.
 perform atum.mark_owner_managed_reconciliation(reservations[2],'test response lost after dispatch');
 a:=atum.authorize_managed_request(requests[2],reservations[2],subject,100,repeat('a',64),claims[2]);
 if a->>'state'<>'outcome_unknown' then raise exception 'unknown provider became retryable'; end if;
 update atum.owner_managed_reservations set expires_at=now()-interval '1 hour' where id=reservations[2];
 a:=atum.authorize_managed_request(requests[2],reservations[2],subject,100,repeat('a',64),claims[2]);
 if a->>'state'<>'outcome_unknown' or (select expires_at from atum.owner_managed_reservations where id=reservations[2])>now() then
  raise exception 'unknown dispatched work renewed its lease or became retryable'; end if;
 a:=atum.authorize_managed_request(requests[7],reservations[7],subject,100,repeat('a',64),claims[7]);
 if a->>'state'<>'queued' then raise exception 'lease expiry released unknown execution slot'; end if;
 r:=atum.reserve_managed_turn('binh-minh',gen_random_uuid());
 if r->>'reservation_id' is null then raise exception 'pending reconciliation froze whole account'; end if;
 -- Known late evidence settles exactly once and frees only its own hold.
 baseline:=(select balance_protons from atum_private.proton_wallets where user_id=subject);
 perform atum.record_owner_managed_provider_usage(attempts[2],evidence||'{"provider_request_id":"test-concurrent-provider-late"}'::jsonb);
 outcome:=atum.settle_owner_managed_provider_run(reservations[2]);
 if outcome->>'state'<>'settled' then raise exception 'late evidence could not reconcile'; end if;
 perform atum.settle_owner_managed_provider_run(reservations[2]);
 if (select count(*) from atum_private.proton_spend_events where reservation_id=reservations[2])<>1
  or (select balance_protons from atum_private.proton_wallets where user_id=subject)>=baseline then
  raise exception 'late settlement did not charge once'; end if;
 perform atum.record_managed_response(requests[1],subject,attempts[1],'{"choices":[{"message":{"content":"done"}}]}'::jsonb,
  '{"x-atum-workspace-source-route":"1"}'::jsonb);
 a:=atum.authorize_managed_request(requests[1],reservations[1],subject,100,repeat('a',64),claims[1]);
 if a->>'state'<>'replayed' or a->'headers'->>'x-atum-workspace-source-route'<>'1' then raise exception 'public response did not recover'; end if;
 insert into concurrency_cases values('five provider slots, FIFO, no idle holds, scope isolation and response/evidence idempotency',true);

 update atum_private.managed_provider_requests set completed_at=clock_timestamp()-interval '8 days'
  where subject_id=subject and request_id=requests[1];
 perform atum.prune_managed_response_cache();
 a:=atum.authorize_managed_request(requests[1],reservations[1],subject,100,repeat('a',64),claims[1]);
 if a->>'state'<>'response_expired' then raise exception 'expired response became runnable'; end if;
 perform atum.record_managed_response(requests[1],subject,attempts[1],'{"choices":[]}'::jsonb,'{}'::jsonb);
 if exists(select 1 from atum_private.managed_provider_requests where request_id=requests[1] and response_body is not null)
  or (select count(*) from atum.owner_managed_provider_attempts where reservation_id=reservations[1])<>1 then
  raise exception 'expired recovery body retained or redispatched'; end if;
 insert into concurrency_cases values('recovery body expires while completion identity prevents redispatch and late retention',true);

 -- A known unbilled rate limit permits a new attempt under the same identity;
 -- a cancellation is durable even when it arrives before reserve returns.
 perform atum.void_owner_managed_provider_attempt(attempts[3],'provider_http_429_unbilled');
 a:=atum.authorize_managed_request(requests[3],reservations[3],subject,100,repeat('a',64),claims[3]);
 if a->>'state' not in ('queued','authorized') then raise exception 'safe provider retry refused'; end if;
 outcome:=atum.cancel_managed_turn(subject,reservations[7],null);
 if outcome->>'state'<>'released' then raise exception 'queued cancellation not released'; end if;
 req:=gen_random_uuid(); perform atum.cancel_managed_turn(subject,null,req);
 begin perform atum.reserve_managed_turn('binh-minh',req); raise exception 'early cancellation lost';
 exception when sqlstate '22023' then if sqlerrm<>'managed_request_cancelled' then raise; end if; end;
 insert into concurrency_cases values('known-unbilled retries and durable cancellation preserve request identity',true);

 -- The existing operator correction RPC resolves verified provider evidence;
 -- it frees the execution slot and only this reservation's hold, once.
 perform atum.mark_owner_managed_reconciliation(reservations[4],'operator fixture: provider completion verified');
 baseline:=atum_private.proton_held(subject);
 select held_protons into correction_hold from atum_private.proton_usage_holds where reservation_id=reservations[4];
 perform atum.correct_owner_managed_reconciliation(reservations[4],17,'verified provider receipt fixture');
 perform atum.correct_owner_managed_reconciliation(reservations[4],17,'verified provider receipt fixture');
 if correction_hold<=0 or atum_private.proton_held(subject)<>baseline-correction_hold
  or (select count(*) from atum_private.proton_spend_events where reservation_id=reservations[4])<>1 then
  raise exception 'operator correction did not release its hold and debit once'; end if;
 req:=gen_random_uuid(); r:=atum.reserve_managed_turn('binh-minh',req);
 a:=atum.authorize_managed_request(req,(r->>'reservation_id')::uuid,subject,100,repeat('a',64),(r->>'claim_id')::uuid);
 if a->>'state'<>'authorized' then raise exception 'operator correction did not restore account capacity'; end if;
 outcome:=atum.cancel_managed_turn(subject,(r->>'reservation_id')::uuid,null);
 if outcome->>'state'<>'in_flight' then raise exception 'active cancellation falsely confirmed release'; end if;
 begin
  perform atum.record_owner_managed_provider_usage(attempts[4],evidence||'{"provider_request_id":"late-after-correction"}'::jsonb);
  raise exception 'late worker changed operator-corrected money';
 exception when sqlstate '22023' then null; end;
 insert into concurrency_cases values('existing operator correction restores capacity with one debit and fences late evidence',true);

 -- A service disable is never permission to reactivate free allowances.
 update atum_private.proton_commercial_settings set spending_enabled=false;
 a:=atum.owner_managed_access_state_for_alias('binh-minh');
 if a->>'state'<>'service_paused' or a->>'billing_currency'<>'protons' or a?'issued_microcredits' then raise exception 'legacy access authority leaked'; end if;
 begin perform atum.reserve_managed_turn('binh-minh',gen_random_uuid()); raise exception 'disabled spending granted free model';
 exception when sqlstate '55000' then if sqlerrm<>'owner_managed_kill_switch' then raise; end if; end;
 update atum_private.proton_commercial_settings set spending_enabled=true;
 update atum_private.proton_wallets set balance_protons=atum_private.proton_held(subject) where user_id=subject;
 a:=atum.owner_managed_access_state_for_alias('binh-minh');
 if a->>'state'<>'insufficient_funds' then raise exception 'held money was spendable in access'; end if;
 begin perform atum.reserve_managed_turn('binh-minh',gen_random_uuid()); raise exception 'spent reserved money twice';
 exception when sqlstate '22023' then if sqlerrm<>'insufficient_protons' then raise; end if; end;
 insert into concurrency_cases values('Proton-only authority respects service pause and other-task money holds',true);
end; $$;
select ok(passed,label) from concurrency_cases;
select ok(exists(select 1 from atum_private.proton_trial_grants where user_id='12800000-0000-4000-8000-000000000001'),
 'one-wallet Proton promotional credits remain intact');
select * from finish();
rollback;
