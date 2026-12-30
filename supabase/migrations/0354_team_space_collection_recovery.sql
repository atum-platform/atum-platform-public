-- Team Space collection safety and exact-attempt channel create recovery.
-- Frozen contract: atum.company-workspace/1.8.
begin;
set local lock_timeout='10s';

do $guard$ begin
  if to_regprocedure('atum.company_workspace_list_v18(uuid,text,uuid,uuid,integer,timestamptz,uuid,integer)') is not null
    or exists(select 1 from information_schema.columns where table_schema='atum_private'
      and table_name='company_channel_rooms' and column_name='unknown_create_reset_at') then
    raise exception '0354 apply refused: already applied or partial state';
  end if;
  if to_regprocedure('atum.company_conversation_room_reset_unknown_create_v12(uuid,uuid,uuid,boolean)') is null
    or to_regprocedure('atum.company_channel_read_v16(uuid,text,uuid,uuid)') is null
    or to_regprocedure('atum.company_admin_command(uuid,text,uuid,uuid,jsonb)') is null then
    raise exception '0354 refused: apply Team Space migrations through 0286 first';
  end if;
end $guard$;

-- These two caps are the largest collections understood by every frozen
-- predecessor. Archived/read-only rows still count: hiding a row must not let
-- an unbounded history poison older directory responses.
create function atum_private.company_channel_capacity_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform 1 from atum_private.company_workspaces where principal=new.company for update;
  if (select count(*) from atum_private.company_channels where company=new.company)>=100 then
    raise exception 'channel_limit_reached' using errcode='PT409';
  end if;
  return new;
end $$;
create trigger company_channel_capacity_guard
before insert on atum_private.company_channels
for each row execute function atum_private.company_channel_capacity_guard();

create function atum_private.company_conversation_capacity_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform 1 from atum_private.company_workspaces where principal=new.company for update;
  -- INSERT .. ON CONFLICT is the idempotent reuse path for an existing exact
  -- participant set. It remains usable at capacity.
  if exists(select 1 from atum_private.company_conversations
      where company=new.company and participant_digest=new.participant_digest) then
    return new;
  end if;
  if (select count(*) from atum_private.company_conversations where company=new.company)>=100 then
    raise exception 'conversation_limit_reached' using errcode='PT409';
  end if;
  return new;
end $$;
create trigger company_conversation_capacity_guard
before insert on atum_private.company_conversations
for each row execute function atum_private.company_conversation_capacity_guard();

-- Preserve the original immutable implementations so rollback is lossless.
alter function atum_private.company_snapshot(uuid,uuid) rename to company_snapshot_pre_0354;
alter function atum_private.company_admin_snapshot(uuid,uuid) rename to company_admin_snapshot_pre_0354;
alter function atum.company_invite_link_command(uuid,text,uuid,uuid,uuid,jsonb,text)
  rename to company_invite_link_command_pre_0354;
alter function atum.company_channel_command(uuid,text,uuid,uuid,jsonb)
  rename to company_channel_command_pre_0354;
alter function atum.company_channel_read_v14(uuid,text,uuid,uuid)
  rename to company_channel_read_v14_pre_0354;
alter function atum.company_channel_read_v16(uuid,text,uuid,uuid)
  rename to company_channel_read_v16_pre_0354;
alter function atum.company_conversation_read_v15(uuid,text,uuid,uuid)
  rename to company_conversation_read_v15_pre_0354;

