-- Rollback of 0208_alias_renames.sql. Run once, in one transaction:
--   psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -1 -f supabase/rollbacks/0208_alias_renames.down.sql
-- It removes the rename, the hold window and the added reserved roots, and restores 0154's
-- alias_check and alias_claim and 0177's alias_directory_check. It refuses once anyone has
-- renamed (renames are permanent audit history, and a held name would lose its hold), or
-- once the policy that received the roots is approved (an approved list is not edited).
-- Export and fix forward instead.

do $$ begin
  if exists (select 1 from atum_private.alias_events where action = 'rename')
    or exists (select 1 from atum_private.aliases where held_until is not null) then
    raise exception '0208 rollback refused: handles have been renamed; export the directory and fix forward';
  end if;
  if exists (select 1 from atum_private.alias_reserved_roots r join atum_private.alias_policy_versions v
      on v.version = r.policy_version
    where v.approved_at is not null and r.category = 'service'
      and r.root in ('moon', 'ben', 'andy', 'taylor', 'troly', 'mod', 'helpdesk', 'abuse', 'root', 'api', 'www')) then
    raise exception '0208 rollback refused: the policy holding its roots is approved; fix forward';
  end if;
end $$;

drop function atum.alias_rename(uuid, uuid, text, text, uuid);

create or replace function atum.alias_check(p_handle text, p_kind text) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  h text := atum_private.alias_normalize(p_handle);
  v_refusal text;
  a atum_private.aliases;
begin
  if h is null then return jsonb_build_object('handle', null, 'available', false, 'code', 'alias_invalid'); end if;
  v_refusal := atum_private.alias_refusal(h, p_kind, atum_private.alias_policy_version(), false);
  if v_refusal is null then
    select * into a from atum_private.aliases where handle = h;
    if found and a.state <> 'available' then v_refusal := 'alias_unavailable'; end if;
  end if;
  return jsonb_build_object('handle', h, 'available', v_refusal is null, 'code', v_refusal);
end $$;

create or replace function atum.alias_directory_check(p_owner uuid, p_handle text, p_kind text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform atum_private.alias_directory_bound(p_owner, 'check');
  return atum.alias_check(p_handle, p_kind);
end $$;

create or replace function atum.alias_claim(p_owner uuid, p_target uuid, p_handle text, p_request uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  h text := atum_private.alias_normalize(p_handle);
  v_version int := atum_private.alias_policy_version();
  v_replay jsonb;
  v_refusal text;
  v_from text;
  v_holder uuid;
  t atum.principals;
  a atum_private.aliases;
begin
  if h is null or p_owner is null or p_target is null or p_request is null then
    raise exception 'alias_invalid' using errcode = '22023';
  end if;
  perform atum_private.alias_request_lock(p_owner::text, p_request);
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'alias_denied' using errcode = '42501'; end if;
  if (select approved_at from atum_private.alias_policy_versions where version = v_version) is null then
    raise exception 'alias_claims_closed' using errcode = '42501';
  end if;
  t := atum_private.alias_target(p_target);
  if t.kind in ('app', 'organization') or (t.kind = 'human' and t.id <> p_owner)
    or (t.kind = 'agent' and not exists (select 1 from atum.matrix_agents m
      where m.principal = t.id and m.owner = p_owner and m.app_id is null)) then
    raise exception 'alias_denied' using errcode = '42501';
  end if;
  a := atum_private.alias_lock(h);
  perform pg_advisory_xact_lock(hashtextextended('alias-principal:' || t.id::text, 154));
  v_replay := atum_private.alias_replay(p_owner, null, p_request, 'claim', h, t.id);
  if v_replay is not null then return v_replay; end if;
  v_refusal := atum_private.alias_refusal(h, t.kind, v_version, false);
  if v_refusal is not null then
    raise exception '%', v_refusal using errcode = case when v_refusal = 'alias_reserved' then 'PT409' else '22023' end;
  end if;
  if not (a.state = 'available' or (a.state = 'held_unassigned' and a.holder = p_owner)) then
    raise exception 'alias_unavailable' using errcode = 'PT409';
  end if;
  if exists (select 1 from atum_private.aliases where principal = t.id and state = 'assigned') then
    raise exception 'alias_rename_unavailable' using errcode = 'PT409';  -- renames are G4-18b
  end if;
  v_from := a.state;
  v_holder := a.holder;
  update atum_private.aliases set state = 'assigned', principal = t.id, holder = null,
      generation = generation + 1, policy_version = v_version, updated_at = now()
    where handle = h returning * into a;
  insert into atum_private.alias_events (handle, action, from_state, to_state, generation, principal,
      holder, actor_principal, request, policy_version)
    values (h, 'claim', v_from, 'assigned', a.generation, t.id, v_holder, p_owner, p_request, v_version);
  return atum_private.alias_result(a);
end $$;

drop function atum_private.alias_check_for(text, text, uuid);
drop function atum_private.alias_open_to(atum_private.aliases, uuid);
drop trigger aliases_hold_window on atum_private.aliases;
drop function atum_private.alias_hold_window();
alter table atum_private.aliases drop constraint aliases_held_until_only_held;
alter table atum_private.aliases drop column held_until;
drop index atum_private.alias_events_principal_renames;
alter table atum_private.alias_events drop constraint alias_events_action_check;
alter table atum_private.alias_events add constraint alias_events_action_check
  check (action in ('claim', 'reserve', 'hold', 'assign', 'quarantine', 'release'));
delete from atum_private.alias_reserved_roots
  where category = 'service'
    and root in ('moon', 'ben', 'andy', 'taylor', 'troly', 'mod', 'helpdesk', 'abuse', 'root', 'api', 'www');
