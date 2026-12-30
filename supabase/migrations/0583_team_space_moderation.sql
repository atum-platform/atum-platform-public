begin;

alter table atum_private.company_channels add column announcement boolean not null default false;
alter table atum_private.company_channel_manager add column moderation_witness_epoch bigint;
create table atum_private.team_space_post_grants (
  company uuid not null,
  channel uuid not null,
  member uuid not null,
  admission_generation bigint not null,
  primary key (company,channel,member),
  foreign key (company,channel,member) references atum_private.company_channel_admissions(company,channel,member) on delete cascade
);
alter table atum_private.team_space_post_grants enable row level security;
revoke all on atum_private.team_space_post_grants from public,anon,authenticated,service_role;

create function atum_private.team_space_can_post(p_actor uuid,p_company uuid,p_channel uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum_private.company_channels c
    join atum_private.company_workspaces w on w.principal=c.company and w.retired_at is null
    join atum_private.company_memberships m on m.company=c.company and m.member=p_actor
      and m.state='active'
    join atum.principals p on p.id=m.member and p.kind='human' and p.state='active'
    join atum_private.company_channel_admissions a on (a.company,a.channel,a.member)=(c.company,c.id,m.member)
      and a.membership_epoch=m.admission_epoch and a.state='active'
    where (c.company,c.id)=(p_company,p_channel) and c.state='active'
      and (not c.announcement or m.role='admin' or w.owner=p_actor or c.created_by=p_actor
        or exists(select 1 from atum_private.team_space_post_grants g
          where (g.company,g.channel,g.member,g.admission_generation)=(a.company,a.channel,a.member,a.generation))))
$$;

create function atum.team_space_channel_moderation(p_actor uuid,p_company uuid,p_channel uuid,p_input jsonb default null)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_channels; actor_role text; rid uuid;
  prior atum_private.company_channel_v14_requests;
  response jsonb; refs text[]; members uuid[]; current_posters uuid[]; inserted integer;