-- v1 and v1.3 remain byte-compatible. Current authority rows sort first and
-- only the newest history fills spare slots, so churn cannot exceed max(100).
create function atum_private.company_snapshot(p_actor uuid,p_company uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text;
begin
  perform 1 from atum_private.company_workspaces where principal=p_company for share;
  v_role:=atum_private.company_role(p_actor,p_company);
  return jsonb_build_object('schemaVersion',1,'company',atum_private.company_summary(p_actor,p_company),
    'members',coalesce((select jsonb_agg(jsonb_build_object('principal',q.member,'role',q.role,'state',q.state)
        order by q.rank,q.created_at desc,q.member desc)
      from (select m.*,case when m.state in ('active','revoking') then 0 else 1 end rank
        from atum_private.company_memberships m
        where m.company=p_company and (v_role='admin' or m.state='active')
        order by case when m.state in ('active','revoking') then 0 else 1 end,m.created_at desc,m.member desc
        limit 100) q),'[]'::jsonb),
    'projects',coalesce((select jsonb_agg(jsonb_build_object('id',p.id,'displayName',p.display_name,
      'collaboration','not_provisioned','memberPrincipals',coalesce((select jsonb_agg(pm.member order by pm.member)
        from atum_private.company_project_members pm join atum_private.company_memberships m
        on m.company=pm.company and m.member=pm.member join atum.principals h on h.id=m.member
        where pm.company=p_company and pm.project=p.id and m.state='active' and h.state='active'),'[]'::jsonb)) order by p.id)
      from atum_private.company_projects p where p.company=p_company and exists(select 1
        from atum_private.company_project_members pm where pm.company=p_company and pm.project=p.id and pm.member=p_actor)),'[]'::jsonb));
end $$;

create function atum_private.company_admin_snapshot(p_actor uuid,p_company uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text;v_owner_ref text;v_generation bigint;
begin
  perform atum_private.company_invitation_expire(p_company,null);
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  select atum_private.company_member_ref(w.principal,w.owner),w.generation into v_owner_ref,v_generation
    from atum_private.company_workspaces w where w.principal=p_company;
  return jsonb_build_object('schemaVersion',4,'company',jsonb_build_object(
      'id',p_company,'displayName',(select display_name from atum_private.company_workspaces where principal=p_company),
      'role',v_role,'ownerMemberRef',v_owner_ref,'authorityGeneration',v_generation,
      'policy',jsonb_build_object('channelCreation',(select channel_creation_policy from atum_private.company_workspaces where principal=p_company))),
    'members',coalesce((select jsonb_agg(jsonb_build_object(
      'memberRef',atum_private.company_member_ref(q.company,q.member),
      'role',case when q.member=(select owner from atum_private.company_workspaces where principal=p_company)
        then 'owner' else q.role end,'state',q.state,'admissionEpoch',q.admission_epoch)
      order by q.rank,q.created_at desc,q.member desc)
      from (select m.*,case when m.state in ('active','revoking') then 0 else 1 end rank
        from atum_private.company_memberships m where m.company=p_company and m.state<>'invited'
          and (v_role in ('owner','admin') or m.member=p_actor or m.state='active')
        order by case when m.state in ('active','revoking') then 0 else 1 end,m.created_at desc,m.member desc
        limit 100) q),'[]'::jsonb),
    'invitations',case when v_role in ('owner','admin') then coalesce((select jsonb_agg(
      atum_private.company_invitation_projection(q.id) order by q.rank,q.created_at desc,q.id desc)
      from (select i.*,case when i.state='pending' then 0 else 1 end rank
        from atum_private.company_invitation_attempts i where i.company=p_company
        order by case when i.state='pending' then 0 else 1 end,i.created_at desc,i.id desc limit 100) q),'[]'::jsonb)
      else coalesce((select jsonb_agg(atum_private.company_invitation_projection(q.id)
        order by q.rank,q.created_at desc,q.id desc)
        from (select i.*,case when i.state='pending' then 0 else 1 end rank
          from atum_private.company_invitation_attempts i where i.company=p_company and i.target=p_actor
          order by case when i.state='pending' then 0 else 1 end,i.created_at desc,i.id desc limit 100) q),'[]'::jsonb) end);
end $$;

create function atum.company_invite_link_command(
  p_actor uuid,p_operation text,p_company uuid,p_link uuid,p_request uuid,p_input jsonb,p_token_digest text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text;v_retired boolean;
begin
  if p_operation<>'list' then
    return atum.company_invite_link_command_pre_0354(
      p_actor,p_operation,p_company,p_link,p_request,p_input,p_token_digest);
  end if;
  if p_actor is null or p_company is null or p_link is not null or p_request is not null
    or p_token_digest is not null or p_input<>'{}'::jsonb then raise exception 'matrix_invalid'; end if;
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  select retired_at is not null into v_retired from atum_private.company_workspaces where principal=p_company;
  return jsonb_build_object('schemaVersion',3,'links',case when v_role in ('owner','admin') then
    coalesce((select jsonb_agg(atum_private.company_invite_link_summary(q.link,v_retired)
      order by q.rank,q.created_at desc,q.id desc)
      from (select l as link,l.id,l.created_at,
          case when atum_private.company_invite_link_state(l,v_retired)='active' then 0 else 1 end rank
        from atum_private.company_invite_links l where l.company=p_company
        order by case when atum_private.company_invite_link_state(l,v_retired)='active' then 0 else 1 end,
          l.created_at desc,l.id desc limit 100) q),'[]'::jsonb) else '[]'::jsonb end);
end $$;

create function atum.company_channel_command(
  p_actor uuid,p_operation text,p_company uuid,p_channel uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_operation<>'list' then
    return atum.company_channel_command_pre_0354(p_actor,p_operation,p_company,p_channel,p_input);
  end if;
  if p_company is null or p_channel is not null or p_input<>'{}'::jsonb then raise exception 'matrix_invalid'; end if;
  perform atum_private.company_role_v13(p_actor,p_company);
  return jsonb_build_object('schemaVersion',1,'channels',coalesce((select jsonb_agg(
    atum_private.company_channel_legacy_projection(p_actor,p_company,q.id)
      order by q.rank,q.created_at desc,q.id desc)
    from (select c.*,case when c.state='archived' then 1 else 0 end rank
      from atum_private.company_channels c where c.company=p_company and c.visibility='public'
        and atum_private.company_channel_audience(p_actor,p_company,c.id)
      order by case when c.state='archived' then 1 else 0 end,c.created_at desc,c.id desc limit 100) q),'[]'::jsonb));
end $$;

create function atum.company_channel_read_v14(p_actor uuid,p_operation text,p_company uuid,p_channel uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_channels jsonb;c atum_private.company_channels;
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  if p_operation='browse' then
    select coalesce(jsonb_agg(jsonb_build_object('id',q.id,'companyId',q.company,'displayName',q.display_name,
      'visibility','public','topic',q.topic,'purpose',q.purpose,'state',q.state,
      'memberCount',(select count(*) from atum_private.company_channel_admissions a
        join atum_private.company_memberships m on m.company=a.company and m.member=a.member
          and m.admission_epoch=a.membership_epoch and m.state='active'
        where a.company=q.company and a.channel=q.id and a.state='active'),
      'joined',atum_private.company_channel_audience(p_actor,q.company,q.id))
      ||case when q.system_key is null then '{}'::jsonb else jsonb_build_object('systemKey','default') end
      order by q.rank,q.created_at desc,q.id desc),'[]'::jsonb) into v_channels
      from (select ch.*,case when ch.state='archived' then 1 else 0 end rank
        from atum_private.company_channels ch where ch.company=p_company and ch.visibility='public'
        order by case when ch.state='archived' then 1 else 0 end,ch.created_at desc,ch.id desc limit 100) q;
    return jsonb_build_object('schemaVersion',5,'channels',v_channels);
  elsif p_operation='directory' then
    select coalesce(jsonb_agg(atum_private.company_channel_v14_projection(p_actor,p_company,q.channel)
      order by q.rank,q.created_at desc,q.channel desc),'[]'::jsonb) into v_channels
      from (select a.channel,ch.created_at,case when ch.state='archived' then 1 else 0 end rank
        from atum_private.company_channel_admissions a
        join atum_private.company_memberships m on m.company=a.company and m.member=a.member
          and m.admission_epoch=a.membership_epoch and m.state='active'
        join atum_private.company_channels ch on ch.company=a.company and ch.id=a.channel
        where a.company=p_company and a.member=p_actor and a.state='active'
        order by case when ch.state='archived' then 1 else 0 end,ch.created_at desc,a.channel desc limit 100) q;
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
        'memberRef',atum_private.company_member_ref(q.company,q.member),'state',q.state,
        'admissionEpoch',q.membership_epoch,'admissionGeneration',q.generation)
        order by q.rank,q.created_at desc,q.member desc)
        from (select a.*,case when a.state in ('invited','active','revoking') then 0 else 1 end rank
          from atum_private.company_channel_admissions a where a.company=p_company and a.channel=p_channel
          order by case when a.state in ('invited','active','revoking') then 0 else 1 end,
            a.created_at desc,a.member desc limit 100) q),'[]'::jsonb));
  end if;
  raise exception 'matrix_invalid';
