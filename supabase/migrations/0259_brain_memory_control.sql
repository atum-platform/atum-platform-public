-- Owner-allocated 0259; 0258 belongs to onboarding. Outside every disposable brain.
-- Private server authority only. Reads never create consent; explicit account setup
-- creates the approved default ON. Forget is terminal, including across restoration.
begin;
create table atum_private.brain_memory_control (
  owner uuid primary key references atum.principals(id),
  state text not null check (state in ('on','off','forgotten')),
  revision bigint not null default 1 check (revision > 0),
  withdrawal_id uuid,
  forgotten_at bigint,
  updated_at timestamptz not null default clock_timestamp(),
  check ((state = 'forgotten' and withdrawal_id is not null and forgotten_at is not null)
    or (state <> 'forgotten' and withdrawal_id is null and forgotten_at is null))
);
alter table atum_private.brain_memory_control enable row level security;
revoke all on atum_private.brain_memory_control from public, anon, authenticated, service_role;

-- No public PostgREST RPC and no client owner argument. Called only over the
-- service's private PG connection after MAS/controller authority selected owner.
create function atum_private.brain_memory_control(p_owner uuid, p_action text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.brain_memory_control%rowtype;
begin
  if p_owner is null or p_action is null or p_action not in ('read','create','on','off','forget') then
    raise exception 'brain_control_invalid';
  end if;
  if p_action = 'read' then
    select * into r from atum_private.brain_memory_control where owner=p_owner;
    if not found then return null; end if;
  else
    -- Serialize absent-row creation and concurrent Off/Forget; the FK is never
    -- cascading so deleting an identity cannot accidentally remove suppression.
    perform pg_advisory_xact_lock(hashtextextended(p_owner::text, 259));
    select * into r from atum_private.brain_memory_control where owner=p_owner for update;
    if not found then
      if p_action = 'on' then raise exception 'brain_control_missing'; end if;
      if p_action = 'create' and not exists(select 1 from atum.principals where id=p_owner and state='active' and kind='human') then
        raise exception 'brain_control_denied';
      end if;
      insert into atum_private.brain_memory_control(owner,state,withdrawal_id,forgotten_at)
        values(p_owner,case p_action when 'create' then 'on' when 'off' then 'off' else 'forgotten' end,
          case when p_action='forget' then gen_random_uuid() end,
          case when p_action='forget' then floor(extract(epoch from clock_timestamp())*1000)::bigint end)
        returning * into r;
    elsif p_action <> 'create' then
      if r.state='forgotten' and p_action='on' then raise exception 'brain_control_forgotten'; end if;
      if r.state<>'forgotten' and r.state<>(case when p_action='forget' then 'forgotten' else p_action end) then
        update atum_private.brain_memory_control set
          state=case when p_action='forget' then 'forgotten' else p_action end,
          revision=revision+1, updated_at=clock_timestamp(),
          withdrawal_id=case when p_action='forget' then gen_random_uuid() end,
          forgotten_at=case when p_action='forget' then floor(extract(epoch from clock_timestamp())*1000)::bigint end
          where owner=p_owner returning * into r;
      end if;
    end if;
    -- Delivered only after commit. Contains identity/revision, never content or credentials.
    perform pg_notify('atum_brain_memory_control', jsonb_build_object('owner',r.owner,'revision',r.revision)::text);
  end if;
  return jsonb_build_object('owner',r.owner,'state',r.state,'revision',r.revision,
    'withdrawalId',r.withdrawal_id,'forgottenAt',r.forgotten_at);
end $$;
revoke all on function atum_private.brain_memory_control(uuid,text) from public,anon,authenticated;
grant execute on function atum_private.brain_memory_control(uuid,text) to service_role;
commit;
