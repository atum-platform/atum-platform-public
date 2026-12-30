-- Normal gateway usage is the sole company charge; 0527 stays immutable.
-- Forward fix: disable pilot ingress, retire company keys through normal billing,
-- then replace these functions in a new migration. Never erase usage/legacy receipts.
begin;
set local lock_timeout='5s';
alter table atum_private.hermes_usage_keys drop constraint hermes_usage_keys_audience_type_check;
alter table atum_private.hermes_usage_keys add constraint hermes_usage_keys_audience_type_check check(audience_type in ('owner','company'));
alter table atum_private.s2_company_turn_tariffs drop constraint s2_company_turn_tariffs_micro_protons_check;
update atum_private.s2_company_turn_tariffs set micro_protons=0;
alter table atum_private.s2_company_turn_tariffs add constraint s2_company_turn_tariffs_micro_protons_check check(micro_protons=0);
do $$ begin
 if exists(select 1 from atum_private.s2_company_turn_receipts where hold is not null and settlement is null and not expired)
 then raise exception '0533 unresolved legacy turn hold: settle or expire before upgrade'; end if;
end $$;
-- Legacy financial receipts remain intact; new receipts carry identity only.
alter table atum_private.s2_company_turn_receipts alter column hold drop not null,
 alter column funding drop not null, add column completed_at timestamptz, add column usage_ceiling bigint, add column policy_revision bigint;
create or replace function atum.s2_company_turn(p_credential text,p_room text,p_event text,p_source jsonb,p_phase text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb; payer_id uuid; agent_id uuid; member_id uuid; channel_id uuid;
  policy atum_private.company_funding_policy; meter atum_private.hermes_usage_keys;
  price bigint; stamp text; wallet_result jsonb; turn atum_private.s2_company_turn_receipts;
begin
  b:=atum.company_host_binding(p_credential);
  if b#>>'{audience,kind}' is distinct from 'company'
    or p_room is null or length(p_room)>512 or p_room !~ '^![^[:space:]]+$'
    or p_event is null or length(p_event)>512 or p_event !~ '^\$[^[:space:]]+$'
    or coalesce(p_phase,'') not in ('reserve','settle','check')
    or not coalesce(atum_private.json_keys_exact(p_source,array[
      'channelId','memberPrincipal','admissionGeneration','channelGeneration','threadRootEventId']),false)
    or length(p_source->>'threadRootEventId')>512
    or coalesce(p_source->>'threadRootEventId','') !~ '^\$[^[:space:]]+$'
    then raise exception 'matrix_denied'; end if;
  payer_id:=(b->>'payer')::uuid;
  agent_id:=(b->>'agent')::uuid;
  member_id:=(p_source->>'memberPrincipal')::uuid;
  channel_id:=(p_source->>'channelId')::uuid;
  perform 1 from atum_private.company_memberships m
    join atum.principals h on h.id=m.member and h.kind='human' and h.state='active'
    join atum_private.company_channel_admissions a on a.company=m.company and a.member=m.member
    join atum_private.company_channels c on c.company=a.company and c.id=a.channel
    join atum_private.company_channel_rooms cr on cr.company=c.company and cr.channel=c.id and cr.room=p_room
    where m.company=payer_id and m.member=member_id and m.state='active'
      and a.channel=channel_id and a.state='active' and a.membership_epoch=m.admission_epoch
      and a.generation=(p_source->>'admissionGeneration')::bigint
      and c.generation=(p_source->>'channelGeneration')::bigint
      and c.state='active' and c.visibility='public' for share of m,h,a,c,cr;
  if not found or atum_private.company_project_reader_ready_room(payer_id,channel_id) is distinct from p_room
    then raise exception 'matrix_denied'; end if;
  select t.micro_protons into price from atum_private.s2_company_turn_tariffs t
    where t.agent=agent_id and t.room=p_room for share;
  if not found then raise exception 'matrix_denied'; end if;
  if p_phase='check' then return jsonb_build_object('state','checked'); end if;
  perform atum_private.hermes_wallet_lock(payer_id);
  select * into turn from atum_private.s2_company_turn_receipts r
    where (r.payer,r.agent,r.room,r.event)=(payer_id,agent_id,p_room,p_event) for update;
  if found then
    if turn.source is distinct from p_source then raise exception 'matrix_denied'; end if;
    if p_phase='reserve' then return jsonb_build_object('state','duplicate'); end if;
    if turn.completed_at is not null then return jsonb_build_object('state','settled'); end if;
    if turn.expired or turn.opened_at < clock_timestamp()-interval '2 hours' then raise exception 'matrix_denied'; end if;
    update atum_private.s2_company_turn_receipts set completed_at=clock_timestamp()
      where (payer,agent,room,event)=(payer_id,agent_id,p_room,p_event);
    update atum_private.hermes_cap_outbox set revision=revision+1 where payer=payer_id;
    return jsonb_build_object('state','settled');
  end if;
  if p_phase<>'reserve' then raise exception 'matrix_denied'; end if;
  select * into policy from atum_private.company_funding_policy where company=payer_id for share;
  if not found or not policy.enabled then return jsonb_build_object('state','policy_refused'); end if;
  -- BillingConfig.replenish_floor_micro_usd=50000; money() converts at 40500.
  if atum_private.hermes_wallet_lock(payer_id)<50000::bigint*40500 then
    return jsonb_build_object('state','insufficient_funds'); end if;
  if policy.task_limit/40500<=0 then return jsonb_build_object('state','policy_refused'); end if;
  -- One active turn per company key; retain source identity permanently.
  if exists(select 1 from atum_private.s2_company_turn_receipts where payer=payer_id
    and agent=agent_id and completed_at is null and not expired
    and opened_at>=clock_timestamp()-interval '5 minutes') then return jsonb_build_object('state','busy'); end if;
  update atum_private.s2_company_turn_receipts set expired=true
    where payer=payer_id and agent=agent_id and completed_at is null and not expired;
  select * into strict meter from atum_private.hermes_usage_keys
    where payer=payer_id and agent=agent_id and audience_type='company'
    and (state->>'final')::boolean is not true for update;
  insert into atum_private.s2_company_turn_receipts(payer,agent,room,event,source,amount,usage_ceiling,policy_revision)
    values(payer_id,agent_id,p_room,p_event,p_source,0,
      greatest((meter.state->>'settled')::bigint,ceil(coalesce((meter.state->>'raw_highwater')::numeric,0)*1000000)::bigint)
      + policy.task_limit/40500,policy.revision);
  update atum_private.hermes_cap_outbox set revision=revision+1 where key_hash=meter.key_hash;
  return jsonb_build_object('state','reserved');
end $$;
create or replace function atum_private.s2_company_board_turn_current(p_binding jsonb, p_source jsonb, p_proof jsonb)
returns boolean language sql security definer set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum_private.s2_company_turn_tariffs
    where agent=(p_binding->>'agent')::uuid and room=p_source->>'room')
  and exists(select 1 from atum_private.s2_company_turn_receipts t
    where t.payer=(p_binding->>'payer')::uuid and t.agent=(p_binding->>'agent')::uuid
      and t.room=p_source->>'room' and t.event=p_source->>'event' and not t.expired
      and t.opened_at>=clock_timestamp()-interval '2 hours'
      and exists(select 1 from atum_private.company_memberships m
       join atum_private.company_channel_admissions a on a.company=m.company and a.member=m.member
       where m.company=t.payer and m.member=(t.source->>'memberPrincipal')::uuid and m.state='active'
       and a.channel=(t.source->>'channelId')::uuid and a.state='active' and a.membership_epoch=m.admission_epoch
       and a.generation=(t.source->>'admissionGeneration')::bigint)
      and exists(select 1 from atum_private.company_funding_policy p where p.company=t.payer and p.enabled and p.revision=t.policy_revision)
      and p_proof @> t.source)