end $$;

create function atum.company_channel_read_v16(p_actor uuid,p_operation text,p_company uuid,p_channel uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_channels jsonb;
begin
  if p_actor is null or p_company is null or p_operation<>'browse' or p_channel is not null
    then raise exception 'matrix_invalid'; end if;
  perform atum_private.company_role_v13(p_actor,p_company);
  select coalesce(jsonb_agg(jsonb_build_object(
      'id',q.id,'companyId',q.company,'displayName',q.display_name,
      'visibility','public','topic',q.topic,'purpose',q.purpose,'state',q.state,
      'memberCount',(select count(*) from atum_private.company_channel_admissions a
        join atum_private.company_memberships m on m.company=a.company and m.member=a.member
          and m.admission_epoch=a.membership_epoch and m.state='active'
        where a.company=q.company and a.channel=q.id and a.state='active'),
      'joined',atum_private.company_channel_audience(p_actor,q.company,q.id),'channelGeneration',q.generation)
      ||case when q.system_key is null then '{}'::jsonb else jsonb_build_object('systemKey','default') end
      order by q.rank,q.created_at desc,q.id desc),'[]'::jsonb) into v_channels
    from (select ch.*,case when ch.state='archived' then 1 else 0 end rank
      from atum_private.company_channels ch where ch.company=p_company and ch.visibility='public'
      order by case when ch.state='archived' then 1 else 0 end,ch.created_at desc,ch.id desc limit 100) q;
  return jsonb_build_object('schemaVersion',7,'channels',v_channels);
end $$;

create function atum.company_conversation_read_v15(p_actor uuid,p_operation text,p_company uuid,p_conversation uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  if p_operation='directory' then
    return jsonb_build_object('schemaVersion',6,'conversations',coalesce((select jsonb_agg(
      atum_private.company_conversation_projection(p_actor,p_company,q.conversation)
      order by q.rank,q.created_at desc,q.conversation desc)
      from (select p.conversation,c.created_at,case when c.state='read_only' then 1 else 0 end rank
        from atum_private.company_conversation_participants p
        join atum_private.company_memberships m on m.company=p.company and m.member=p.member
        join atum_private.company_conversations c on c.company=p.company and c.id=p.conversation
        where p.company=p_company and p.member=p_actor and m.state='active' and m.admission_epoch=p.admission_epoch
        order by case when c.state='read_only' then 1 else 0 end,c.created_at desc,p.conversation desc limit 100) q),'[]'::jsonb));
  elsif p_operation='read' then
    return atum.company_conversation_read_v15_pre_0354(p_actor,p_operation,p_company,p_conversation);
  end if;
  raise exception 'matrix_invalid';
end $$;

-- Successor list RPC. The Shell turns the typed private keyset into an opaque
-- base64url cursor; clients never construct or inspect rank/timestamp/id.
create function atum.company_workspace_list_v18(
  p_actor uuid,p_collection text,p_company uuid,p_channel uuid,
  p_after_rank integer,p_after_created_at timestamptz,p_after_id uuid,p_limit integer
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_role text;v_items jsonb;v_next jsonb;v_retired boolean;
begin
  if p_actor is null or p_collection not in ('members','invitations','invite_links','public_channels',
      'admitted_channels','channel_members','conversations')
    or p_company is null or p_limit not between 1 and 100
    or ((p_after_rank is null)!=(p_after_created_at is null))
    or ((p_after_rank is null)!=(p_after_id is null))
    or p_after_rank is not null and p_after_rank not between 0 and 1
    or (p_collection='channel_members')<>(p_channel is not null) then raise exception 'matrix_invalid'; end if;
  v_role:=atum_private.company_role_v13(p_actor,p_company);

  if p_collection='members' then
    with eligible as (select m.member id,m.created_at,
        case when m.state in ('active','revoking') then 0 else 1 end rank,
        jsonb_build_object('memberRef',atum_private.company_member_ref(m.company,m.member),
          'role',case when m.member=w.owner then 'owner' else m.role end,'state',m.state,
          'admissionEpoch',m.admission_epoch) item
      from atum_private.company_memberships m join atum_private.company_workspaces w on w.principal=m.company
      where m.company=p_company and m.state<>'invited'
        and (v_role in ('owner','admin') or m.member=p_actor or m.state='active')),
    page as materialized (select *,row_number() over(order by rank,created_at desc,id desc) page_row from eligible
      where p_after_rank is null or rank>p_after_rank or rank=p_after_rank and (created_at,id)<(p_after_created_at,p_after_id)
      order by rank,created_at desc,id desc limit p_limit+1)
    select coalesce(jsonb_agg(item order by page_row) filter(where page_row<=p_limit),'[]'::jsonb),
      case when count(*)>p_limit then (select jsonb_build_object('rank',rank,'createdAt',created_at,'id',id)
        from page where page_row=p_limit) end into v_items,v_next from page;
  elsif p_collection='invitations' then
    perform atum_private.company_invitation_expire(p_company,null);
    with eligible as (select i.id,i.created_at,case when i.state='pending' then 0 else 1 end rank,
        atum_private.company_invitation_projection(i.id) item
      from atum_private.company_invitation_attempts i where i.company=p_company
        and (v_role in ('owner','admin') or i.target=p_actor)),
    page as materialized (select *,row_number() over(order by rank,created_at desc,id desc) page_row from eligible
      where p_after_rank is null or rank>p_after_rank or rank=p_after_rank and (created_at,id)<(p_after_created_at,p_after_id)
      order by rank,created_at desc,id desc limit p_limit+1)
    select coalesce(jsonb_agg(item order by page_row) filter(where page_row<=p_limit),'[]'::jsonb),
      case when count(*)>p_limit then (select jsonb_build_object('rank',rank,'createdAt',created_at,'id',id)
        from page where page_row=p_limit) end into v_items,v_next from page;
  elsif p_collection='invite_links' then
    select retired_at is not null into v_retired from atum_private.company_workspaces where principal=p_company;
    with eligible as (select l.id,l.created_at,
        case when atum_private.company_invite_link_state(l,v_retired)='active' then 0 else 1 end rank,
        atum_private.company_invite_link_summary(l,v_retired) item
      from atum_private.company_invite_links l where l.company=p_company and v_role in ('owner','admin')),
    page as materialized (select *,row_number() over(order by rank,created_at desc,id desc) page_row from eligible
      where p_after_rank is null or rank>p_after_rank or rank=p_after_rank and (created_at,id)<(p_after_created_at,p_after_id)
      order by rank,created_at desc,id desc limit p_limit+1)
    select coalesce(jsonb_agg(item order by page_row) filter(where page_row<=p_limit),'[]'::jsonb),
      case when count(*)>p_limit then (select jsonb_build_object('rank',rank,'createdAt',created_at,'id',id)
        from page where page_row=p_limit) end into v_items,v_next from page;
  elsif p_collection='public_channels' then
    with eligible as (select ch.id,ch.created_at,case when ch.state='archived' then 1 else 0 end rank,
        jsonb_build_object('id',ch.id,'companyId',ch.company,'displayName',ch.display_name,'visibility','public',
          'topic',ch.topic,'purpose',ch.purpose,'state',ch.state,
          'memberCount',(select count(*) from atum_private.company_channel_admissions a
            join atum_private.company_memberships m on m.company=a.company and m.member=a.member
              and m.admission_epoch=a.membership_epoch and m.state='active'
            where a.company=ch.company and a.channel=ch.id and a.state='active'),
          'joined',atum_private.company_channel_audience(p_actor,ch.company,ch.id),'channelGeneration',ch.generation)
          ||case when ch.system_key is null then '{}'::jsonb else jsonb_build_object('systemKey','default') end item
      from atum_private.company_channels ch where ch.company=p_company and ch.visibility='public'),
    page as materialized (select *,row_number() over(order by rank,created_at desc,id desc) page_row from eligible
      where p_after_rank is null or rank>p_after_rank or rank=p_after_rank and (created_at,id)<(p_after_created_at,p_after_id)
      order by rank,created_at desc,id desc limit p_limit+1)
    select coalesce(jsonb_agg(item order by page_row) filter(where page_row<=p_limit),'[]'::jsonb),
      case when count(*)>p_limit then (select jsonb_build_object('rank',rank,'createdAt',created_at,'id',id)
        from page where page_row=p_limit) end into v_items,v_next from page;
  elsif p_collection='admitted_channels' then
    with eligible as (select ch.id,ch.created_at,case when ch.state='archived' then 1 else 0 end rank,
        atum_private.company_channel_v14_projection(p_actor,p_company,ch.id) item
      from atum_private.company_channel_admissions a
      join atum_private.company_memberships m on m.company=a.company and m.member=a.member
        and m.admission_epoch=a.membership_epoch and m.state='active'
      join atum_private.company_channels ch on ch.company=a.company and ch.id=a.channel
      where a.company=p_company and a.member=p_actor and a.state='active'),
    page as materialized (select *,row_number() over(order by rank,created_at desc,id desc) page_row from eligible
      where p_after_rank is null or rank>p_after_rank or rank=p_after_rank and (created_at,id)<(p_after_created_at,p_after_id)
      order by rank,created_at desc,id desc limit p_limit+1)
    select coalesce(jsonb_agg(item order by page_row) filter(where page_row<=p_limit),'[]'::jsonb),
      case when count(*)>p_limit then (select jsonb_build_object('rank',rank,'createdAt',created_at,'id',id)
        from page where page_row=p_limit) end into v_items,v_next from page;
  elsif p_collection='channel_members' then
    if not atum_private.company_channel_audience(p_actor,p_company,p_channel) then raise exception 'channel_unavailable'; end if;
    perform 1 from atum_private.company_channels c where c.company=p_company and c.id=p_channel
      and (c.created_by=p_actor or v_role in ('owner','admin'));
    if not found then raise exception 'matrix_denied'; end if;
    with eligible as (select a.member id,a.created_at,
        case when a.state in ('invited','active','revoking') then 0 else 1 end rank,
        jsonb_build_object('memberRef',atum_private.company_member_ref(a.company,a.member),'state',a.state,
          'admissionEpoch',a.membership_epoch,'admissionGeneration',a.generation) item
      from atum_private.company_channel_admissions a where a.company=p_company and a.channel=p_channel),
    page as materialized (select *,row_number() over(order by rank,created_at desc,id desc) page_row from eligible
      where p_after_rank is null or rank>p_after_rank or rank=p_after_rank and (created_at,id)<(p_after_created_at,p_after_id)
      order by rank,created_at desc,id desc limit p_limit+1)
    select coalesce(jsonb_agg(item order by page_row) filter(where page_row<=p_limit),'[]'::jsonb),
      case when count(*)>p_limit then (select jsonb_build_object('rank',rank,'createdAt',created_at,'id',id)
        from page where page_row=p_limit) end into v_items,v_next from page;
  else
    with eligible as (select c.id,c.created_at,case when c.state='read_only' then 1 else 0 end rank,
        atum_private.company_conversation_projection(p_actor,p_company,c.id) item
      from atum_private.company_conversation_participants p
      join atum_private.company_memberships m on m.company=p.company and m.member=p.member
      join atum_private.company_conversations c on c.company=p.company and c.id=p.conversation
      where p.company=p_company and p.member=p_actor and m.state='active' and m.admission_epoch=p.admission_epoch),
    page as materialized (select *,row_number() over(order by rank,created_at desc,id desc) page_row from eligible
      where p_after_rank is null or rank>p_after_rank or rank=p_after_rank and (created_at,id)<(p_after_created_at,p_after_id)
      order by rank,created_at desc,id desc limit p_limit+1)
    select coalesce(jsonb_agg(item order by page_row) filter(where page_row<=p_limit),'[]'::jsonb),
      case when count(*)>p_limit then (select jsonb_build_object('rank',rank,'createdAt',created_at,'id',id)
        from page where page_row=p_limit) end into v_items,v_next from page;
  end if;
  return jsonb_build_object('schemaVersion',9,'collection',p_collection,'items',v_items,'nextCursor',v_next);
end $$;

-- Channel counterpart to the conversation reset. SQL cannot inspect Matrix;
-- the operator/controller must affirm exact-attempt immutable-metadata absence.
alter table atum_private.company_channel_rooms
  add column unknown_create_reset_at timestamptz,
  add column unknown_create_reset_attempt uuid,
  add constraint company_channel_room_reset_complete check(
    (unknown_create_reset_at is null)=(unknown_create_reset_attempt is null));

create function atum.company_channel_room_reset_unknown_create_v18(
  p_company uuid,p_channel uuid,p_attempt uuid,p_provider_absent boolean
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_channel_rooms;v_new uuid;
begin
  perform 1 from atum_private.company_workspaces where principal=p_company for update;
  if not found then raise exception 'matrix_denied'; end if;
  select * into r from atum_private.company_channel_rooms
    where company=p_company and channel=p_channel for update;
  if not found or p_provider_absent is not true or p_attempt is null or r.attempt<>p_attempt
    or not r.create_attempted or r.room is not null or r.room_digest is not null
    or r.updated_at>clock_timestamp()-interval '10 minutes' then raise exception 'matrix_denied'; end if;
  v_new:=gen_random_uuid();
  update atum_private.company_channel_rooms set attempt=v_new,create_attempted=false,
    failure_reason=null,unknown_create_reset_at=clock_timestamp(),unknown_create_reset_attempt=r.attempt,
    updated_at=clock_timestamp() where company=p_company and channel=p_channel;
  return jsonb_build_object('schemaVersion',9,'companyId',p_company,'channelId',p_channel,
    'abandonedAttemptId',r.attempt,'attemptId',v_new,'state','new');
end $$;

revoke all on function atum_private.company_channel_capacity_guard(),
  atum_private.company_conversation_capacity_guard(),
  atum_private.company_snapshot(uuid,uuid),atum_private.company_admin_snapshot(uuid,uuid),
  atum.company_invite_link_command(uuid,text,uuid,uuid,uuid,jsonb,text),
  atum.company_channel_command(uuid,text,uuid,uuid,jsonb),
  atum.company_channel_read_v14(uuid,text,uuid,uuid),
  atum.company_channel_read_v16(uuid,text,uuid,uuid),
  atum.company_conversation_read_v15(uuid,text,uuid,uuid),
  atum.company_workspace_list_v18(uuid,text,uuid,uuid,integer,timestamptz,uuid,integer),
  atum.company_channel_room_reset_unknown_create_v18(uuid,uuid,uuid,boolean)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_invite_link_command(uuid,text,uuid,uuid,uuid,jsonb,text),
  atum.company_channel_command(uuid,text,uuid,uuid,jsonb),
  atum.company_channel_read_v14(uuid,text,uuid,uuid),
  atum.company_channel_read_v16(uuid,text,uuid,uuid),
  atum.company_conversation_read_v15(uuid,text,uuid,uuid),
  atum.company_workspace_list_v18(uuid,text,uuid,uuid,integer,timestamptz,uuid,integer),
  atum.company_channel_room_reset_unknown_create_v18(uuid,uuid,uuid,boolean)
  to service_role;

commit;
