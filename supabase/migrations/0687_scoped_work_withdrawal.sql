-- Turning Work off ends the company turn it was lent to. The withdrawal, the
-- end of that turn and the refusal of every later follow commit together.
-- Nothing calls the new functions until Shell adopts them.
-- Rollback: supabase/rollbacks/0687_scoped_work_withdrawal.down.sql
begin;
set local lock_timeout = '5s';

-- Stopped launches are few. Find them by reason without reading every grant.
create index company_base_mac_grants_stopped
  on atum_private.company_base_mac_grants(revoke_reason, company_id, epoch)
  where state = 'redeemed' and cancel_requested_at is not null and work_thread is not null;

-- A relay grant names its plan before the first colon. Any other grant is
-- ordinary Base Mac inference and is never touched here.
create function atum_private.scoped_work_plan(p_model text) returns text
language sql immutable set search_path = '' as $$
  select case when pg_catalog.strpos(p_model, ':') > 1
      and pg_catalog.split_part(p_model, ':', 1) in ('codex', 'claude')
    then pg_catalog.split_part(p_model, ':', 1) end
$$;

-- End one turn whose Work authority was withdrawn. The caller holds the row.
-- An unanswered turn gets the usual interrupted notice. A reply is withheld.
-- Finished turns, earlier notices and recorded chunks stay as they are, and
-- the existing sweep settles the hold.
create function atum_private.scoped_work_turn_close(p_turn uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare
  now_at timestamptz;
begin
  perform atum_private.company_turn_begin_close(p_turn, 'work_withdrawn');
  now_at := pg_catalog.clock_timestamp();
  update atum_private.company_turns
    set disposition = case disposition when 'pending' then 'notice' else 'cancelled' end,
        notice_kind = case disposition when 'pending' then 'interrupted' end,
        window_expires_at = case disposition when 'pending' then now_at + interval '60 seconds' end,
        cancel_reason = case disposition when 'reply' then 'work_withdrawn' else cancel_reason end,
        updated_at = now_at
    where id = p_turn and disposition in ('pending', 'reply');
end $$;

-- Every way of cancelling a relay grant ends its turn: consent, an explicit
-- stop, or a direct single or bulk grant revoke. Clearing the base already
-- cancels its own turns, so a base that is no longer the same active
-- selection is left to that code. Reads the base without locking it.
create function atum_private.scoped_work_grants_cancelled() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  r record;
begin
  for r in
    select t.id
    from after_rows n
    join before_rows o on o.grant_id = n.grant_id
    join atum_private.company_base_macs b
      on b.company_id = n.company_id and b.state = 'active' and b.epoch = n.epoch
    join atum_private.company_turns t on t.id = n.turn_id
    where o.cancel_requested_at is null and n.cancel_requested_at is not null
      and atum_private.scoped_work_plan(n.model) is not null
      and (n.state = 'redeemed' or (o.state = 'issued' and n.state = 'revoked'
        and n.revoke_reason ~ '^work_(account|plan)_off:'))
      and t.disposition in ('pending', 'reply')
    order by t.id
    for update of t
  loop
    perform atum_private.scoped_work_turn_close(r.id);
  end loop;
  return null;
end $$;

create trigger scoped_work_grants_cancelled after update on atum_private.company_base_mac_grants
  referencing old table as before_rows new table as after_rows
  for each statement execute function atum_private.scoped_work_grants_cancelled();

-- Account off covers every company that uses this person's Mac. A plan pause
-- counts only while the account is on and the pause is newer than its grant,
-- which leaves out a resume, an old pause and the rows an account revoke
-- writes for each plan. The consent functions already hold the owner lock.
-- Order: bases by company, grants by turn, then turns. Grants still waiting
-- for redemption are locked too, so a redeem cannot slip past. A launch the
-- agent had only asked to stop is taken over once, so that this withdrawal
-- lists it and the stop is tried again. Every other reason is kept.
create function atum_private.scoped_work_consent_off() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_plan text;
  v_reason text;
  v_turns uuid[];
  now_at timestamptz;
begin
  if tg_table_name = 'work_account_consents' then
    v_reason := 'work_account_off:' || new.revision;
  else
    if new.provider not in ('codex', 'claude') or not exists (
      select 1 from atum_private.work_account_consents ac
      where ac.owner = new.owner and ac.state = 'on' and new.revoked_at > ac.granted_at) then
      return null;
    end if;
    v_plan := new.provider;
    v_reason := 'work_plan_off:' || new.provider || ':' || new.revision;
  end if;

  perform 1 from atum_private.company_base_macs b
    where b.custodian_principal = new.owner and b.state = 'active'
    order by b.company_id for share;
  now_at := pg_catalog.clock_timestamp();
  select pg_catalog.array_agg(x.turn_id) into v_turns from (
    select g.turn_id
    from atum_private.company_base_mac_grants g
    join atum_private.company_base_macs b
      on b.company_id = g.company_id and b.epoch = g.epoch
     and b.device_service_id = g.device_service_id and b.enrollment_id = g.enrollment_id
     and b.enrollment_epoch = g.enrollment_epoch and b.environment_id = g.environment_id
    join atum_private.company_turns t on t.id = g.turn_id
    where b.custodian_principal = new.owner and b.state = 'active'
      and g.state in ('issued', 'redeemed')
      and atum_private.scoped_work_plan(g.model) = coalesce(v_plan, atum_private.scoped_work_plan(g.model))
      and case when g.cancel_requested_at is null
        then t.disposition = 'pending' or (t.disposition = 'reply' and t.window_expires_at > now_at)
        else g.revoke_reason = 'work_stop_requested' end
    order by g.turn_id
    for update of g
  ) x;
  if v_turns is null then return null; end if;
  perform 1 from atum_private.company_turns t where t.id = any(v_turns) order by t.id for update;

  -- Decide again now that every row is held.
  now_at := pg_catalog.clock_timestamp();
  update atum_private.company_base_mac_grants g
    set state = case g.state when 'issued' then 'revoked' else g.state end,
        revoked_at = case g.state when 'issued' then now_at end,
        cancel_requested_at = coalesce(g.cancel_requested_at, now_at),
        revoke_reason = case when g.cancel_requested_at is null
          then coalesce(g.revoke_reason, v_reason) else v_reason end
    from atum_private.company_turns t
    where g.turn_id = any(v_turns) and g.state in ('issued', 'redeemed')
      and t.id = g.turn_id and t.company = g.company_id and t.agent = g.agent_id
      and t.generation = g.process_generation and t.admitted
      and case when g.cancel_requested_at is null
        then t.disposition = 'pending' or (t.disposition = 'reply' and t.window_expires_at > now_at)
        else g.revoke_reason = 'work_stop_requested' end;
  return null;
end $$;

create trigger scoped_work_account_off after insert or update on atum_private.work_account_consents
  for each row when (new.state = 'off') execute function atum_private.scoped_work_consent_off();
create trigger scoped_work_plan_off after insert or update on atum_private.work_consents
  for each row when (new.state = 'off') execute function atum_private.scoped_work_consent_off();

-- The one projection of a launched run: the same object scoped_work_route
-- returned when the launch was bound. A reply needs everything the launch
-- needed. A stop needs only a way to reach the same Mac, so it does not ask
-- for consent, a heartbeat or an unexpired grant, and it may still use the
-- base row that was cleared straight after this epoch. A replacement, even on
-- the same Mac, a reassigned Mac, a missing key or publication and a held
-- company, member or Mac holder all return nothing.
create function atum_private.scoped_work_bound_route(
  g atum_private.company_base_mac_grants, p_cleanup boolean
) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  t atum_private.company_turns;
  b atum_private.company_base_macs;
  source jsonb;
begin
  if g.state is distinct from 'redeemed' or g.work_thread is null or g.work_run is null
     or atum_private.scoped_work_plan(g.model) is null then
    return null;
  end if;
  select * into t from atum_private.company_turns x
    where x.id = g.turn_id and x.company = g.company_id and x.agent = g.agent_id
      and x.generation = g.process_generation and x.admitted;
  if not found then return null; end if;
  select * into b from atum_private.company_base_macs x
    where x.company_id = g.company_id and x.device_service_id = g.device_service_id
      and x.enrollment_id = g.enrollment_id and x.enrollment_epoch = g.enrollment_epoch
      and x.environment_id = g.environment_id and x.environment_key_sha256 is not null
      and x.endpoint is not null and x.custodian_principal is not null
      and ((x.state = 'active' and x.epoch = g.epoch)
        or (p_cleanup and x.state = 'cleared' and x.epoch = g.epoch + 1 and exists (
          select 1 from atum_private.company_base_mac_tombstones ts
          where ts.company_id = x.company_id and ts.epoch = g.epoch
            and ts.device_service_id = x.device_service_id and ts.enrollment_id = x.enrollment_id
            and ts.environment_id = x.environment_id and ts.custodian_principal = x.custodian_principal)));
  if not found or atum_private.company_rollout_is_held(g.company_id, b.custodian_principal)
     or atum_private.company_rollout_is_held(g.company_id, t.member)
     or not exists (
       select 1 from atum_private.device_services d
       where d.device_service_id = b.device_service_id and d.owner_principal = b.custodian_principal
         and d.state = 'active' and d.platform = 'macos' and d.enrollment_epoch = b.enrollment_epoch) then
    return null;
  end if;
  if p_cleanup then
    select pg_catalog.jsonb_build_object(
      'plan', atum_private.scoped_work_plan(g.model),
      'server', pg_catalog.jsonb_build_object(
        'deviceServiceId', m.device_service_id, 'url', m.connect_url, 'expiresAt', m.expires_at_ms,
        'sealedCredential', m.sealed_credential, 'keyVersion', m.key_version))
      into source
      from atum_private.device_service_work_t3_mcp m
      where m.device_service_id = b.device_service_id and m.connect_url = b.endpoint || '/mcp'
        and m.expires_at_ms > pg_catalog.floor(extract(epoch from pg_catalog.clock_timestamp()) * 1000);
  else
    source := atum_private.scoped_work_source(b, g.model);
  end if;
  if source is null then return null; end if;
  return source || pg_catalog.jsonb_build_object(
    'route','work','companyId',g.company_id,'agentId',g.agent_id,'turnId',g.turn_id,
    'roomIncarnation',g.room_incarnation,'processGeneration',g.process_generation,
    'epoch',g.epoch,'environmentId',b.environment_id,'environmentKeySha256',b.environment_key_sha256,
    'owner',b.custodian_principal,'grantId',g.grant_id,'threadId',g.work_thread,'runId',g.work_run);
end $$;

-- One page of stop targets, in grant order. A launch that can no longer be
-- reached is counted, never guessed.
create function atum_private.scoped_work_targets(p_grants uuid[]) returns jsonb
language sql stable security definer set search_path = '' as $$
  select pg_catalog.jsonb_build_object(
      'targets', coalesce(pg_catalog.jsonb_agg(r.route order by r.grant_id)
        filter (where r.route is not null), '[]'::jsonb),
      'unavailable', pg_catalog.count(*) filter (where r.route is null))
    || case when pg_catalog.cardinality(p_grants) > 100
         then pg_catalog.jsonb_build_object('next', p_grants[100]) else '{}'::jsonb end
  from (
    select g.grant_id, atum_private.scoped_work_bound_route(g, true) as route
    from atum_private.company_base_mac_grants g
    where g.grant_id = any(p_grants[1:100])
  ) r
$$;

-- The company agent asks to stop its own launched run. Only the running
-- company process, its exact admitted turn and the bound grant are needed.
-- The grant is cancelled before the target is returned, and stays cancelled
-- when the Mac cannot be reached. A wrong caller or an unbound grant changes
-- nothing.
create function atum.scoped_work_stop_route(
  p_credential text, p_room text, p_event text, p_capability_digest text, p_grant uuid
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  binding jsonb;
  t atum_private.company_turns;
  g atum_private.company_base_mac_grants;
begin
  binding := atum.agent_runtime_credential_check(p_credential);
  if (binding->>'audience' in ('company','member') and binding->>'desired' = 'running'
      and binding->>'state' = 'active') is not true then raise exception 'matrix_denied'; end if;
  select * into t from atum_private.company_turns
    where agent = (binding->>'agent')::uuid and company = (binding->>'owner')::uuid
      and computer = (binding->>'computer')::uuid and incarnation = (binding->>'incarnation')::uuid
      and generation = (binding->>'generation')::bigint and room = p_room and event = p_event
      and capability_digest = p_capability_digest and admitted;
  if not found or p_grant is null then raise exception 'matrix_denied'; end if;

  -- Same order as clear and consent withdrawal: the base, then the grant.
  perform 1 from atum_private.company_base_macs where company_id = t.company for share;
  select * into g from atum_private.company_base_mac_grants
    where grant_id = p_grant and turn_id = t.id and company_id = t.company and agent_id = t.agent
      and process_generation = t.generation
    for update;
  if not found or g.state <> 'redeemed' or g.work_thread is null or g.work_run is null then
    raise exception 'matrix_denied';
  end if;
  if g.cancel_requested_at is null then
    update atum_private.company_base_mac_grants
      set cancel_requested_at = pg_catalog.clock_timestamp(),
          revoke_reason = coalesce(revoke_reason, 'work_stop_requested')
      where grant_id = g.grant_id
      returning * into g;
  end if;
  return coalesce(atum_private.scoped_work_bound_route(g, true), '{"unavailable":true}'::jsonb);
end $$;

-- After a consent change has committed, Shell asks which launched runs that
-- exact change stopped. Null plan means the whole account. The revision is
-- the one the consent function returned, and only that person's Macs count.
-- A repeated pause returns the account revision when that is newer. While the
-- pause is still in force that number maps back to it: one person's revisions
-- only increase, so no other change can hold the same number.
create function atum.scoped_work_withdrawn_targets(
  p_owner uuid, p_plan text, p_revision bigint, p_after uuid default null
) returns jsonb language sql stable security definer set search_path = '' as $$
  select atum_private.scoped_work_targets(coalesce(pg_catalog.array_agg(x.grant_id order by x.grant_id), '{}'))
  from (
    select g.grant_id
    from atum_private.company_base_mac_grants g
    where g.revoke_reason = any (case when p_plan is null then array['work_account_off:' || p_revision]
        else array['work_plan_off:' || p_plan || ':' || p_revision,
          'work_plan_off:' || p_plan || ':' || (
            select c.revision from atum_private.work_consents c
            join atum_private.work_account_consents ac on ac.owner = c.owner
            where c.owner = p_owner and c.provider = p_plan and c.state = 'off' and ac.state = 'on'
              and c.revoked_at > ac.granted_at and ac.revision = p_revision and ac.revision > c.revision)] end)
      and g.state = 'redeemed' and g.cancel_requested_at is not null and g.work_thread is not null
      and (p_after is null or g.grant_id > p_after)
      and p_owner = coalesce(
        (select b.custodian_principal from atum_private.company_base_macs b
          where b.company_id = g.company_id and b.epoch = g.epoch and b.state = 'active'),
        (select ts.custodian_principal from atum_private.company_base_mac_tombstones ts
          where ts.company_id = g.company_id and ts.epoch = g.epoch))
    order by g.grant_id limit 101
  ) x
$$;

-- After a manual clear has committed, Shell asks which launched runs that
-- clear stopped. Only runs cancelled by that clear, at its recorded time.
create function atum.scoped_work_cleared_targets(
  p_company uuid, p_cleared_epoch bigint, p_after uuid default null
) returns jsonb language sql stable security definer set search_path = '' as $$
  select atum_private.scoped_work_targets(coalesce(pg_catalog.array_agg(x.grant_id order by x.grant_id), '{}'))
  from (
    select g.grant_id
    from atum_private.company_base_mac_tombstones ts
    join atum_private.company_base_mac_grants g
      on g.company_id = ts.company_id and g.epoch = ts.epoch
     and g.revoke_reason = ts.reason and g.cancel_requested_at = ts.cleared_at
    where ts.company_id = p_company and ts.epoch = p_cleared_epoch and ts.reason = 'manual_clear'
      and g.state = 'redeemed' and g.work_thread is not null
      and (p_after is null or g.grant_id > p_after)
    order by g.grant_id limit 101
  ) x
$$;

-- The usual reply check, plus what kind of turn it was. A notice and a turn
-- that never used a Mac are ordinary. So is Base Mac inference that never had
-- anything to do with Work: a redeemed grant that is not cancelled, names no
-- Work plan and no Work run, on a turn the company wallet admitted. A reply
-- produced by a Work launch is scoped and comes with its launch target, so
-- Shell can ask that Mac whether its owner still allows it. Everything else
-- that touched a Mac is blocked, whether or not a publication exists.
create function atum.scoped_work_reply_check(
  p_credential text, p_room text, p_event text, p_source jsonb, p_request jsonb
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  receipt jsonb;
  v_agent uuid;
  t atum_private.company_turns;
  g atum_private.company_base_mac_grants;
  route jsonb;
begin
  -- Takes the turn row. Withdrawal waits on that row, so the grant read next
  -- is either from before the withdrawal or sees it.
  receipt := atum.company_turn(p_credential, p_room, p_event, p_source, 'check', p_request);
  v_agent := (atum.company_host_binding(p_credential)->>'agent')::uuid;
  select x.* into t from atum_private.company_turns x
    where x.agent = v_agent and x.room = p_room and x.event = p_event;
  select x.* into g from atum_private.company_base_mac_grants x where x.turn_id = t.id;
  if not found or p_request->>'kind' = 'notice'
     or (g.state = 'revoked' and g.redeemed_at is null
       and g.revoke_reason in ('base_mac_stale_heartbeat', 'base_mac_expired'))
     or (g.state = 'redeemed' and g.cancel_requested_at is null and g.work_thread is null
       and g.work_run is null and atum_private.scoped_work_plan(g.model) is null and t.hold is not null) then
    return pg_catalog.jsonb_build_object('kind','ordinary','receipt',receipt);
  end if;
  if receipt->>'state' = 'checked' and g.cancel_requested_at is null then
    route := atum_private.scoped_work_bound_route(g, false);
  end if;
  if route is null then
    return pg_catalog.jsonb_build_object('kind','blocked','receipt',receipt);
  end if;
  return pg_catalog.jsonb_build_object('kind','scoped','receipt',receipt,'route',route);
end $$;

revoke all on function
  atum_private.scoped_work_plan(text),
  atum_private.scoped_work_turn_close(uuid),
  atum_private.scoped_work_grants_cancelled(),
  atum_private.scoped_work_consent_off(),
  atum_private.scoped_work_bound_route(atum_private.company_base_mac_grants,boolean),
  atum_private.scoped_work_targets(uuid[])
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;
revoke all on function
  atum.scoped_work_stop_route(text,text,text,text,uuid),
  atum.scoped_work_withdrawn_targets(uuid,text,bigint,uuid),
  atum.scoped_work_cleared_targets(uuid,bigint,uuid),
  atum.scoped_work_reply_check(text,text,text,jsonb,jsonb)
  from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function
  atum.scoped_work_stop_route(text,text,text,text,uuid),
  atum.scoped_work_withdrawn_targets(uuid,text,bigint,uuid),
  atum.scoped_work_cleared_targets(uuid,bigint,uuid),
  atum.scoped_work_reply_check(text,text,text,jsonb,jsonb)
  to service_role;

-- Two existing functions take the grant in the same order as withdrawal. Each
-- edit needs exactly one matching predecessor, including during rollback.
do $patch$
declare
  row record;
  definition text;
begin
  for row in select * from (values
    -- A follow or bind waits for a withdrawal in progress, then reads the turn
    -- again. The first selection holds the turn and takes no grant lock.
    ('atum.scoped_work_route(text,text,text,text,uuid,text,text)',
      $before$select * into g from atum_private.company_base_mac_grants where turn_id = t.id;$before$,
      $after$if p_grant is null then
    select * into g from atum_private.company_base_mac_grants where turn_id = t.id;
  else
    select * into g from atum_private.company_base_mac_grants where turn_id = t.id for update;
    select x.* into t from atum_private.company_turns x
      where x.id = g.turn_id and x.admitted and x.state = 'open' and x.disposition = 'pending'
        and x.expires_at > pg_catalog.clock_timestamp();
    if not found or atum_private.company_turn_authority(t) is not true
       or atum_private.company_turn_room_proved(t) is not true then raise exception 'matrix_denied'; end if;
  end if;$after$),
    -- A direct revoke takes the base, then its grants in turn order.
    ('atum.company_base_mac_grant_revoke(uuid,uuid,text)',
      $before$if p_grant_id is not null then$before$,
      $after$perform 1 from atum_private.company_base_macs where company_id = p_company for share;
  perform 1 from atum_private.company_base_mac_grants
    where company_id = p_company and (p_grant_id is null or grant_id = p_grant_id)
      and (state = 'issued' or (state = 'redeemed' and cancel_requested_at is null))
    order by turn_id for update;
  v_now := pg_catalog.clock_timestamp();
  if p_grant_id is not null then$after$)
  ) as edits(signature,original,replacement)
  loop
    definition := pg_catalog.pg_get_functiondef(row.signature::regprocedure);
    if pg_catalog.array_length(pg_catalog.string_to_array(definition,row.original),1) <> 2 then
      raise exception 'unexpected definition: %', row.signature;
    end if;
    execute pg_catalog.replace(definition,row.original,row.replacement);
  end loop;
end $patch$;

notify pgrst, 'reload schema';
commit;