$$;
do $$ declare body text; begin
 select pg_get_functiondef('atum_private.s2_company_turn_expire_one()'::regprocedure) into body;
 body:=replace(body,'where settlement is null and not expired', 'where settlement is null and completed_at is null and not expired');
 if position('where settlement is null and completed_at is null and not expired' in body)=0 then raise exception '0533 expire predecessor drift'; end if;
 body:=replace(body,'  perform ledger.release(turn.hold,', '  if turn.hold is not null then perform ledger.release(turn.hold,');
 if position('  if turn.hold is not null then perform ledger.release(turn.hold,' in body)=0 then raise exception '0533 expire predecessor drift'; end if;
 body:=replace(body,'turn.hold::text);', 'turn.hold::text); end if;');
 if position('turn.hold::text); end if;' in body)=0 then raise exception '0533 expire predecessor drift'; end if;
 body:=replace(body,'where hold=turn.hold', 'where (payer,agent,room,event)=(turn.payer,turn.agent,turn.room,turn.event)');
 if position('where (payer,agent,room,event)=(turn.payer,turn.agent,turn.room,turn.event)' in body)=0 then raise exception '0533 expire predecessor drift'; end if;
 execute body;
end $$;
create function atum.company_usage_ceiling(p_payer uuid,p_agent uuid) returns bigint
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select max(t.usage_ceiling) from atum_private.s2_company_turn_receipts t
 join atum_private.company_funding_policy p on p.company=t.payer and p.enabled
 join atum_private.s2_company_turn_tariffs e on e.agent=t.agent and e.room=t.room
 where t.payer=p_payer and t.agent=p_agent and not t.expired and (t.completed_at is null or t.completed_at>clock_timestamp()-interval '60 seconds')
 and p.revision=t.policy_revision
 and t.opened_at>=clock_timestamp()-interval '2 hours'
$$;
revoke all on function atum.company_usage_ceiling(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.company_usage_ceiling(uuid,uuid) to service_role;
-- Reuse the existing admin-only wallet read as the company's low balance notice.
-- No new notification transport or disclosure to ordinary members.
do $$ declare body text; begin
 select pg_get_functiondef('atum.company_wallet(uuid,uuid)'::regprocedure) into body;
 body:=replace(body,$old$'checkoutOpen',false,$old$, $new$'checkoutOpen',false,
    'lowBalanceNotice',case when (ledger._balances(p_company)->>'available')::bigint <= coalesce(v_policy.task_limit,0)
      then 'The company wallet is running low. Please top up to keep the assistant working.' else null end,$new$);
 if position('lowBalanceNotice' in body)=0 then raise exception '0533 wallet predecessor drift'; end if;
 execute body;
end $$;
notify pgrst,'reload schema';
commit;