begin
  if p_input is not null then
    if jsonb_typeof(p_input)<>'object' or
      (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
        is distinct from array['announcement','expectedChannelGeneration','postMemberRefs','requestId']::text[]
      or jsonb_typeof(p_input->'announcement') is distinct from 'boolean'
      or jsonb_typeof(p_input->'postMemberRefs') is distinct from 'array'
      or coalesce(p_input->>'expectedChannelGeneration','') !~ '^[1-9][0-9]{0,15}$'
      or coalesce(p_input->>'requestId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      then raise exception 'matrix_invalid'; end if;
    rid:=(p_input->>'requestId')::uuid;
    perform pg_advisory_xact_lock(hashtextextended('channel-v14:'||p_actor::text||':'||rid::text,278));
    perform 1 from atum_private.company_workspaces where principal=p_company and retired_at is null for update;
  end if;
  actor_role:=atum_private.company_role_v13(p_actor,p_company);
  if not atum_private.company_channel_audience(p_actor,p_company,p_channel) then raise exception 'channel_unavailable'; end if;
  select * into strict c from atum_private.company_channels where (company,id)=(p_company,p_channel);
  if p_input is not null then
    if actor_role not in ('admin','owner') and c.created_by<>p_actor then raise exception 'matrix_denied'; end if;
    select * into prior from atum_private.company_channel_v14_requests where request=rid;
    if found then
      if (prior.actor,prior.operation,prior.company,prior.channel,prior.input)
        is distinct from (p_actor,'moderation'::text,p_company,p_channel,p_input) then
        raise exception 'request_conflict' using errcode='PT409';
      end if;
      return prior.result||jsonb_build_object('replayed',true);
    end if;
    if c.state<>'active' then raise exception 'channel_archived'; end if;
    if c.generation<>(p_input->>'expectedChannelGeneration')::bigint then raise exception 'admission_generation_conflict'; end if;
    select coalesce(array_agg(r),'{}') into refs from jsonb_array_elements_text(p_input->'postMemberRefs') r;
    if cardinality(refs)>100 or (not (p_input->>'announcement')::boolean and cardinality(refs)>0) then
      raise exception 'matrix_invalid';
    end if;
    select coalesce(array_agg(r.member order by r.member),'{}') into members
      from atum_private.company_member_refs r join atum.principals h on h.id=r.member and h.kind='human' and h.state='active'
      where r.company=p_company and r.member_ref=any(refs)
        and atum_private.company_channel_audience(r.member,p_company,p_channel);
    if cardinality(members)<>cardinality(refs) then raise exception 'participant_unavailable'; end if;
    select coalesce(array_agg(g.member order by g.member),'{}') into current_posters
      from atum_private.team_space_post_grants g join atum_private.company_channel_admissions a
        on (a.company,a.channel,a.member,a.generation)=(g.company,g.channel,g.member,g.admission_generation)
      where (g.company,g.channel)=(p_company,p_channel) and a.state='active';
    if c.announcement is distinct from (p_input->>'announcement')::boolean or members<>current_posters then
      delete from atum_private.team_space_post_grants where (company,channel)=(p_company,p_channel);
      insert into atum_private.team_space_post_grants
        select a.company,a.channel,a.member,a.generation from atum_private.company_channel_admissions a
        where (a.company,a.channel)=(p_company,p_channel) and a.member=any(members) and a.state='active';
      get diagnostics inserted = row_count;
      if inserted<>cardinality(members) then raise exception 'participant_unavailable'; end if;
      -- The native work queue and stale-plan fence use channel generation.
      update atum_private.company_channels set announcement=(p_input->>'announcement')::boolean,
        generation=generation+1
        where (company,id)=(p_company,p_channel) returning * into c;
    end if;
  end if;
  response:=jsonb_build_object('schemaVersion',1,'channelId',c.id,'channelGeneration',c.generation,
    'announcement',c.announcement,'canManage',actor_role in ('owner','admin') or c.created_by=p_actor,
    'canPost',atum_private.team_space_can_post(p_actor,p_company,p_channel),'replayed',false);
  if (response->>'canManage')::boolean then
    response:=response||jsonb_build_object('postMemberRefs',coalesce((select jsonb_agg(r.member_ref order by r.member_ref)
      from atum_private.team_space_post_grants g join atum_private.company_member_refs r
        on (r.company,r.member)=(g.company,g.member)
      where (g.company,g.channel)=(p_company,p_channel) and g.admission_generation=
        atum_private.company_file_reader_fence_v12(g.member,p_company,'channel',p_channel)),'[]'::jsonb));
  end if;
  if p_input is not null then
    insert into atum_private.company_channel_v14_requests(actor,request,operation,company,channel,input,result)
      values(p_actor,rid,'moderation',p_company,p_channel,p_input,response);
  end if;
  return response;
end $$;

create function atum.team_space_moderation_ready() returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum_private.company_channel_manager
    where singleton and assignment_state='active' and assignment_epoch=moderation_witness_epoch)
$$;

create function atum.company_room_target_plan_v15(p_controller uuid,p_digest text,p_company uuid,p_target jsonb,p_epoch bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare plan jsonb; announce boolean; posters jsonb:='[]';
begin
  plan:=atum.company_room_target_plan_v14(p_controller,p_digest,p_company,p_target,p_epoch);
  if p_target->>'kind'='channel' then
    select announcement into announce from atum_private.company_channels where company=p_company and id=(p_target->>'channelId')::uuid;
    if announce then
      select coalesce(jsonb_agg(d->>'userId' order by d->>'userId'),'[]') into posters
      from jsonb_array_elements(plan->'desiredRecipients') d
      where atum_private.team_space_can_post((d->>'principal')::uuid,p_company,(p_target->>'channelId')::uuid);
    end if;
  end if;
  return jsonb_set(plan,'{schemaVersion}','6')||jsonb_build_object(
    'announcement',coalesce(announce,false),'postingUserIds',posters);
end $$;

create function atum.company_room_target_reconciled_v15(p_controller uuid,p_digest text,p_company uuid,p_target jsonb,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare plan jsonb; receipt jsonb;
begin
  if p_input->>'schemaVersion' is distinct from '6' then raise exception 'stale_plan' using errcode='PT409'; end if;
  plan:=atum.company_room_target_plan_v15(p_controller,p_digest,p_company,p_target,
    (p_input#>>'{fence,assignmentEpoch}')::bigint);
  if plan->'announcement' is distinct from p_input->'announcement'
    or plan->'postingUserIds' is distinct from p_input->'postingUserIds'
    then raise exception 'stale_plan' using errcode='PT409'; end if;
  receipt:=atum.company_room_target_reconciled_v14(p_controller,p_digest,p_company,p_target,
    jsonb_set(p_input-'announcement'-'postingUserIds','{schemaVersion}','5'));
  if p_target->>'kind'='channel' and receipt->>'state'='complete' then
    update atum_private.company_channel_manager set moderation_witness_epoch=assignment_epoch
      where singleton and controller=p_controller and assignment_epoch=(p_input#>>'{fence,assignmentEpoch}')::bigint
        and moderation_witness_epoch is distinct from assignment_epoch;
  end if;
  return jsonb_set(receipt,'{schemaVersion}','6');
end $$;

revoke all on function atum_private.team_space_can_post(uuid,uuid,uuid),
  atum.team_space_channel_moderation(uuid,uuid,uuid,jsonb),atum.team_space_moderation_ready(),
  atum.company_room_target_plan_v15(uuid,text,uuid,jsonb,bigint),
  atum.company_room_target_reconciled_v15(uuid,text,uuid,jsonb,jsonb) from public,anon,authenticated,service_role;
grant execute on function atum.team_space_channel_moderation(uuid,uuid,uuid,jsonb),atum.team_space_moderation_ready(),
  atum.company_room_target_plan_v15(uuid,text,uuid,jsonb,bigint),
  atum.company_room_target_reconciled_v15(uuid,text,uuid,jsonb,jsonb) to service_role;
commit;
