-- Team Space T1: make company removal loss-aware before the room manager is
-- introduced. Domain/project access is withdrawn in the command transaction;
-- 0197 supplies the controller-only Matrix ban witness and completion RPC.
begin;

create table atum_private.company_member_removal_channels (
  company uuid not null,
  member uuid not null,
  channel uuid not null,
  effect_state text not null default 'none' check (effect_state in ('none','unknown','bound')),
  room text check (room is null or room ~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'),
  room_generation bigint check (room_generation is null or room_generation > 0),
  banned_at timestamptz,
  prepared_at timestamptz not null default clock_timestamp(),
  primary key (company,member,channel),
  foreign key (company,channel) references atum_private.company_channels(company,id),
  check ((room is null)=(room_generation is null)),
  check ((effect_state='bound')=(room is not null)),
  check (banned_at is null or room is not null)
);
create index company_member_removal_channels_channel_idx
  on atum_private.company_member_removal_channels(company,channel);
alter table atum_private.company_member_removal_channels enable row level security;
revoke all on atum_private.company_member_removal_channels
  from public,anon,authenticated,service_role,ledger_service;

-- Keep the merged C1 implementation byte-for-byte behind a narrow wrapper.
alter function atum.company_workspace_command(uuid,text,uuid,jsonb)
  rename to company_workspace_command_v1;

create function atum.company_workspace_command(
  p_actor uuid,p_operation text,p_company uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_member uuid; v_prior atum_private.company_requests; v_role text;
  v_issuer text; v_result jsonb;
begin
  if p_operation<>'invite' then
    if p_operation='remove-member' and p_input is not null
      and jsonb_typeof(p_input)='object'
      and jsonb_typeof(p_input->'requestId')='string'
      and p_input->>'requestId' ~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      and jsonb_typeof(p_input->'memberPrincipal')='string'
      and p_input->>'memberPrincipal' ~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      and not exists (
        select 1 from atum_private.company_requests
        where actor=p_actor and request=(p_input->>'requestId')::uuid
      ) then
      -- v1 owns all validation, last-admin protection, membership state and the
      -- company generation bump. Only after it succeeds do we clear navigation
      -- grants and register every current channel for external reconciliation.
      v_result:=atum.company_workspace_command_v1(p_actor,p_operation,p_company,p_input);
      v_member:=(p_input->>'memberPrincipal')::uuid;
      delete from atum_private.company_project_members
        where company=p_company and member=v_member;
      insert into atum_private.company_member_removal_channels(company,member,channel)
        select p_company,v_member,c.id from atum_private.company_channels c
        where c.company=p_company
        on conflict (company,member,channel) do nothing;
      return v_result;
    end if;
    return atum.company_workspace_command_v1(p_actor,p_operation,p_company,p_input);
  end if;

  -- The only extension to invitation is a fresh `removed -> invited` path.
  -- All ordinary validation and conflicts continue through v1.
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or octet_length(p_input::text)>8192 or p_company is null
    or (select count(*) from jsonb_object_keys(p_input))<>3
    or not p_input ?& array['requestId','memberPrincipal','role']
    or jsonb_typeof(p_input->'requestId')<>'string'
    or p_input->>'requestId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or jsonb_typeof(p_input->'memberPrincipal')<>'string'
    or p_input->>'memberPrincipal' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or jsonb_typeof(p_input->'role')<>'string'
    or p_input->>'role' not in ('admin','member') then
    raise exception 'matrix_invalid';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('company-membership-cap',164));
  perform pg_advisory_xact_lock(hashtextextended('company-actor:'||p_actor::text,164));
  select * into v_prior from atum_private.company_requests
    where actor=p_actor and request=(p_input->>'requestId')::uuid;
  if found then
    if (v_prior.operation,v_prior.requested_company,v_prior.input)
      is distinct from ('invite',p_company,p_input) then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    return atum_private.company_snapshot(p_actor,p_company);
  end if;
  perform 1 from atum_private.company_workspaces
    where principal=p_company for update;
  v_role:=atum_private.company_role(p_actor,p_company);
  if v_role<>'admin' then raise exception 'matrix_denied'; end if;
  v_member:=(p_input->>'memberPrincipal')::uuid;
  select issuer into v_issuer from atum_private.company_workspaces
    where principal=p_company;
  perform 1 from atum.principals p
    join atum.principal_identities i on i.principal=p.id
    where p.id=v_member and p.kind='human' and p.state='active'
      and i.issuer=v_issuer for share of p;
  if not found then raise exception 'matrix_denied'; end if;
  if not exists (
    select 1 from atum_private.company_memberships
    where company=p_company and member=v_member and state='removed'
  ) then
    return atum.company_workspace_command_v1(p_actor,p_operation,p_company,p_input);
  end if;
  if (select count(*) from atum_private.company_memberships
      where company=p_company and state<>'removed')>=100
    or (select count(*) from atum_private.company_memberships
      where member=v_member and state<>'removed')>=100 then
    raise exception 'matrix_company_limit' using errcode='PT429',detail='86400';
  end if;
  update atum_private.company_memberships
    set state='invited',role=p_input->>'role',invitation=gen_random_uuid(),
      invited_by=p_actor,accepted_at=null
    where company=p_company and member=v_member and state='removed';
  delete from atum_private.company_member_removal_channels
    where company=p_company and member=v_member;
  -- Project grants were deleted on removal and are deliberately not restored.
  update atum_private.company_workspaces
    set generation=generation+1 where principal=p_company;
  insert into atum_private.company_requests(
    actor,request,operation,requested_company,input,result_company
  ) values(
    p_actor,(p_input->>'requestId')::uuid,'invite',p_company,p_input,p_company
  );
  return atum_private.company_snapshot(p_actor,p_company);
end $$;

revoke all on function atum.company_workspace_command(uuid,text,uuid,jsonb),
  atum.company_workspace_command_v1(uuid,text,uuid,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_workspace_command(uuid,text,uuid,jsonb)
  to service_role;

commit;
