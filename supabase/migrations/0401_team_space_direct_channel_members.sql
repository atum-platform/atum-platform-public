-- Additive command profile; active admissions use the creator's existing Matrix path.
begin;
set local lock_timeout = '5s';
create table atum_private.company_channel_v15_requests (
  like atum_private.company_channel_v14_requests including all
);
alter table atum_private.company_channel_v15_requests enable row level security;
revoke all on atum_private.company_channel_v15_requests from public,anon,authenticated,service_role;

create function atum.company_channel_command_v15(p_actor uuid,p_company uuid,p_channel uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  v_request uuid; v_operation text; v_role text; v_ref text; v_member uuid;
  v_channel uuid:=p_channel; v_refs jsonb; v_prior atum_private.company_channel_v15_requests;
  c atum_private.company_channels; a atum_private.company_channel_admissions; v_result jsonb;
begin
  if p_actor is null or p_company is null or p_input is null or jsonb_typeof(p_input)<>'object'
    or coalesce(p_input->>'requestId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid; v_operation:=p_input->>'operation';
  if v_operation='create' then
    if p_channel is not null or not p_input ?& array['requestId','operation','displayName','visibility','initialMemberRefs']
      or p_input - array['requestId','operation','displayName','visibility','topic','purpose','initialMemberRefs'] <> '{}'::jsonb
      or coalesce(p_input->>'visibility','') not in ('public','private')
      or jsonb_typeof(p_input->'displayName') is distinct from 'string'
      or length(p_input->>'displayName') not between 1 and 80
      or p_input->>'displayName'<>btrim(p_input->>'displayName') or p_input->>'displayName'~'[[:cntrl:]]'
      or p_input ? 'topic' and (jsonb_typeof(p_input->'topic')<>'string' or length(p_input->>'topic')>250)
      or p_input ? 'purpose' and (jsonb_typeof(p_input->'purpose')<>'string' or length(p_input->>'purpose')>500)
      then raise exception 'matrix_invalid'; end if;
    v_refs:=p_input->'initialMemberRefs';
  elsif v_operation='add' then
    if p_channel is null or not p_input ?& array['requestId','operation','memberRef','expectedChannelGeneration']
      or (select count(*) from jsonb_object_keys(p_input))<>4
      or jsonb_typeof(p_input->'memberRef') is distinct from 'string'
      or jsonb_typeof(p_input->'expectedChannelGeneration') is distinct from 'number'
      or p_input->>'expectedChannelGeneration' !~ '^[1-9][0-9]*$'
      then raise exception 'matrix_invalid'; end if;
    v_refs:=jsonb_build_array(p_input->'memberRef');
  else raise exception 'matrix_invalid'; end if;
  if jsonb_typeof(v_refs) is distinct from 'array' then raise exception 'matrix_invalid'; end if;
  if jsonb_array_length(v_refs)>100 or exists(select 1 from jsonb_array_elements(v_refs) x
      where jsonb_typeof(x)<>'string' or x#>>'{}' !~ '^[A-Za-z0-9_-]{43}$')
    or (select count(distinct x) from jsonb_array_elements(v_refs) x)<>jsonb_array_length(v_refs)
    then raise exception 'matrix_invalid'; end if;

  -- Same company lock and role check as v14: membership changes and offboarding
  -- cannot race an admission. Keep the original nullable route channel for replay.
  perform 1 from atum_private.company_workspaces where principal=p_company and retired_at is null for update;
  if not found then raise exception 'matrix_denied'; end if;
  v_role:=atum_private.company_role_v13(p_actor,p_company);
  select * into v_prior from atum_private.company_channel_v15_requests where request=v_request;
  if found then
    if (v_prior.actor,v_prior.company,v_prior.channel,v_prior.input) is distinct from
      (p_actor,p_company,p_channel,p_input) then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    v_channel:=(v_prior.result->>'channelId')::uuid;
    if not atum_private.company_channel_audience(p_actor,p_company,v_channel) then raise exception 'channel_unavailable'; end if;
    return jsonb_set(v_prior.result,'{replayed}','true'::jsonb);
  end if;

  if v_operation='create' then
    if (select channel_creation_policy from atum_private.company_workspaces where principal=p_company)='admins_only'
      and v_role not in ('owner','admin') then raise exception 'channel_creation_restricted'; end if;
    if p_input->>'visibility'='public' and exists(select 1 from atum_private.company_channels
        where company=p_company and visibility='public' and display_name=p_input->>'displayName')
      then raise exception 'channel_name_conflict' using errcode='PT409'; end if;
    insert into atum_private.company_channels(company,display_name,visibility,topic,purpose,created_by)
      values(p_company,p_input->>'displayName',p_input->>'visibility',coalesce(p_input->>'topic',''),
        coalesce(p_input->>'purpose',''),p_actor) returning id into v_channel;
    perform atum_private.company_channel_admit(p_company,v_channel,p_actor,'active');
  else
    select * into c from atum_private.company_channels where company=p_company and id=v_channel for update;
    if not found then raise exception 'channel_unavailable'; end if;
    if not atum_private.company_channel_audience(p_actor,p_company,v_channel) then raise exception 'channel_unavailable'; end if;
    if c.created_by<>p_actor and v_role not in ('owner','admin') then raise exception 'matrix_denied'; end if;
    if c.state='archived' then raise exception 'channel_archived' using errcode='PT409'; end if;
    if c.generation<>(p_input->>'expectedChannelGeneration')::bigint
      then raise exception 'admission_generation_conflict' using errcode='PT409'; end if;
  end if;
  for v_ref in select jsonb_array_elements_text(v_refs) loop
    select mr.member into v_member from atum_private.company_member_refs mr
      join atum_private.company_memberships m on m.company=mr.company and m.member=mr.member and m.state='active'
      where mr.company=p_company and mr.member_ref=v_ref;
    if not found then raise exception 'channel_unavailable'; end if;
    select * into a from atum_private.company_channel_admissions
      where company=p_company and channel=v_channel and member=v_member for update;
    -- Never reverse an unfinished leave/removal; the existing reconciler must
    -- witness the ban before a new incarnation can enter.
    if found and a.state='revoking' then raise exception 'admission_generation_conflict' using errcode='PT409'; end if;
    if not found or a.state<>'active' then
      update atum_private.company_channel_invitations set state='cancelled',completed_at=clock_timestamp()
        where company=p_company and channel=v_channel and member=v_member and state='pending';
      perform atum_private.company_channel_admit(p_company,v_channel,v_member,'active');
    end if;
  end loop;
  if v_operation='add' then
    update atum_private.company_channels set generation=generation+1 where company=p_company and id=v_channel;
  end if;
  select jsonb_build_object('schemaVersion',6,'operation',v_operation,'channelId',v_channel,
    'authorityGeneration',(select generation from atum_private.company_workspaces where principal=p_company),
    'channelGeneration',(select generation from atum_private.company_channels where company=p_company and id=v_channel),
    'admissions',coalesce(jsonb_agg(jsonb_build_object('memberRef',mr.member_ref,'state',ca.state,
      'admissionEpoch',ca.membership_epoch,'admissionGeneration',ca.generation) order by mr.member_ref),'[]'::jsonb),
    'replayed',false) into v_result
    from atum_private.company_channel_admissions ca join atum_private.company_member_refs mr
      on mr.company=ca.company and mr.member=ca.member
    where ca.company=p_company and ca.channel=v_channel
      and (v_refs ? mr.member_ref or v_operation='create' and ca.member=p_actor);
  insert into atum_private.company_channel_v15_requests(actor,request,operation,company,channel,input,result)
    values(p_actor,v_request,v_operation,p_company,p_channel,p_input,v_result);
  return v_result;
end $$;
revoke all on function atum.company_channel_command_v15(uuid,uuid,uuid,jsonb) from public,anon,authenticated,service_role;
grant execute on function atum.company_channel_command_v15(uuid,uuid,uuid,jsonb) to service_role;
commit;
