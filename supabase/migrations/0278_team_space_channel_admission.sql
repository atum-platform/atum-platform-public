-- 0278: Team Space C2 public/private channel admission and manager plans.
-- Frozen contracts: atum.company-workspace/1.4 and company-channel-rooms/1.1.
begin;
set local lock_timeout='10s';

do $guard$
declare v_revoking bigint;
begin
  if to_regclass('atum_private.company_channel_admissions') is not null
    or to_regprocedure('atum.company_channel_command_v14(uuid,uuid,uuid,jsonb)') is not null
    or to_regprocedure('atum.company_channel_manager_term_check(uuid,text,uuid,bigint,uuid,text)') is not null
    or to_regprocedure('atum.company_channel_room_lifecycle_v11(uuid,text,uuid,uuid,jsonb)') is not null then
    raise exception '0278 apply refused: already applied or partial state';
  end if;
  if to_regprocedure('atum.company_admin_command(uuid,text,uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.company_channel_room_controller(uuid,text,uuid,uuid,jsonb)') is null then
    raise exception '0278 refused: apply 0276 and 0277 first';
  end if;
  -- The admission backfill below covers only `active` memberships. A member still
  -- `revoking` would get no admission, so the first exact room plan would find nothing to
  -- ban and witness absence for someone the pre-0278 roster still holds in the Matrix
  -- room. Refuse until every in-flight removal has finished. Locking the table makes the
  -- count race-free against a removal that starts while this migration runs.
  lock table atum_private.company_memberships in share row exclusive mode;
  select count(*) into v_revoking from atum_private.company_memberships where state='revoking';
  if v_revoking>0 then
    raise exception '0278 apply refused: % company membership(s) are revoking; finish or cancel in-flight removals before applying',v_revoking;
  end if;
end $guard$;

alter table atum_private.company_channels drop constraint company_channels_visibility_check;
alter table atum_private.company_channels drop constraint company_channels_company_display_name_key;
update atum_private.company_channels set visibility='public' where visibility='company';
alter table atum_private.company_channels alter column visibility set default 'public';
alter table atum_private.company_channels add constraint company_channels_visibility_check
  check(visibility in ('public','private'));
alter table atum_private.company_channels
  add column topic text not null default '' check(length(topic)<=250 and topic !~ '[[:cntrl:]]'),
  add column purpose text not null default '' check(length(purpose)<=500 and purpose !~ '[[:cntrl:]]'),
  add column metadata_revision bigint not null default 1 check(metadata_revision>0);
create unique index company_channels_public_name_unique
  on atum_private.company_channels(company,display_name) where visibility='public';

-- A room reconciliation may also witness that a company leaver never had this
-- channel's admission or any acknowledged/issued/uncertain grant. Keep that
-- negative witness in the durable removal ledger instead of silently skipping
-- the room and leaving the legacy completion gate wedged forever.
alter table atum_private.company_member_removal_channels
  add column nothing_to_ban_at timestamptz,
  add constraint company_member_removal_channels_one_witness
    check(nothing_to_ban_at is null or banned_at is null);

-- Frozen legacy workspace functions still spell the old company-wide value.
-- Normalize it before constraints/storage; no row after 0278 persists that value.
create function atum_private.company_channel_visibility_normalize() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.visibility='company' then new.visibility:='public'; end if;
  return new;
end $$;
create trigger company_channel_visibility_normalize
before insert or update of visibility on atum_private.company_channels
for each row execute function atum_private.company_channel_visibility_normalize();

create table atum_private.company_channel_admission_counters(
  company uuid not null,channel uuid not null,member uuid not null,
  generation bigint not null check(generation>0),
  primary key(company,channel,member),
  foreign key(company,channel) references atum_private.company_channels(company,id),
  foreign key(company,member) references atum_private.company_memberships(company,member)
);
create table atum_private.company_channel_admissions(
  company uuid not null,channel uuid not null,member uuid not null,
  membership_epoch bigint not null check(membership_epoch>0),
  generation bigint not null check(generation>0),
  state text not null check(state in ('invited','active','revoking','left','removed')),
  revoke_reason text check(revoke_reason is null or revoke_reason in ('left','removed','company_removed','epoch_changed')),
  created_at timestamptz not null default clock_timestamp(),updated_at timestamptz not null default clock_timestamp(),
  primary key(company,channel,member),
  foreign key(company,channel) references atum_private.company_channels(company,id),
  foreign key(company,member) references atum_private.company_memberships(company,member),
  check((state='revoking')=(revoke_reason is not null))
);
create index company_channel_admissions_member_idx
  on atum_private.company_channel_admissions(company,member,state,channel);

create table atum_private.company_channel_invitations(
  id uuid primary key default gen_random_uuid(),company uuid not null,channel uuid not null,member uuid not null,
  admission_generation bigint not null check(admission_generation>0),
  state text not null check(state in ('pending','accepted','declined','cancelled','expired')),
  created_by uuid not null references atum.principals(id),
  created_at timestamptz not null default clock_timestamp(),expires_at timestamptz not null,
  completed_at timestamptz,
  foreign key(company,channel) references atum_private.company_channels(company,id),
  foreign key(company,member) references atum_private.company_memberships(company,member),
  check(expires_at>created_at),check((state='pending')=(completed_at is null))
);
create unique index company_channel_invitation_pending
  on atum_private.company_channel_invitations(company,channel,member) where state='pending';

create table atum_private.company_channel_v14_requests(
  actor uuid not null references atum.principals(id),request uuid not null,
  operation text not null,company uuid not null,channel uuid,input jsonb not null,result jsonb not null,
  created_at timestamptz not null default clock_timestamp(),primary key(actor,request),unique(request)
);

alter table atum_private.company_channel_admission_counters enable row level security;
alter table atum_private.company_channel_admissions enable row level security;
alter table atum_private.company_channel_invitations enable row level security;
alter table atum_private.company_channel_v14_requests enable row level security;
revoke all on atum_private.company_channel_admission_counters,atum_private.company_channel_admissions,
  atum_private.company_channel_invitations,atum_private.company_channel_v14_requests
  from public,anon,authenticated,service_role;

create function atum_private.company_channel_next_generation(p_company uuid,p_channel uuid,p_member uuid)
returns bigint language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_generation bigint;
begin
  insert into atum_private.company_channel_admission_counters(company,channel,member,generation)
    values(p_company,p_channel,p_member,1)
    on conflict(company,channel,member) do update set generation=atum_private.company_channel_admission_counters.generation+1
    returning generation into v_generation;
  return v_generation;
end $$;

create function atum_private.company_channel_admit(
  p_company uuid,p_channel uuid,p_member uuid,p_state text
) returns bigint language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_epoch bigint; v_generation bigint; v_prior_state text;
begin
  select admission_epoch into v_epoch from atum_private.company_memberships
    where company=p_company and member=p_member and state='active' for share;
  if not found or p_state not in ('active','invited') then raise exception 'channel_unavailable'; end if;
  select state into v_prior_state from atum_private.company_channel_admissions
    where company=p_company and channel=p_channel and member=p_member for update;
  if found and v_prior_state in ('left','removed') then
    -- A witnessed terminal admission first advances through an unprojected `none`
    -- generation. A subsequent public join or private invitation is a second,
    -- independently fenced admission generation.
    perform atum_private.company_channel_next_generation(p_company,p_channel,p_member);
    delete from atum_private.company_channel_admissions
      where company=p_company and channel=p_channel and member=p_member;
  end if;
  v_generation:=atum_private.company_channel_next_generation(p_company,p_channel,p_member);
  insert into atum_private.company_channel_admissions(company,channel,member,membership_epoch,generation,state,revoke_reason)
    values(p_company,p_channel,p_member,v_epoch,v_generation,p_state,null)
    on conflict(company,channel,member) do update set membership_epoch=excluded.membership_epoch,
      generation=excluded.generation,state=excluded.state,revoke_reason=null,updated_at=clock_timestamp();
  return v_generation;
end $$;

-- Existing channels are public forever and every currently active company member
-- starts admitted at the membership epoch established by 0277.
insert into atum_private.company_channel_admission_counters(company,channel,member,generation)
  select c.company,c.id,m.member,1 from atum_private.company_channels c
  join atum_private.company_memberships m on m.company=c.company and m.state='active';
insert into atum_private.company_channel_admissions(company,channel,member,membership_epoch,generation,state)
  select c.company,c.id,m.member,m.admission_epoch,1,'active' from atum_private.company_channels c
  join atum_private.company_memberships m on m.company=c.company and m.state='active';

create function atum_private.company_channel_default_admission() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_channel uuid;
begin
  if new.state='active' and (tg_op='INSERT' or old.state is distinct from 'active'
      or old.admission_epoch is distinct from new.admission_epoch) then
    select id into v_channel from atum_private.company_channels
      where company=new.company and system_key='default' and state<>'archived';
    if v_channel is not null then perform atum_private.company_channel_admit(new.company,v_channel,new.member,'active'); end if;
  elsif new.state in ('revoking','removed') and (tg_op='INSERT' or old.state is distinct from new.state) then
    update atum_private.company_channel_admissions set state='revoking',
      revoke_reason='company_removed',updated_at=clock_timestamp()
      where company=new.company and member=new.member and state in ('active','invited');
    -- A pending channel invitation belongs to the membership it was issued to. Close it
    -- with the admission above; otherwise a re-admitted member's fresh private invitation
    -- collides with it on the one-pending-per-member index until the old one expires.
    update atum_private.company_channel_invitations set state='cancelled',completed_at=clock_timestamp()
      where company=new.company and member=new.member and state='pending';
  end if;
  return new;
