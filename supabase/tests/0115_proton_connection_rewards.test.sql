begin;
create extension if not exists pgtap with schema extensions;
select plan(1);
-- BEGIN CONNECTION REWARDS FIXTURE
insert into auth.users(id) select ('11500000-0000-4000-8000-' || lpad(n::text,12,'0'))::uuid from generate_series(1,5) n;
insert into atum.account_memberships(user_id,status,email_verified)
select id,'active',true from auth.users where id::text like '11500000-%' and id<>'11500000-0000-4000-8000-000000000005';
update atum_private.proton_commercial_settings set spending_enabled=true,usd_vnd_rate=27000,ai_markup_bps=15000;
update atum.owner_managed_model_control set issuance_ceiling_microcredits=1000000000,daily_new_grant_limit=1000;
do $$
declare a uuid:='11500000-0000-4000-8000-000000000001'; b uuid:='11500000-0000-4000-8000-000000000002';
  c uuid:='11500000-0000-4000-8000-000000000003'; d uuid:='11500000-0000-4000-8000-000000000004';
  proof bytea:=decode(repeat('ab',32),'hex'); result jsonb; committed bigint;
begin
  perform atum.set_owner_managed_dispatch_enabled(true,'0115 connection reward spending fixture');
  if has_table_privilege('authenticated','atum_private.proton_reward_events','SELECT')
    or has_table_privilege('service_role','atum_private.proton_reward_events','INSERT')
    or has_function_privilege('authenticated','atum.award_proton_connection_reward(uuid,text,bytea)','EXECUTE')
    or has_function_privilege('anon','atum.desktop_proton_rewards(uuid)','EXECUTE')
 then
    raise exception 'reward private authority leaked'; end if;
  if exists(select 1 from pg_class where oid in ('atum_private.proton_reward_events'::regclass,
    'atum_private.proton_reward_settings'::regclass) and not relrowsecurity) then
    raise exception 'reward RLS missing'; end if;
  if atum.desktop_proton_rewards(a)->>'state'<>'paused' then raise exception 'default award gate open'; end if;
  update atum_private.proton_reward_settings set awards_enabled=true;
  if atum.desktop_proton_rewards(a)->>'state'<>'available' or atum.desktop_proton_rewards(b)->>'state'<>'available'
    or atum.desktop_proton_rewards(c)->>'state'<>'available' then raise exception 'eligible account excluded'; end if;
  perform atum.desktop_proton_wallet(b);
  perform atum.desktop_proton_wallet(c);
  if atum.award_proton_connection_reward(a,'email',proof)->>'state'<>'earned'
    or atum.award_proton_connection_reward(a,'email',proof)->>'state'<>'already_earned'
    or atum.award_proton_connection_reward(b,'email',proof)->>'state'<>'connection_already_rewarded' then
    raise exception 'connection proof replay or cross-account dedup failed'; end if;
  -- Same provider account can qualify independently for its two services.
  if atum.award_proton_connection_reward(a,'calendar',proof)->>'state'<>'earned' then raise exception 'distinct service rejected'; end if;
  result:=atum.desktop_proton_wallet(a);
  if result->>'funded'<>'false' or (result->>'balance_protons')::bigint<>16000
    or (atum.desktop_proton_rewards(a)->>'total_earned_protons')::bigint<>6000
    or atum_private.managed_funding_denial(a,'nguyet-thuc')<>'funding_required'
    or atum_private.managed_funding_denial(a,'nhat-thuc')<>'model_reserved' then raise exception 'reward balance or paid access incorrect'; end if;
  begin perform atum.award_proton_connection_reward(b,'email',decode('ab','hex'));
    raise exception 'short fingerprint accepted'; exception when sqlstate '22023' then null; end;
  begin perform atum.award_proton_connection_reward('11500000-0000-4000-8000-000000000005','email',proof);
    raise exception 'unverified account accepted'; exception when sqlstate '42501' then null; end;
  begin update atum_private.proton_reward_events set amount_protons=amount_protons where user_id=a;
    raise exception 'reward event changed'; exception when sqlstate '22023' then null; end;
  -- Owner explicitly chose no reward enrollment/issuance cap. Reaching the
  -- existing signup ceiling must not exclude a new eligible connection.
  select coalesce(sum(subsidy_microcredits),0) from atum_private.proton_trial_grants into committed;
  update atum.owner_managed_model_control set issuance_ceiling_microcredits=committed;
  if atum.desktop_proton_rewards(d)->>'state'<>'available' then raise exception 'signup ceiling blocked reward eligibility'; end if;
  if atum.award_proton_connection_reward(d,'email',decode(repeat('de',32),'hex'))->>'state'<>'earned'
    or exists(select 1 from atum_private.proton_trial_grants where user_id=d)
    or (atum.desktop_proton_wallet(d)->>'balance_protons')::bigint<>3000 then
    raise exception 'unbounded connection reward did not honor existing signup controls'; end if;
  perform set_config('request.jwt.claim.sub',d::text,true);
  result:=atum.reserve_owner_managed_alias('binh-minh');
  perform atum.consume_owner_managed_dispatch_claim((result->>'claim_id')::uuid);
  perform atum.authorize_owner_managed_provider_call((result->>'reservation_id')::uuid,d,100);
  if result->>'reservation_id' is null or atum_private.proton_held(d)<=0 then
    raise exception 'connection-only wallet cannot reserve managed usage'; end if;
  update atum.owner_managed_grants set status='revoked' where subject_id=d;
  if atum.desktop_proton_rewards(d)->>'state'<>'paused' then raise exception 'revoked grant still offered reward'; end if;
  begin perform atum.award_proton_connection_reward(d,'calendar',decode(repeat('ef',32),'hex'));
    raise exception 'revoked account earned reward'; exception when sqlstate '42501' then null; end;

  update atum_private.proton_reward_settings set awards_enabled=false;
  if atum.desktop_proton_rewards(b)->>'state'<>'paused' then raise exception 'award pause not projected'; end if;
  begin perform atum.award_proton_connection_reward(b,'email',decode(repeat('bc',32),'hex'));
    raise exception 'paused award succeeded'; exception when sqlstate '55000' then null; end;
  if (atum.desktop_proton_wallet(a)->>'available_protons')::numeric<>16000 then raise exception 'pause touched spendable balance'; end if;
  update atum_private.proton_reward_settings set awards_enabled=true;
end; $$;
-- END CONNECTION REWARDS FIXTURE
select pass('connection rewards enforce owner/proof uniqueness, private privileges, paid separation and uncapped connection eligibility');
select * from finish();
rollback;
