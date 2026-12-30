-- Every eligible account can earn these connection bonuses. There is no cohort
-- cap or reward issuance ceiling. The existing signup controls are unchanged.
create table atum_private.proton_reward_settings (
  singleton boolean primary key default true check(singleton),
  awards_enabled boolean not null default false
);
insert into atum_private.proton_reward_settings(singleton) values(true);
create table atum_private.proton_reward_events (
  user_id uuid not null references atum_private.proton_wallets(user_id),
  reward_kind text not null check(reward_kind in ('email','calendar')),
  provider text not null check(provider='google'),
  subject_fingerprint bytea not null check(octet_length(subject_fingerprint)=32),
  amount_protons bigint not null check(amount_protons=3000),
  created_at timestamptz not null default now(),
  primary key(user_id,reward_kind),
  unique(provider,reward_kind,subject_fingerprint)
);
create trigger proton_reward_events_append_only before update or delete on atum_private.proton_reward_events
  for each row execute function atum.guard_action_append_only();
alter table atum_private.proton_reward_settings enable row level security;
alter table atum_private.proton_reward_events enable row level security;
revoke all on atum_private.proton_reward_settings,atum_private.proton_reward_events
  from public,anon,authenticated,service_role;

create function atum.desktop_proton_rewards(target_user_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare result jsonb;
begin
  if not atum.public_managed_subject_eligible(target_user_id) then raise exception 'denied' using errcode='42501'; end if;
  select jsonb_build_object('version',1,
    'state',case when not settings.awards_enabled or not commercial.spending_enabled
        or exists(select 1 from atum.owner_managed_grants where subject_id=target_user_id and status='revoked') then 'paused'
      else 'available' end,
    'total_earned_protons',(select coalesce(sum(amount_protons),0) from atum_private.proton_reward_events where user_id=target_user_id),
    'tasks',(select jsonb_agg(jsonb_build_object('kind',kind,'amount_protons',3000,
      'earned_at',event.created_at) order by position)
      from (values('email',1),('calendar',2)) kinds(kind,position)
      left join atum_private.proton_reward_events event on event.user_id=target_user_id and event.reward_kind=kind))
  into result from atum_private.proton_reward_settings settings
  cross join atum_private.proton_commercial_settings commercial
  where settings.singleton and commercial.singleton;
  return result;
end;
$$;

-- Only the hosted route may call this, after Google validates a live credential.
-- Neither the desktop nor authenticated PostgREST can supply success or amount.
create function atum.award_proton_connection_reward(target_user_id uuid,target_reward_kind text,target_subject_fingerprint bytea)
returns jsonb language plpgsql security definer set search_path='' as $$
begin
  if target_reward_kind is null or target_reward_kind not in ('email','calendar')
    or target_subject_fingerprint is null or octet_length(target_subject_fingerprint)<>32 then
    raise exception 'invalid_request' using errcode='22023'; end if;
  if not atum.public_managed_subject_eligible(target_user_id) then raise exception 'denied' using errcode='42501'; end if;
  perform 1 from atum.owner_managed_model_control where singleton for update;
  perform 1 from atum.owner_managed_grants where subject_id=target_user_id for update;
  if exists(select 1 from atum.owner_managed_grants where subject_id=target_user_id and status='revoked') then
    raise exception 'denied' using errcode='42501'; end if;
  if exists(select 1 from atum_private.proton_reward_events where user_id=target_user_id and reward_kind=target_reward_kind) then
    return jsonb_build_object('state','already_earned','amount_protons',0); end if;
  if not (select awards_enabled from atum_private.proton_reward_settings where singleton)
    or not (select spending_enabled from atum_private.proton_commercial_settings where singleton) then
    raise exception 'feature_unavailable' using errcode='55000'; end if;
  if exists(select 1 from atum_private.proton_reward_events where provider='google'
    and reward_kind=target_reward_kind and subject_fingerprint=target_subject_fingerprint) then
    return jsonb_build_object('state','connection_already_rewarded','amount_protons',0); end if;
  -- Reuse the existing once-only signup path if its budget permits it. A reward
  -- remains available when signup issuance is capped or was never granted.
  perform atum_private.ensure_proton_wallet(target_user_id);
  insert into atum_private.proton_wallets(user_id) values(target_user_id) on conflict do nothing;
  perform 1 from atum_private.proton_wallets where user_id=target_user_id for update;
  insert into atum_private.proton_reward_events(user_id,reward_kind,provider,subject_fingerprint,amount_protons)
    values(target_user_id,target_reward_kind,'google',target_subject_fingerprint,3000);
  update atum_private.proton_wallets set balance_protons=balance_protons+3000 where user_id=target_user_id;
  return jsonb_build_object('state','earned','amount_protons',3000);
end;
$$;
revoke all on function atum.desktop_proton_rewards(uuid),atum.award_proton_connection_reward(uuid,text,bytea)
  from public,anon,authenticated,service_role;
grant execute on function atum.desktop_proton_rewards(uuid),atum.award_proton_connection_reward(uuid,text,bytea) to service_role;