end $$;
create trigger company_channel_default_admission
after insert or update of state,admission_epoch on atum_private.company_memberships
for each row execute function atum_private.company_channel_default_admission();

create function atum_private.company_channel_new_default_admission() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.system_key='default' then
    perform atum_private.company_channel_admit(new.company,new.id,m.member,'active')
      from atum_private.company_memberships m where m.company=new.company and m.state='active';
  end if;
  return new;
end $$;
create trigger company_channel_new_default_admission
after insert on atum_private.company_channels
for each row execute function atum_private.company_channel_new_default_admission();

create function atum_private.company_channel_invitation_expire(p_company uuid,p_channel uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_affected integer;
begin
  with expired as (update atum_private.company_channel_invitations set state='expired',completed_at=clock_timestamp()
    where company=p_company and channel=p_channel and state='pending' and expires_at<=clock_timestamp()
    returning member,admission_generation)
  update atum_private.company_channel_admissions a set state='revoking',revoke_reason='removed',updated_at=clock_timestamp()
    from expired e where a.company=p_company and a.channel=p_channel and a.member=e.member
      and a.state='invited' and a.generation=e.admission_generation;
  get diagnostics v_affected=row_count;
  if v_affected>0 then
    update atum_private.company_channels set generation=generation+1
      where company=p_company and id=p_channel;
  end if;
end $$;

create function atum_private.company_channel_audience(p_actor uuid,p_company uuid,p_channel uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum_private.company_memberships m
    join atum_private.company_channel_admissions a
      on a.company=m.company and a.member=m.member and a.membership_epoch=m.admission_epoch
    where m.company=p_company and m.member=p_actor and m.state='active'
      and a.channel=p_channel and a.state='active')
$$;

-- The v1 lifecycle route remains the room create/bind authority after C2, but
-- its due/ready roster is admission-scoped. Keeping these two projections in
-- one place prevents the retired company-wide exclusion ledger from making a
-- successfully reconciled private channel look perpetually due (or exceed the
-- v1 100-entry parser before the 1.1 plan can prune witnessed exclusions).
create function atum_private.company_channel_expected_members(p_company uuid,p_channel uuid) returns uuid[]
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select coalesce(array_agg(a.member order by a.member),'{}'::uuid[])
  from atum_private.company_channel_admissions a
  join atum_private.company_memberships m on m.company=a.company and m.member=a.member
    and m.state='active' and m.admission_epoch=a.membership_epoch
  join atum.principals p on p.id=a.member and p.kind='human' and p.state='active'
  where a.company=p_company and a.channel=p_channel and a.state='active'
$$;

create function atum_private.company_channel_expected_exclusions(p_company uuid,p_channel uuid) returns uuid[]
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select coalesce(array_agg(a.member order by a.member),'{}'::uuid[])
  from atum_private.company_channel_admissions a
  join atum_private.company_memberships m on m.company=a.company and m.member=a.member
  where a.company=p_company and a.channel=p_channel
    and (a.state in ('revoking','left','removed') or m.state<>'active' or m.admission_epoch<>a.membership_epoch)
$$;

create function atum_private.company_room_banned_member_refs(p_exclusions jsonb) returns jsonb
language sql immutable security definer set search_path=pg_catalog,pg_temp as $$
  select coalesce(jsonb_agg(to_jsonb(q.member_ref) order by q.first_ordinal),'[]'::jsonb)
  from (select e->>'memberRef' member_ref,min(ordinality) first_ordinal
    from jsonb_array_elements(p_exclusions) with ordinality x(e,ordinality)
    where e ? 'userId' group by e->>'memberRef') q
$$;

create function atum_private.company_channel_room_projection(p_company uuid,p_channel uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select case when r.room is not null and r.policy_witness is not null and m.singleton
      and c.state in ('active','archived') and r.reconciled_authority_generation=w.generation
      and r.reconciled_channel_generation=c.generation and r.reconciled_manager_epoch=m.assignment_epoch
      and r.reconciled_channel_state=c.state
      and ((r.reconciled_members=atum_private.company_channel_expected_members(p_company,p_channel)
          and r.reconciled_exclusions=atum_private.company_channel_expected_exclusions(p_company,p_channel))
        or (r.reconciled_members=coalesce((select array_agg(cm.member order by cm.member)
              from atum_private.company_memberships cm join atum.principals h on h.id=cm.member
              where cm.company=p_company and cm.state='active' and h.kind='human' and h.state='active'),'{}'::uuid[])
          and r.reconciled_exclusions=coalesce((select array_agg(x.member order by x.member)
              from atum_private.company_member_removal_channels x join atum_private.company_memberships cm
                on cm.company=x.company and cm.member=x.member
              where x.company=p_company and x.channel=p_channel and cm.state in ('revoking','removed')),'{}'::uuid[])))
    then jsonb_build_object('state','ready','roomId',r.room)
    else jsonb_build_object('state',case when r.failure_reason is not null then 'failed'
      when r.room is not null then 'reconciling' when r.create_attempted then 'provisioning'
      else 'not_provisioned' end,'roomId',null) end
  from atum_private.company_channel_rooms r
  join atum_private.company_channels c on c.company=r.company and c.id=r.channel
  join atum_private.company_workspaces w on w.principal=r.company
  left join atum_private.company_channel_manager m on m.singleton and m.assignment_state='active'
  where r.company=p_company and r.channel=p_channel
$$;

create function atum_private.company_channel_v14_projection(p_actor uuid,p_company uuid,p_channel uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_channels; a atum_private.company_channel_admissions;
  v_role text; v_count bigint; v_actions jsonb:='[]'::jsonb;
begin
  perform atum_private.company_channel_invitation_expire(p_company,p_channel);
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  select * into c from atum_private.company_channels where company=p_company and id=p_channel;
  if not found then raise exception 'channel_unavailable'; end if;
  select * into a from atum_private.company_channel_admissions where company=p_company and channel=p_channel
    and member=p_actor and state='active'
    and membership_epoch=(select admission_epoch from atum_private.company_memberships
      where company=p_company and member=p_actor and state='active');
  if not found then
    if c.visibility='private' then raise exception 'channel_unavailable'; end if;
    raise exception 'channel_not_admitted';
  end if;
  select count(*) into v_count from atum_private.company_channel_admissions ca
    join atum_private.company_memberships m on m.company=ca.company and m.member=ca.member
      and m.admission_epoch=ca.membership_epoch and m.state='active'
    where ca.company=p_company and ca.channel=p_channel and ca.state='active';
  if c.state<>'archived' then
    v_actions:=v_actions||jsonb_build_array('invite','update_metadata');
    if c.system_key is null then v_actions:=v_actions||jsonb_build_array('leave'); end if;
  end if;
  if c.created_by=p_actor or v_role in ('owner','admin') then
    v_actions:=v_actions||jsonb_build_array(case when c.state='archived' then 'restore' else 'archive' end);
    if c.system_key is null and c.state<>'archived' then v_actions:=v_actions||jsonb_build_array('remove'); end if;
  end if;
  return jsonb_build_object('schemaVersion',5,'channel',jsonb_build_object(
      'id',c.id,'companyId',c.company,'displayName',c.display_name,'visibility',c.visibility,
      'topic',c.topic,'purpose',c.purpose,'state',c.state,
      'ownerMemberRef',atum_private.company_member_ref(c.company,c.created_by),
      'authorityGeneration',(select generation from atum_private.company_workspaces where principal=c.company),
      'channelGeneration',c.generation,'metadataRevision',c.metadata_revision)
      ||case when c.system_key is null then '{}'::jsonb else jsonb_build_object('systemKey','default') end,
    'selfAdmission',jsonb_build_object('memberRef',atum_private.company_member_ref(a.company,a.member),
      'state',a.state,'admissionEpoch',a.membership_epoch,'admissionGeneration',a.generation),
    'memberCount',v_count,'room',atum_private.company_channel_room_projection(p_company,p_channel),
    'actions',v_actions);
end $$;

create function atum.company_channel_read_v14(p_actor uuid,p_operation text,p_company uuid,p_channel uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_channels jsonb; c atum_private.company_channels;
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  if p_operation='browse' then
    select coalesce(jsonb_agg(jsonb_build_object('id',ch.id,'companyId',ch.company,'displayName',ch.display_name,
      'visibility','public','topic',ch.topic,'purpose',ch.purpose,'state',ch.state,
      'memberCount',(select count(*) from atum_private.company_channel_admissions a
        join atum_private.company_memberships m on m.company=a.company and m.member=a.member
          and m.admission_epoch=a.membership_epoch and m.state='active'
        where a.company=ch.company and a.channel=ch.id and a.state='active'),
      'joined',atum_private.company_channel_audience(p_actor,ch.company,ch.id))
      ||case when ch.system_key is null then '{}'::jsonb else jsonb_build_object('systemKey','default') end order by ch.id),'[]'::jsonb)
      into v_channels from atum_private.company_channels ch where ch.company=p_company and ch.visibility='public';
    return jsonb_build_object('schemaVersion',5,'channels',v_channels);
  elsif p_operation='directory' then
    select coalesce(jsonb_agg(atum_private.company_channel_v14_projection(p_actor,p_company,a.channel)
      order by a.channel),'[]'::jsonb) into v_channels
      from atum_private.company_channel_admissions a
      join atum_private.company_memberships m on m.company=a.company and m.member=a.member
        and m.admission_epoch=a.membership_epoch and m.state='active'
      where a.company=p_company and a.member=p_actor and a.state='active';
    return jsonb_build_object('schemaVersion',5,'channels',v_channels);
  elsif p_operation='read' then
    return atum_private.company_channel_v14_projection(p_actor,p_company,p_channel);
  elsif p_operation='members' then
    if not atum_private.company_channel_audience(p_actor,p_company,p_channel) then raise exception 'channel_unavailable'; end if;
    select * into c from atum_private.company_channels where company=p_company and id=p_channel;
    if c.created_by<>p_actor and atum_private.company_role_v13(p_actor,p_company) not in ('owner','admin')
      then raise exception 'matrix_denied'; end if;
    return jsonb_build_object('schemaVersion',5,'channelId',p_channel,'channelGeneration',c.generation,
      'members',coalesce((select jsonb_agg(jsonb_build_object(
        'memberRef',atum_private.company_member_ref(a.company,a.member),'state',a.state,
        'admissionEpoch',a.membership_epoch,'admissionGeneration',a.generation) order by a.member)
        from atum_private.company_channel_admissions a where a.company=p_company and a.channel=p_channel),'[]'::jsonb));
  end if;
  raise exception 'matrix_invalid';
end $$;

create function atum_private.company_channel_v14_store(p_actor uuid,p_request uuid,p_operation text,
  p_company uuid,p_channel uuid,p_input jsonb,p_result jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  insert into atum_private.company_channel_v14_requests(actor,request,operation,company,channel,input,result)
    values(p_actor,p_request,p_operation,p_company,p_channel,p_input,p_result);
  return p_result;
end $$;

create function atum.company_channel_command_v14(p_actor uuid,p_company uuid,p_channel uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_request uuid; v_operation text; v_prior atum_private.company_channel_v14_requests;
  c atum_private.company_channels; a atum_private.company_channel_admissions; v_role text; v_member uuid;
  v_generation bigint; v_invitation uuid; v_result jsonb; v_name text; v_admission jsonb;
begin
  if p_actor is null or p_company is null or p_input is null or jsonb_typeof(p_input)<>'object'
    or jsonb_typeof(p_input->'requestId')<>'string' or jsonb_typeof(p_input->'operation')<>'string'
    then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid; v_operation:=p_input->>'operation';
  perform pg_advisory_xact_lock(hashtextextended('channel-v14:'||p_actor::text||':'||v_request::text,278));
  if exists(select 1 from atum_private.company_channel_v14_requests where request=v_request and actor<>p_actor)
    then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
  select * into v_prior from atum_private.company_channel_v14_requests where actor=p_actor and request=v_request;
  if found then
    if (v_prior.operation,v_prior.company,v_prior.channel,v_prior.input) is distinct from
      (v_operation,p_company,p_channel,p_input) then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    perform 1 from atum_private.company_workspaces where principal=p_company and retired_at is null for update;
    if not found then raise exception 'matrix_denied'; end if;
    v_role:=atum_private.company_role_v13(p_actor,p_company);
    if v_prior.channel is not null and not atum_private.company_channel_audience(p_actor,p_company,v_prior.channel)
      and v_operation not in ('join','accept','decline') then raise exception 'channel_unavailable'; end if;
    return jsonb_set(v_prior.result,'{replayed}','true'::jsonb);
  end if;
  perform 1 from atum_private.company_workspaces where principal=p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;
  v_role:=atum_private.company_role_v13(p_actor,p_company);

  if v_operation='create' then
    if p_channel is not null or p_input->>'visibility' not in ('public','private') then raise exception 'matrix_invalid'; end if;
    if (select channel_creation_policy from atum_private.company_workspaces where principal=p_company)='admins_only'
      and v_role not in ('owner','admin') then raise exception 'channel_creation_restricted'; end if;
    v_name:=p_input->>'displayName';
    if v_name is null or length(v_name) not between 1 and 80 or v_name<>btrim(v_name) or v_name~'[[:cntrl:]]'
      then raise exception 'matrix_invalid'; end if;
    if p_input->>'visibility'='public' and exists(select 1 from atum_private.company_channels
      where company=p_company and visibility='public' and display_name=v_name)
      then raise exception 'channel_name_conflict' using errcode='PT409'; end if;
    insert into atum_private.company_channels(company,display_name,visibility,topic,purpose,created_by)
      values(p_company,v_name,p_input->>'visibility',coalesce(p_input->>'topic',''),coalesce(p_input->>'purpose',''),p_actor)
      returning id into p_channel;
    perform atum_private.company_channel_admit(p_company,p_channel,p_actor,'active');
  else
    if p_channel is null or jsonb_typeof(p_input->'expectedChannelGeneration')<>'number' then raise exception 'matrix_invalid'; end if;
    if v_operation not in ('join','accept','decline')
      and not atum_private.company_channel_audience(p_actor,p_company,p_channel)
      then raise exception 'channel_unavailable'; end if;
    select * into c from atum_private.company_channels where company=p_company and id=p_channel for update;
    if not found then raise exception 'channel_unavailable'; end if;
    if (p_input->>'expectedChannelGeneration')::bigint<>c.generation
      then raise exception 'admission_generation_conflict' using errcode='PT409'; end if;
    perform atum_private.company_channel_invitation_expire(p_company,p_channel);
    select * into a from atum_private.company_channel_admissions where company=p_company and channel=p_channel
      and member=p_actor for update;
    if c.state='archived' and v_operation not in ('restore','update_metadata')
      then raise exception 'channel_archived' using errcode='PT409'; end if;
    if v_operation='join' then
      if c.visibility<>'public' then raise exception 'channel_unavailable'; end if;
      if found and a.state in ('active','invited','revoking') then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
      perform atum_private.company_channel_admit(p_company,p_channel,p_actor,'active');
    elsif v_operation='leave' then
      if c.system_key='default' then raise exception 'default_channel_protected' using errcode='PT409'; end if;
      if not found or a.state<>'active' or (p_input->>'expectedAdmissionGeneration')::bigint<>a.generation
        then raise exception 'admission_generation_conflict' using errcode='PT409'; end if;
      update atum_private.company_channel_admissions set state='revoking',revoke_reason='left',updated_at=clock_timestamp()
        where company=p_company and channel=p_channel and member=p_actor;
    elsif v_operation='invite' then
      if not found or a.state<>'active' then raise exception 'channel_not_admitted'; end if;
      if c.visibility<>'private' then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
      select member into v_member from atum_private.company_member_refs
        where company=p_company and member_ref=p_input->>'memberRef';
      if v_member is null or not exists(select 1 from atum_private.company_memberships
          where company=p_company and member=v_member and state='active') then raise exception 'channel_invitation_unavailable'; end if;
      v_generation:=atum_private.company_channel_admit(p_company,p_channel,v_member,'invited');
      insert into atum_private.company_channel_invitations(company,channel,member,admission_generation,state,created_by,
        created_at,expires_at) values(p_company,p_channel,v_member,v_generation,'pending',p_actor,
        statement_timestamp(),statement_timestamp()+interval '7 days') returning id into v_invitation;
    elsif v_operation='accept' then
      if not found or a.state<>'invited' or (p_input->>'expectedAdmissionGeneration')::bigint<>a.generation
        then raise exception 'admission_generation_conflict' using errcode='PT409'; end if;
      update atum_private.company_channel_invitations set state='accepted',completed_at=clock_timestamp()
        where company=p_company and channel=p_channel and member=p_actor and admission_generation=a.generation and state='pending';
      if not found then raise exception 'channel_invitation_unavailable'; end if;
      update atum_private.company_channel_admissions set state='active',updated_at=clock_timestamp()
        where company=p_company and channel=p_channel and member=p_actor;
    elsif v_operation in ('decline','cancel') then
      v_invitation:=(p_input->>'invitationId')::uuid;
      select * into a from atum_private.company_channel_admissions ca where ca.company=p_company and ca.channel=p_channel
        and exists(select 1 from atum_private.company_channel_invitations i where i.id=v_invitation
          and i.company=ca.company and i.channel=ca.channel and i.member=ca.member) for update;
      if not found then raise exception 'channel_invitation_unavailable'; end if;
      if v_operation='decline' and a.member<>p_actor then raise exception 'channel_invitation_unavailable'; end if;
      if v_operation='cancel' and v_role not in ('owner','admin') then raise exception 'matrix_denied'; end if;
      update atum_private.company_channel_invitations set state=case when v_operation='decline' then 'declined' else 'cancelled' end,
        completed_at=clock_timestamp() where id=v_invitation and state='pending';
      if not found then raise exception 'channel_invitation_unavailable'; end if;
      update atum_private.company_channel_admissions set state='revoking',revoke_reason='removed',updated_at=clock_timestamp()
        where company=p_company and channel=p_channel and member=a.member
          and generation=a.generation and state='invited';
    elsif v_operation='remove' then
      if c.system_key='default' then raise exception 'default_channel_protected' using errcode='PT409'; end if;
      if not found or a.state<>'active' then raise exception 'channel_not_admitted'; end if;
      if c.created_by<>p_actor and v_role not in ('owner','admin') then raise exception 'matrix_denied'; end if;
      select member into v_member from atum_private.company_member_refs
        where company=p_company and member_ref=p_input->>'memberRef';
      update atum_private.company_channel_admissions set state='revoking',revoke_reason='removed',updated_at=clock_timestamp()
        where company=p_company and channel=p_channel and member=v_member
          and generation=(p_input->>'expectedAdmissionGeneration')::bigint and state in ('active','invited');
      if not found then raise exception 'admission_generation_conflict' using errcode='PT409'; end if;
      update atum_private.company_channel_invitations set state='cancelled',completed_at=clock_timestamp()
        where company=p_company and channel=p_channel and member=v_member
          and admission_generation=(p_input->>'expectedAdmissionGeneration')::bigint and state='pending';
    elsif v_operation='update_metadata' then
      if not found or a.state<>'active' then raise exception 'channel_not_admitted'; end if;
      if p_input ? 'visibility' and p_input->>'visibility'<>c.visibility
        then raise exception 'channel_visibility_immutable' using errcode='PT409'; end if;
      v_name:=coalesce(p_input->>'displayName',c.display_name);
      if c.visibility='public' and v_name<>c.display_name and exists(select 1 from atum_private.company_channels
          where company=p_company and visibility='public' and display_name=v_name and id<>p_channel)
        then raise exception 'channel_name_conflict' using errcode='PT409'; end if;
      update atum_private.company_channels set display_name=v_name,topic=coalesce(p_input->>'topic',topic),
        purpose=coalesce(p_input->>'purpose',purpose),metadata_revision=metadata_revision+1,generation=generation+1
        where company=p_company and id=p_channel;
    elsif v_operation in ('archive','restore') then
      if not found or a.state<>'active' then raise exception 'channel_not_admitted'; end if;
      if c.created_by<>p_actor and v_role not in ('owner','admin') then raise exception 'matrix_denied'; end if;
      if c.system_key='default' and v_operation='archive' then raise exception 'default_channel_protected' using errcode='PT409'; end if;
      update atum_private.company_channels set state=case when v_operation='archive' then 'archived' else 'provisioning' end,
        archived_at=case when v_operation='archive' then clock_timestamp() else null end,generation=generation+1
        where company=p_company and id=p_channel
          and (v_operation='archive' and state<>'archived' or v_operation='restore' and state='archived');
      if not found then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    else raise exception 'matrix_invalid';
    end if;
  end if;
  update atum_private.company_channels set generation=generation+1
    where company=p_company and id=p_channel and v_operation in ('join','leave','invite','accept','decline','cancel','remove');
  if v_operation in ('invite','decline','cancel') then
    select i.id into v_invitation from atum_private.company_channel_invitations i
      where i.company=p_company and i.channel=p_channel
        and (v_invitation is null or i.id=v_invitation) order by i.created_at desc limit 1;
    v_result:=jsonb_build_object('schemaVersion',5,'invitation',jsonb_build_object('id',v_invitation,
      'channelId',p_channel,'memberRef',atum_private.company_member_ref(p_company,
        (select member from atum_private.company_channel_invitations where id=v_invitation)),
      'state',(select state from atum_private.company_channel_invitations where id=v_invitation),
      'createdAt',extract(epoch from (select created_at from atum_private.company_channel_invitations where id=v_invitation))::bigint,
      'expiresAt',extract(epoch from (select expires_at from atum_private.company_channel_invitations where id=v_invitation))::bigint),
      'channelGeneration',(select generation from atum_private.company_channels where company=p_company and id=p_channel),
      'replayed',false);
  else
    if v_operation in ('create','join','leave','accept','remove') then
      select jsonb_build_object('memberRef',atum_private.company_member_ref(ca.company,ca.member),
        'state',ca.state,'admissionEpoch',ca.membership_epoch,'admissionGeneration',ca.generation)
        into v_admission from atum_private.company_channel_admissions ca
        where ca.company=p_company and ca.channel=p_channel
          and ca.member=case when v_operation='remove' then v_member else p_actor end;
    end if;
    v_result:=jsonb_build_object('schemaVersion',5,'operation',v_operation,'channelId',p_channel,
      'authorityGeneration',(select generation from atum_private.company_workspaces where principal=p_company),
      'channelGeneration',(select generation from atum_private.company_channels where company=p_company and id=p_channel),
      'admission',v_admission,'replayed',false);
  end if;
  return atum_private.company_channel_v14_store(p_actor,v_request,v_operation,p_company,p_channel,p_input,v_result);
end $$;

-- Legacy reads expose only admitted public channels. Legacy mutations stay on
-- their closed bodies but enforce admission/owner/default-channel policy first.
create function atum_private.company_channel_legacy_projection(p_actor uuid,p_company uuid,p_channel uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_result jsonb;
begin
  v_result:=atum_private.company_channel_projection(p_actor,p_company,p_channel);
  v_result:=jsonb_set(v_result,'{channel,visibility}','"company"'::jsonb);
  v_result:=jsonb_set(v_result,'{room}',atum_private.company_channel_room_projection(p_company,p_channel));
  v_result:=jsonb_set(v_result,'{memberPrincipals}',coalesce((select jsonb_agg(a.member order by a.member)
    from atum_private.company_channel_admissions a
    join atum_private.company_memberships m on m.company=a.company and m.member=a.member
      and m.admission_epoch=a.membership_epoch and m.state='active'
    where a.company=p_company and a.channel=p_channel and a.state='active'),'[]'::jsonb));
  return v_result;
end $$;

-- The v1 file RPCs remain compatible, but their authority follows the C2
-- admission predicate. A later company hire therefore does not make an already
-- reconciled public channel (and all of its pre-C2 files) unreadable.
alter function atum_private.company_drive_authority(uuid,uuid,uuid,boolean)
  rename to company_drive_authority_pre_0278;
create function atum_private.company_drive_authority(
  p_actor uuid,p_company uuid,p_channel uuid,p_write boolean
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_channels; room_projection jsonb;
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  if not atum_private.company_channel_audience(p_actor,p_company,p_channel)
    then raise exception 'matrix_denied'; end if;
  select * into c from atum_private.company_channels
    where company=p_company and id=p_channel and visibility='public';
  if not found then raise exception 'matrix_denied'; end if;
  room_projection:=atum_private.company_channel_room_projection(p_company,p_channel);
  if room_projection->>'state'<>'ready' or room_projection->>'roomId' is null
    or c.state not in ('active','archived') or p_write and c.state<>'active'
    then raise exception 'matrix_denied'; end if;
  return jsonb_build_object('companyId',p_company,'channelId',p_channel,
    'roomId',room_projection->>'roomId',
    'authorityGeneration',(select generation from atum_private.company_workspaces where principal=p_company),
    'channelGeneration',c.generation,'channelState',c.state);
end $$;

alter function atum.company_channel_command(uuid,text,uuid,uuid,jsonb) rename to company_channel_command_pre_0278;
create function atum.company_channel_command(p_actor uuid,p_operation text,p_company uuid,p_channel uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_result jsonb; v_channels jsonb; c atum_private.company_channels; v_role text;
  v_locked_generation bigint; v_replay boolean:=false;
begin
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  if p_operation not in ('list','read','create','archive','restore') then
    raise exception 'matrix_invalid';
  end if;
  if p_operation in ('create','archive','restore') and v_role in ('owner','admin') then
    -- The legacy command takes the actor lock and then the company lock, and every admission
    -- writer takes the company before a channel. Take them first and in that order, so the channel
    -- lock below cannot invert it. A replay is decided under them, once a concurrent first attempt
    -- at the same request has committed: it returns the stored channel and applies nothing, so it
    -- must neither re-admit the roster nor expect the generation to have moved.
    perform pg_advisory_xact_lock(hashtextextended('company-channel-actor:'||p_actor::text,174));
    perform 1 from atum_private.company_workspaces where principal=p_company for update;
    v_role:=atum_private.company_role_v13(p_actor,p_company);
    v_replay:=case when jsonb_typeof(p_input->'requestId')='string'
        and p_input->>'requestId' ~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      then exists(select 1 from atum_private.company_channel_requests
        where actor=p_actor and request=(p_input->>'requestId')::uuid)
      else false end;
  end if;
  if p_operation='list' then
    select coalesce(jsonb_agg(atum_private.company_channel_legacy_projection(p_actor,p_company,ch.id) order by ch.id),'[]'::jsonb)
      into v_channels from atum_private.company_channels ch
      where ch.company=p_company and ch.visibility='public'
        and atum_private.company_channel_audience(p_actor,p_company,ch.id);
    return jsonb_build_object('schemaVersion',1,'channels',v_channels);
  elsif p_operation='read' then
    if not atum_private.company_channel_audience(p_actor,p_company,p_channel)
      then raise exception 'matrix_not_found'; end if;
    select * into c from atum_private.company_channels where company=p_company and id=p_channel;
    if not found or c.visibility<>'public'
      then raise exception 'matrix_not_found'; end if;
  elsif p_operation in ('archive','restore') then
    if not atum_private.company_channel_audience(p_actor,p_company,p_channel)
      then raise exception 'matrix_not_found'; end if;
    select * into c from atum_private.company_channels where company=p_company and id=p_channel for update;
    if not found or c.visibility<>'public'
      then raise exception 'matrix_not_found'; end if;
    if c.system_key='default' and p_operation='archive' then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    if c.created_by<>p_actor and v_role not in ('owner','admin') then raise exception 'matrix_denied'; end if;
    v_locked_generation:=c.generation;
  end if;
  v_result:=atum.company_channel_command_pre_0278(p_actor,p_operation,p_company,p_channel,p_input);
  if p_operation='create' then
    -- A legacy create meant company-wide public access. Preserve that effect for
    -- the active roster at creation, while future admissions still receive only
    -- #general under the C2 rule. A replay admits no one: re-running it would
    -- turn a `revoking` admission back into `active` without its ban witness.
    if not v_replay then
      perform atum_private.company_channel_admit(p_company,(v_result#>>'{channel,id}')::uuid,m.member,'active')
        from atum_private.company_memberships m where m.company=p_company and m.state='active';
    end if;
  elsif p_operation in ('archive','restore') and not v_replay
      and (v_result#>>'{channel,channelGeneration}')::bigint<>v_locked_generation+1 then
    raise exception 'matrix_request_conflict' using errcode='PT409';
  end if;
  return atum_private.company_channel_legacy_projection(p_actor,p_company,(v_result#>>'{channel,id}')::uuid);
end $$;

alter function atum.company_channel_command_v11(uuid,text,uuid,uuid,jsonb) rename to company_channel_command_v11_pre_0278;
create function atum.company_channel_command_v11(p_actor uuid,p_operation text,p_company uuid,p_channel uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_result jsonb; v_channels jsonb;
begin
  v_result:=atum.company_channel_command(p_actor,p_operation,p_company,p_channel,p_input);
  if p_operation='list' then
    select coalesce(jsonb_agg(atum_private.company_channel_snapshot_v11(p_company,e) order by e#>>'{channel,id}'),'[]'::jsonb)
      into v_channels from jsonb_array_elements(v_result->'channels') e;
    return jsonb_build_object('schemaVersion',2,'channels',v_channels);
  end if;
  return atum_private.company_channel_snapshot_v11(p_company,v_result);
end $$;

-- Manager successor: exact admission-scoped room plans. Controller transport
-- moves to these RPCs; the schemaVersion-1 RPC remains for a staged rollout.
create function atum.company_channel_manager_term_check(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_assignment_epoch bigint,
  p_holder uuid,p_lease_token text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.company_channel_manager;
begin
  perform atum_private.company_channel_manager_assert_term(
    p_controller,p_credential_digest,p_executor,p_holder,p_lease_token,p_assignment_epoch
  );
  select * into m from atum_private.company_channel_manager
    where singleton and executor=p_executor and controller=p_controller
      and assignment_epoch=p_assignment_epoch and assignment_state='active'
      and trust='active' and session_state='active' and session_expires>clock_timestamp()
    for share;
  if not found then raise exception 'matrix_denied'; end if;
  return jsonb_build_object('schemaVersion',1,'held',true,'assignmentEpoch',m.assignment_epoch);
end $$;

-- The 0197 completion function still knows only `none|unknown|bound`. Preserve
-- it for rollback and adapt the explicit C2 "nothing to ban" witness into its
-- satisfied `none` state immediately before completion.
alter function atum.company_member_removal_complete(uuid,text,uuid,uuid)
  rename to company_member_removal_complete_pre_0278;
create function atum.company_member_removal_complete(
  p_controller uuid,p_credential_digest text,p_company uuid,p_member uuid
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare generation_value bigint;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied'; end if;
  select generation into generation_value from atum_private.company_workspaces
    where principal=p_company for update;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.company_memberships
    where company=p_company and member=p_member and state='revoking' for update;
  if not found then raise exception 'matrix_denied'; end if;
  insert into atum_private.company_member_removal_channels(company,member,channel)
    select p_company,p_member,c.id from atum_private.company_channels c where c.company=p_company
    on conflict(company,member,channel) do nothing;
  update atum_private.company_member_removal_channels x set
      effect_state=case when r.room is not null then 'bound' when r.create_attempted then 'unknown' else 'none' end,
      room=r.room,room_generation=case when r.room is null then null else c.generation end,
      banned_at=case when r.room is null then null
        when x.room is distinct from r.room or x.room_generation is distinct from c.generation then null
        else x.banned_at end,
      nothing_to_ban_at=case
        when x.room is distinct from r.room or x.room_generation is distinct from c.generation then null
        else x.nothing_to_ban_at end
    from atum_private.company_channel_rooms r join atum_private.company_channels c
      on c.company=r.company and c.id=r.channel
    where x.company=p_company and x.member=p_member and r.company=x.company and r.channel=x.channel;
  if exists(select 1 from atum_private.company_project_members where company=p_company and member=p_member)
    or exists(select 1 from atum_private.company_member_removal_channels
      where company=p_company and member=p_member
        and (effect_state='unknown' or effect_state='bound' and banned_at is null and nothing_to_ban_at is null))
    then raise exception 'matrix_denied'; end if;
  update atum_private.company_memberships set state='removed',accepted_at=null
    where company=p_company and member=p_member and state='revoking';
  update atum_private.company_workspaces set generation=generation+1 where principal=p_company
    returning generation into generation_value;
  return jsonb_build_object('schemaVersion',1,'companyId',p_company,'memberPrincipal',p_member,
    'state','removed','authorityGeneration',generation_value);
end $$;

create function atum.company_channel_room_plan_v11(
  p_controller uuid,p_credential_digest text,p_company uuid,p_channel uuid,p_assignment_epoch bigint
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.company_channel_manager; c atum_private.company_channels;
  w atum_private.company_workspaces; r atum_private.company_channel_rooms;
  v_desired jsonb; v_exclusions jsonb; v_unresolved jsonb; v_possible jsonb;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into m from atum_private.company_channel_manager where singleton and controller=p_controller
    and assignment_state='active' for share;
  if not found or p_assignment_epoch is distinct from m.assignment_epoch then raise exception 'matrix_denied'; end if;
  select * into w from atum_private.company_workspaces where principal=p_company for share;
  select * into c from atum_private.company_channels where company=p_company and id=p_channel for share;
  select * into r from atum_private.company_channel_rooms where company=p_company and channel=p_channel for share;
  if c.id is null or r.channel is null then raise exception 'matrix_not_found'; end if;

  select coalesce(jsonb_agg(jsonb_build_object('memberRef',q.member_ref,'admissionEpoch',q.membership_epoch,
    'admissionGeneration',q.generation,'principal',q.member,'userId',q.matrix_user) order by q.member_ref),'[]'::jsonb)
    into v_desired from (
      select a.member,a.membership_epoch,a.generation,mr.member_ref,min(hu.matrix_user) matrix_user,count(*) mappings
      from atum_private.company_channel_admissions a
      join atum_private.company_memberships cm on cm.company=a.company and cm.member=a.member
        and cm.state='active' and cm.admission_epoch=a.membership_epoch
      join atum_private.company_member_refs mr on mr.company=a.company and mr.member=a.member
      join atum.principal_identities i on i.principal=a.member and i.issuer=w.issuer
      join atum_private.human_matrix_users hu on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
      where a.company=p_company and a.channel=p_channel and a.state='active'
      group by a.member,a.membership_epoch,a.generation,mr.member_ref having count(*)=1
    ) q;
  select coalesce(jsonb_agg(jsonb_build_object('memberRef',mr.member_ref,'admissionEpoch',a.membership_epoch,
    'reason',case when a.state='active' then 'missing_matrix_mapping' else 'invitation_uncertain' end)
    order by mr.member_ref),'[]'::jsonb) into v_unresolved
    from atum_private.company_channel_admissions a
    join atum_private.company_memberships cm on cm.company=a.company and cm.member=a.member
      and cm.state='active' and cm.admission_epoch=a.membership_epoch
    join atum_private.company_member_refs mr on mr.company=a.company and mr.member=a.member
    where a.company=p_company and a.channel=p_channel and a.state in ('active','invited')
      and (select count(*) from atum.principal_identities i join atum_private.human_matrix_users hu
        on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
        where i.principal=a.member and i.issuer=w.issuer)<>1;
  select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('memberRef',mr.member_ref,
    'admissionEpoch',a.membership_epoch,'reason',coalesce(a.revoke_reason,
      case when cm.admission_epoch<>a.membership_epoch then 'epoch_changed' else 'removed' end),
    'principal',case when q.mappings=1 then a.member end,'userId',case when q.mappings=1 then q.matrix_user end))
    order by mr.member_ref),'[]'::jsonb) into v_exclusions
    from atum_private.company_channel_admissions a
    join atum_private.company_memberships cm on cm.company=a.company and cm.member=a.member
    join atum_private.company_member_refs mr on mr.company=a.company and mr.member=a.member
    left join lateral (select min(hu.matrix_user) matrix_user,count(*) mappings
      from atum.principal_identities i join atum_private.human_matrix_users hu
        on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
      where i.principal=a.member and i.issuer=w.issuer) q on true
    where a.company=p_company and a.channel=p_channel
      and (a.state in ('revoking','left','removed') or cm.state<>'active' or cm.admission_epoch<>a.membership_epoch);
  select coalesce(jsonb_agg(jsonb_build_object('memberRef',mr.member_ref,'admissionEpoch',a.membership_epoch,
    'principal',a.member,'userId',hu.matrix_user,'source',case
      when a.member=any(r.reconciled_members) then 'acknowledged'
      when exists(select 1 from atum_private.company_channel_invitations ci
        where ci.company=a.company and ci.channel=a.channel and ci.member=a.member
          and ci.admission_generation=a.generation and ci.state='pending') then 'issued'
      else 'uncertain' end) order by mr.member_ref),'[]'::jsonb)
    into v_possible from atum_private.company_channel_admissions a
    join atum_private.company_member_refs mr on mr.company=a.company and mr.member=a.member
    join atum.principal_identities i on i.principal=a.member and i.issuer=w.issuer
    join atum_private.human_matrix_users hu on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
    where a.company=p_company and a.channel=p_channel
      and (a.member=any(r.reconciled_members) or a.state in ('invited','revoking'))
      and not exists(select 1 from jsonb_array_elements(v_desired) d where d->>'principal'=a.member::text);
  if jsonb_array_length(v_desired)>100 or jsonb_array_length(v_exclusions)>100
    or jsonb_array_length(v_unresolved)>100 or jsonb_array_length(v_possible)>200 then
    raise exception 'plan_too_large' using errcode='PT409';
  end if;
  return jsonb_build_object('schemaVersion',2,'companyId',p_company,'channelId',p_channel,
    'companyGeneration',w.generation,'channelGeneration',c.generation,'planGeneration',c.generation,
    'desiredRecipients',v_desired,'exclusions',v_exclusions,'unresolvedAdmissions',v_unresolved,
    'possibleGrants',v_possible,'action',case when c.state='archived' then 'archive'
      when c.state='provisioning' and r.reconciled_channel_state='archived' then 'restore' else 'reconcile' end,
    'metadata',jsonb_build_object('displayName',c.display_name,'topic',c.topic,
      'posting',case when c.state='archived' then 'archived_read_only' else 'enabled' end,
      'metadataRevision',c.metadata_revision));
end $$;

-- Once the manager advertises room-plan 1.1, the schemaVersion-1 route is a
-- lifecycle wire only. Project its private MAS rows from the exact admission
-- plan so historical company-wide removals cannot overflow that legacy parser,
-- and so a 1.1 acknowledgement is visible as ready on the next lifecycle read.
create function atum_private.company_channel_lifecycle_context_v11(
  p_controller uuid,p_digest text,p_company uuid,p_channel uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare w atum_private.company_workspaces; ch atum_private.company_channels;
  m atum_private.company_channel_manager; v_plan jsonb; v_members jsonb; v_exclusions jsonb;
begin
  select * into w from atum_private.company_workspaces where principal=p_company for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id=p_company and kind='organization' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into ch from atum_private.company_channels where company=p_company and id=p_channel for share;
  if not found then raise exception 'matrix_not_found'; end if;
  select * into m from atum_private.company_channel_manager where singleton and controller=p_controller
    and assignment_state='active' for share;
  if not found then raise exception 'matrix_unavailable' using errcode='PT503'; end if;
  v_plan:=atum.company_channel_room_plan_v11(p_controller,p_digest,p_company,p_channel,m.assignment_epoch);
  select coalesce(jsonb_agg(jsonb_build_object('principal',(e->>'principal')::uuid,
    'masUser',i.subject,'userId',e->>'userId') order by (e->>'principal')::uuid),'[]'::jsonb)
    into v_members from jsonb_array_elements(v_plan->'desiredRecipients') e
    join atum.principal_identities i on i.principal=(e->>'principal')::uuid and i.issuer=w.issuer
    join atum_private.human_matrix_users hu on hu.principal=i.principal and hu.issuer=i.issuer
      and hu.mas_user=i.subject and hu.matrix_user=e->>'userId';
  select coalesce(jsonb_agg(jsonb_build_object('principal',(e->>'principal')::uuid,
    'masUser',i.subject,'userId',e->>'userId') order by (e->>'principal')::uuid),'[]'::jsonb)
    into v_exclusions from jsonb_array_elements(v_plan->'exclusions') e
    join atum.principal_identities i on e ? 'principal' and i.principal=(e->>'principal')::uuid and i.issuer=w.issuer
    join atum_private.human_matrix_users hu on hu.principal=i.principal and hu.issuer=i.issuer
      and hu.mas_user=i.subject and e ? 'userId' and hu.matrix_user=e->>'userId';
  if jsonb_array_length(v_members)<>jsonb_array_length(v_plan->'desiredRecipients')
    or jsonb_array_length(v_exclusions)<>(select count(*) from jsonb_array_elements(v_plan->'exclusions') e
      where e ? 'principal' and e ? 'userId') then
    raise exception 'matrix_unavailable' using errcode='PT503';
  end if;
  return jsonb_build_object('schemaVersion',1,'companyId',p_company,'channelId',p_channel,
    'companyGeneration',(v_plan->>'companyGeneration')::bigint,
    'channelGeneration',(v_plan->>'channelGeneration')::bigint,'channelState',ch.state,
    'posting',case when ch.state='archived' then 'archived_read_only' else 'open' end,
    'displayName',ch.display_name,'issuer',w.issuer,'managerPrincipal',m.principal,
    'managerMasUser',m.mas_user,'managerUserId',m.matrix_user,'assignmentEpoch',m.assignment_epoch,
    'members',v_members,'exclusions',v_exclusions);
end $$;

create function atum.company_channel_room_lifecycle_v11(
  p_controller uuid,p_credential_digest text,p_company uuid,p_channel uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare context jsonb; r atum_private.company_channel_rooms; op text;
  holder uuid; token text; epoch bigint; room_id text;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>12288
    or jsonb_typeof(p_input->'operation')<>'string' then raise exception 'matrix_invalid'; end if;
  op:=p_input->>'operation';
  perform 1 from atum_private.company_workspaces where principal=p_company for update;
  if not found then raise exception 'matrix_denied'; end if;
  context:=atum_private.company_channel_lifecycle_context_v11(
    p_controller,p_credential_digest,p_company,p_channel
  );
  insert into atum_private.company_channel_rooms(company,channel)
    values(p_company,p_channel) on conflict do nothing;
  select * into r from atum_private.company_channel_rooms
    where company=p_company and channel=p_channel for update;
  if op='plan' then
    if (select count(*) from jsonb_object_keys(p_input))<>1 then raise exception 'matrix_invalid'; end if;
    return atum_private.company_channel_room_plan(context,r);
  elsif op='invalidate' then
    if (select count(*) from jsonb_object_keys(p_input))<>1 then raise exception 'matrix_invalid'; end if;
    update atum_private.company_channel_rooms set reconciled_authority_generation=0,
      reconciled_channel_generation=0,reconciled_manager_epoch=0,reconciled_channel_state=null,
      reconciled_members='{}',reconciled_exclusions='{}',updated_at=clock_timestamp()
      where company=p_company and channel=p_channel returning * into r;
    return atum_private.company_channel_room_plan(context,r);
  end if;
  if jsonb_typeof(p_input->'holderId')<>'string'
    or p_input->>'holderId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or jsonb_typeof(p_input->'leaseToken')<>'string' or length(p_input->>'leaseToken') not between 32 and 512
    or p_input->>'leaseToken' !~ '^[A-Za-z0-9_-]+$'
    or jsonb_typeof(p_input->'managerAssignmentEpoch')<>'number' then raise exception 'matrix_invalid'; end if;
  holder:=(p_input->>'holderId')::uuid;token:=p_input->>'leaseToken';
  epoch:=(p_input->>'managerAssignmentEpoch')::bigint;
  perform atum_private.company_channel_manager_assert_term(p_controller,p_credential_digest,
    (select executor from atum_private.company_channel_manager where singleton),holder,token,epoch);
  perform 1 from atum_private.company_channel_manager where singleton and trust='active'
    and session_state='active' and session_expires>clock_timestamp();
  if not found or epoch<>(context->>'assignmentEpoch')::bigint then raise exception 'matrix_denied'; end if;
  if jsonb_typeof(p_input->'attemptId')<>'string' or p_input->>'attemptId'<>r.attempt::text
    or jsonb_typeof(p_input->'authorityGeneration')<>'number'
    or p_input->'authorityGeneration'<>context->'companyGeneration'
    or jsonb_typeof(p_input->'channelGeneration')<>'number'
    or p_input->'channelGeneration'<>context->'channelGeneration' then raise exception 'matrix_denied'; end if;
  if op='begin-create' then
    if (select count(*) from jsonb_object_keys(p_input))<>7 then raise exception 'matrix_invalid'; end if;
    if not r.create_attempted then
      update atum_private.company_channel_rooms set create_attempted=true,failure_reason=null,
        updated_at=clock_timestamp() where company=p_company and channel=p_channel returning * into r;
      update atum_private.company_member_removal_channels set effect_state='unknown',room=null,
        room_generation=null,banned_at=null,nothing_to_ban_at=null
        where company=p_company and channel=p_channel;
      return jsonb_build_object('schemaVersion',1,'attemptId',r.attempt,'createAllowed',true);
    end if;
    return jsonb_build_object('schemaVersion',1,'attemptId',r.attempt,'createAllowed',false);
  end if;
  if op<>'bind' or (select count(*) from jsonb_object_keys(p_input))<>9
    or jsonb_typeof(p_input->'roomId')<>'string'
    or p_input->>'roomId' !~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'
    or jsonb_typeof(p_input->'roomDigest')<>'string' or p_input->>'roomDigest' !~ '^[a-f0-9]{64}$'
    or not r.create_attempted then raise exception 'matrix_invalid'; end if;
  room_id:=p_input->>'roomId';
  if r.room is not null and r.room<>room_id then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
  if r.room_digest is not null and r.room_digest<>p_input->>'roomDigest' then
    raise exception 'matrix_request_conflict' using errcode='PT409';
  end if;
  if r.room is null then
    update atum_private.company_channel_rooms set room=room_id,room_digest=p_input->>'roomDigest',
      failure_reason=null,updated_at=clock_timestamp()
      where company=p_company and channel=p_channel returning * into r;
  end if;
  update atum_private.company_member_removal_channels set effect_state='bound',room=room_id,
    room_generation=(context->>'channelGeneration')::bigint,banned_at=null,nothing_to_ban_at=null
    where company=p_company and channel=p_channel;
  return atum_private.company_channel_room_plan(context,r);
end $$;

create function atum.company_channel_work_v11(
  p_controller uuid,p_credential_digest text,p_after_rank bigint default null,
  p_after_company uuid default null,p_after_channel uuid default null
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.company_channel_manager; items jsonb; next_cursor jsonb;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or ((p_after_rank is null)!=(p_after_company is null))
    or ((p_after_rank is null)!=(p_after_channel is null))
    or p_after_rank is not null and p_after_rank<1 then raise exception 'matrix_denied'; end if;
  select * into m from atum_private.company_channel_manager where singleton and controller=p_controller
    and assignment_state='active' for share;
  if not found then raise exception 'matrix_unavailable' using errcode='PT503'; end if;
  with candidates as (
    select r.company,r.channel,r.attempt,ch.state channel_state,r.room,r.create_attempted,r.failure_reason,
      r.reconciled_authority_generation,r.reconciled_channel_generation,r.reconciled_manager_epoch,
      r.reconciled_channel_state,r.reconciled_members,r.reconciled_exclusions,
      row_number() over(partition by r.company order by r.channel) company_rank,
      w.generation authority_generation,ch.generation channel_generation,
      atum_private.company_channel_expected_members(r.company,r.channel) members,
      atum_private.company_channel_expected_exclusions(r.company,r.channel) exclusions
    from atum_private.company_channel_rooms r
    join atum_private.company_channels ch on ch.company=r.company and ch.id=r.channel
    join atum_private.company_workspaces w on w.principal=r.company
    join atum.principals p on p.id=r.company and p.kind='organization' and p.state='active'
  ), due as (
    select * from candidates c where c.room is null
      or c.reconciled_authority_generation<>c.authority_generation
      or c.reconciled_channel_generation<>c.channel_generation
      or c.reconciled_manager_epoch<>m.assignment_epoch
      or c.reconciled_channel_state is distinct from c.channel_state
      or c.reconciled_members<>c.members or c.reconciled_exclusions<>c.exclusions
  ), paged as materialized (
    select *,row_number() over(order by company_rank,company,channel) page_row from due
    where p_after_rank is null or (company_rank,company,channel)>(p_after_rank,p_after_company,p_after_channel)
    order by company_rank,company,channel limit 101
  )
  select coalesce((select jsonb_agg(jsonb_build_object('companyId',company,'channelId',channel,
      'attemptId',attempt,'managerAssignmentEpoch',m.assignment_epoch,'roomState',case
        when failure_reason is not null then 'failed' when room is null and not create_attempted then 'not_provisioned'
        when room is null then 'provisioning' else 'reconciling' end,'action',case
        when room is null and not create_attempted then 'create' when room is null then 'recover' else 'reconcile' end)
      order by company_rank,company,channel) from paged where page_row<=100),'[]'::jsonb),
    case when (select count(*) from paged)>100 then (select jsonb_build_object('rank',company_rank,
      'companyId',company,'channelId',channel) from paged where page_row=100) else null end
    into items,next_cursor;
  return jsonb_build_object('schemaVersion',1,'managerAssignmentEpoch',m.assignment_epoch,
    'channels',items,'nextCursor',next_cursor);
end $$;

create function atum.company_channel_room_reconciled_v11(
  p_controller uuid,p_credential_digest text,p_company uuid,p_channel uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.company_channel_manager; v_plan jsonb; v_expected jsonb; v_bans jsonb;
  v_possible jsonb; v_remaining integer; v_state text; v_member uuid;
  v_before_generation bigint; v_after_generation bigint;
begin
  select * into m from atum_private.company_channel_manager where singleton and controller=p_controller
    and assignment_state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select count(*) from jsonb_object_keys(p_input))<>10
    or not p_input ?& array['schemaVersion','companyId','channelId','planGeneration','invitedMemberRefs',
      'bannedMemberRefs','witnessedPossibleGrantUserIds','metadataRevision','policyWitness','fence']
    or p_input->>'schemaVersion'<>'2' or jsonb_typeof(p_input->'fence')<>'object'
    or (select count(*) from jsonb_object_keys(p_input->'fence'))<>3
    or not p_input->'fence' ?& array['assignmentEpoch','holderId','leaseToken']
    or jsonb_typeof(p_input#>'{fence,assignmentEpoch}')<>'number'
    or jsonb_typeof(p_input#>'{fence,holderId}')<>'string'
    or coalesce(p_input#>>'{fence,holderId}','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or jsonb_typeof(p_input#>'{fence,leaseToken}')<>'string'
    or length(p_input#>>'{fence,leaseToken}') not between 32 and 512
    or coalesce(p_input#>>'{fence,leaseToken}','') !~ '^[A-Za-z0-9_-]+$'
    or jsonb_typeof(p_input->'planGeneration')<>'number'
    or jsonb_typeof(p_input->'metadataRevision')<>'number'
    or jsonb_typeof(p_input->'invitedMemberRefs')<>'array'
    or jsonb_typeof(p_input->'bannedMemberRefs')<>'array'
    or jsonb_typeof(p_input->'witnessedPossibleGrantUserIds')<>'array'
    or jsonb_typeof(p_input->'policyWitness')<>'string'
    or p_input->>'policyWitness' !~ '^[a-f0-9]{64}$'
    or p_input->>'companyId' is distinct from p_company::text
    or p_input->>'channelId' is distinct from p_channel::text
    then raise exception 'stale_plan' using errcode='PT409'; end if;
  perform atum_private.company_channel_manager_assert_term(p_controller,p_credential_digest,m.executor,
    (p_input#>>'{fence,holderId}')::uuid,p_input#>>'{fence,leaseToken}',
    (p_input#>>'{fence,assignmentEpoch}')::bigint);
  if (p_input#>>'{fence,assignmentEpoch}')::bigint<>m.assignment_epoch
    then raise exception 'stale_plan' using errcode='PT409'; end if;
  v_plan:=atum.company_channel_room_plan_v11(p_controller,p_credential_digest,p_company,p_channel,m.assignment_epoch);
  if (p_input->>'planGeneration')::bigint is distinct from (v_plan->>'planGeneration')::bigint
    or (p_input->>'metadataRevision')::bigint is distinct from (v_plan#>>'{metadata,metadataRevision}')::bigint
    then raise exception 'stale_plan' using errcode='PT409'; end if;
  select coalesce(jsonb_agg(to_jsonb(d->>'memberRef') order by d->>'memberRef'),'[]'::jsonb)
    into v_expected from jsonb_array_elements(v_plan->'desiredRecipients') d;
  v_bans:=atum_private.company_room_banned_member_refs(v_plan->'exclusions');
  select coalesce(jsonb_agg(to_jsonb(g->>'userId') order by g->>'userId'),'[]'::jsonb)
    into v_possible from jsonb_array_elements(v_plan->'possibleGrants') g;
  if p_input->'invitedMemberRefs' is distinct from v_expected
    or p_input->'bannedMemberRefs' is distinct from v_bans then raise exception 'target_mismatch' using errcode='PT409'; end if;
  if exists(select 1 from jsonb_array_elements_text(v_possible) x
      where not exists(select 1 from jsonb_array_elements_text(p_input->'witnessedPossibleGrantUserIds') y where y.value=x.value))
    then raise exception 'witness_incomplete' using errcode='PT409'; end if;
  v_remaining:=jsonb_array_length(v_plan->'unresolvedAdmissions');
  v_state:=case when v_remaining=0 then 'complete' else 'pending' end;
  v_before_generation:=(v_plan->>'companyGeneration')::bigint;
  update atum_private.company_channel_admissions a set state=case when revoke_reason='left' then 'left' else 'removed' end,
    revoke_reason=null,updated_at=clock_timestamp()
    from atum_private.company_member_refs mr
    where a.company=p_company and a.channel=p_channel and a.state='revoking'
      and mr.company=a.company and mr.member=a.member
      and (exists(select 1 from jsonb_array_elements_text(p_input->'bannedMemberRefs') b where b.value=mr.member_ref)
        or not exists(select 1 from atum.principal_identities i join atum_private.human_matrix_users hu
          on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
          where i.principal=a.member and i.issuer=(select issuer from atum_private.company_workspaces where principal=p_company)));
  -- A fully witnessed terminal admission has no remaining Matrix effect. Move
  -- its durable counter through the unprojected `none` generation, then prune
  -- the row. This applies to leave/remove as well as terminal invitations and
  -- keeps both the 1.1 plan and the lifecycle-only v1 projection bounded.
  perform atum_private.company_channel_next_generation(a.company,a.channel,a.member)
    from atum_private.company_channel_admissions a
    join atum_private.company_member_refs mr on mr.company=a.company and mr.member=a.member
    where a.company=p_company and a.channel=p_channel and a.state in ('left','removed')
      and (exists(select 1 from jsonb_array_elements_text(p_input->'bannedMemberRefs') b where b.value=mr.member_ref)
        or not exists(select 1 from atum.principal_identities i join atum_private.human_matrix_users hu
          on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
          where i.principal=a.member and i.issuer=(select issuer from atum_private.company_workspaces
            where principal=p_company)));
  delete from atum_private.company_channel_admissions a
    using atum_private.company_member_refs mr
    where a.company=p_company and a.channel=p_channel and a.state in ('left','removed')
      and mr.company=a.company and mr.member=a.member
      and (exists(select 1 from jsonb_array_elements_text(p_input->'bannedMemberRefs') b where b.value=mr.member_ref)
        or not exists(select 1 from atum.principal_identities i join atum_private.human_matrix_users hu
          on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
          where i.principal=a.member and i.issuer=(select issuer from atum_private.company_workspaces
            where principal=p_company)));
  if v_state='complete' then
    update atum_private.company_channels set state='active'
      where company=p_company and id=p_channel and state='provisioning';
    update atum_private.company_channel_rooms set
      reconciled_authority_generation=v_before_generation,
      reconciled_channel_generation=(v_plan->>'channelGeneration')::bigint,
      reconciled_manager_epoch=m.assignment_epoch,
      reconciled_channel_state=(select state from atum_private.company_channels where company=p_company and id=p_channel),
      reconciled_members=atum_private.company_channel_expected_members(p_company,p_channel),
      reconciled_exclusions=atum_private.company_channel_expected_exclusions(p_company,p_channel),
      policy_witness=p_input->>'policyWitness',failure_reason=null,updated_at=clock_timestamp()
      where company=p_company and channel=p_channel;
  end if;
  update atum_private.company_member_removal_channels x set effect_state=case when r.room is null
      then case when r.create_attempted then 'unknown' else 'none' end else 'bound' end,
    room=r.room,room_generation=case when r.room is null then null else c.generation end,
    banned_at=case when r.room is null then null else clock_timestamp() end,nothing_to_ban_at=null
    from atum_private.company_channel_rooms r join atum_private.company_channels c
      on c.company=r.company and c.id=r.channel,atum_private.company_member_refs mr
    where x.company=p_company and x.channel=p_channel and r.company=x.company and r.channel=x.channel
      and mr.company=x.company and mr.member=x.member
      and exists(select 1 from jsonb_array_elements_text(p_input->'bannedMemberRefs') b where b.value=mr.member_ref);
  -- A complete exact plan also witnesses absence. Record that fact for every
  -- revoking company member who has neither an admission nor any possible grant
  -- in this room; this is what lets multi-channel offboarding finish. A ban counts
  -- only at the room and channel generation it was taken (the completion gate resets
  -- it otherwise), and the admission that would re-ban is already pruned, so a ban
  -- gone stale because the channel moved on must be re-witnessed here as well.
  if v_state='complete' then
    update atum_private.company_member_removal_channels x set
        effect_state=case when r.room is not null then 'bound' when r.create_attempted then 'unknown' else 'none' end,
        room=r.room,room_generation=case when r.room is null then null else c.generation end,
        banned_at=null,nothing_to_ban_at=clock_timestamp()
      from atum_private.company_channel_rooms r join atum_private.company_channels c
        on c.company=r.company and c.id=r.channel
      where x.company=p_company and x.channel=p_channel
        and (x.banned_at is null or x.room_generation is distinct from c.generation
          or x.room is distinct from r.room)
        and r.company=x.company and r.channel=x.channel
        and exists(select 1 from atum_private.company_memberships cm
          where cm.company=x.company and cm.member=x.member and cm.state='revoking')
        and not exists(select 1 from atum_private.company_channel_admissions a
          where a.company=x.company and a.channel=x.channel and a.member=x.member)
        and not exists(select 1 from atum_private.company_member_refs mr
          join jsonb_array_elements(v_plan->'possibleGrants') g on g->>'memberRef'=mr.member_ref
          where mr.company=x.company and mr.member=x.member)
        and not exists(select 1 from atum_private.company_member_refs mr
          join jsonb_array_elements(v_plan->'exclusions') e on e->>'memberRef'=mr.member_ref
          where mr.company=x.company and mr.member=x.member);
  end if;
  for v_member in select distinct q.member from (
      select mr.member from atum_private.company_member_refs mr where mr.company=p_company
        and exists(select 1 from jsonb_array_elements_text(p_input->'bannedMemberRefs') b
          where b.value=mr.member_ref)
      union
      select x.member from atum_private.company_member_removal_channels x
        where x.company=p_company and x.channel=p_channel and x.nothing_to_ban_at is not null
    ) q loop
    if exists(select 1 from atum_private.company_memberships
        where company=p_company and member=v_member and state='revoking') then
      begin
        execute 'select atum.company_member_removal_complete($1,$2,$3,$4)'
          using p_controller,p_credential_digest,p_company,v_member;
      exception when raise_exception then
        if sqlerrm<>'matrix_denied' then raise; end if;
      end;
    end if;
  end loop;
  select generation into v_after_generation from atum_private.company_workspaces where principal=p_company;
  if v_after_generation>v_before_generation then
    update atum_private.company_channel_rooms set reconciled_authority_generation=v_after_generation,
      updated_at=clock_timestamp() where company=p_company and reconciled_authority_generation=v_before_generation;
    if to_regclass('atum_private.company_conversation_rooms') is not null then
      execute 'update atum_private.company_conversation_rooms set reconciled_authority_generation=$1,
        updated_at=clock_timestamp() where company=$2 and reconciled_authority_generation=$3'
        using v_after_generation,p_company,v_before_generation;
    end if;
  end if;
  return jsonb_build_object('schemaVersion',2,'companyId',p_company,'channelId',p_channel,
    'planGeneration',(v_plan->>'planGeneration')::bigint,'state',v_state,'remainingUnresolved',v_remaining);
end $$;

revoke all on function atum_private.company_channel_next_generation(uuid,uuid,uuid),
  atum_private.company_channel_visibility_normalize(),
  atum_private.company_channel_admit(uuid,uuid,uuid,text),atum_private.company_channel_default_admission(),
  atum_private.company_channel_new_default_admission(),atum_private.company_channel_invitation_expire(uuid,uuid),
  atum_private.company_channel_expected_members(uuid,uuid),
  atum_private.company_channel_expected_exclusions(uuid,uuid),
  atum_private.company_room_banned_member_refs(jsonb),
  atum_private.company_channel_lifecycle_context_v11(uuid,text,uuid,uuid),
  atum_private.company_channel_audience(uuid,uuid,uuid),atum_private.company_channel_room_projection(uuid,uuid),
  atum_private.company_channel_v14_projection(uuid,uuid,uuid),atum_private.company_channel_legacy_projection(uuid,uuid,uuid),
  atum_private.company_channel_v14_store(uuid,uuid,text,uuid,uuid,jsonb,jsonb),
  atum_private.company_drive_authority(uuid,uuid,uuid,boolean),
  atum_private.company_drive_authority_pre_0278(uuid,uuid,uuid,boolean),
  atum.company_channel_command_pre_0278(uuid,text,uuid,uuid,jsonb),
  atum.company_channel_command_v11_pre_0278(uuid,text,uuid,uuid,jsonb),
  atum.company_member_removal_complete_pre_0278(uuid,text,uuid,uuid)
  from public,anon,authenticated,service_role;
revoke all on function atum.company_channel_read_v14(uuid,text,uuid,uuid),
  atum.company_channel_command_v14(uuid,uuid,uuid,jsonb),
  atum.company_channel_manager_term_check(uuid,text,uuid,bigint,uuid,text),
  atum.company_channel_work_v11(uuid,text,bigint,uuid,uuid),
  atum.company_channel_room_lifecycle_v11(uuid,text,uuid,uuid,jsonb),
  atum.company_channel_room_plan_v11(uuid,text,uuid,uuid,bigint),
  atum.company_channel_room_reconciled_v11(uuid,text,uuid,uuid,jsonb),
  atum.company_member_removal_complete(uuid,text,uuid,uuid),
  atum.company_channel_command(uuid,text,uuid,uuid,jsonb),
  atum.company_channel_command_v11(uuid,text,uuid,uuid,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_channel_read_v14(uuid,text,uuid,uuid),
  atum.company_channel_command_v14(uuid,uuid,uuid,jsonb),
  atum.company_channel_manager_term_check(uuid,text,uuid,bigint,uuid,text),
  atum.company_channel_work_v11(uuid,text,bigint,uuid,uuid),
  atum.company_channel_room_lifecycle_v11(uuid,text,uuid,uuid,jsonb),
  atum.company_channel_room_plan_v11(uuid,text,uuid,uuid,bigint),
  atum.company_channel_room_reconciled_v11(uuid,text,uuid,uuid,jsonb),
  atum.company_member_removal_complete(uuid,text,uuid,uuid),
  atum.company_channel_command(uuid,text,uuid,uuid,jsonb),
  atum.company_channel_command_v11(uuid,text,uuid,uuid,jsonb) to service_role;

commit;
