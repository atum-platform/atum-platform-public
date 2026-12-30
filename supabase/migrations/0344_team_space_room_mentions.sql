-- 0344: Team Space role-gated Matrix room mentions.
-- Contract: atum.company-channel-rooms/1.4. No user-facing role is trusted from a client.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regprocedure('atum.company_room_target_plan_v14(uuid,text,uuid,jsonb,bigint)') is not null
    or to_regprocedure('atum.company_room_target_reconciled_v14(uuid,text,uuid,jsonb,jsonb)') is not null then
    raise exception '0344 apply refused: already applied or partial state';
  end if;
  if to_regprocedure('atum.company_room_target_plan_v13(uuid,text,uuid,jsonb,bigint)') is null
    or to_regprocedure('atum.company_room_target_reconciled_v13(uuid,text,uuid,jsonb,jsonb)') is null then
    raise exception '0344 refused: apply 0317 first';
  end if;
end $guard$;

create function atum.company_room_target_plan_v14(
  p_controller uuid,p_digest text,p_company uuid,p_target jsonb,p_epoch bigint
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_plan jsonb;v_users jsonb;
begin
  v_plan:=atum.company_room_target_plan_v13(p_controller,p_digest,p_company,p_target,p_epoch);
  if p_target->>'kind'='channel' then
    select coalesce(jsonb_agg(d->>'userId' order by d->>'userId'),'[]'::jsonb) into v_users
      from jsonb_array_elements(v_plan->'desiredRecipients') d
      join atum_private.company_memberships m
        on m.company=p_company and m.member=(d->>'principal')::uuid and m.state='active'
      join atum_private.company_channels c
        on c.company=p_company and c.id=(p_target->>'channelId')::uuid
      where m.role='admin' or m.member=c.created_by;
  else
    v_users:='[]'::jsonb;
  end if;
  return jsonb_set(jsonb_set(v_plan,'{schemaVersion}','5'::jsonb),'{roomMentionUserIds}',v_users);
end $$;

create function atum.company_room_target_reconciled_v14(
  p_controller uuid,p_digest text,p_company uuid,p_target jsonb,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_plan jsonb;v_base jsonb;v_result jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select count(*) from jsonb_object_keys(p_input))<>12
    or not p_input ?& array['schemaVersion','companyId','target','planGeneration','invitedMemberRefs',
      'bannedMemberRefs','witnessedPossibleGrantUserIds','metadataRevision','avatarRevision',
      'roomMentionUserIds','policyWitness','fence']
    or p_input->>'schemaVersion'<>'5'
    or jsonb_typeof(p_input->'roomMentionUserIds')<>'array'
    or jsonb_array_length(p_input->'roomMentionUserIds')>100
    or exists(select 1 from jsonb_array_elements(p_input->'roomMentionUserIds') e
      where jsonb_typeof(e)<>'string' or e#>>'{}'!~'^@[^[:space:]:]+:[^[:space:]]+$')
    or (select count(*) from jsonb_array_elements(p_input->'roomMentionUserIds'))<>
      (select count(distinct e#>>'{}') from jsonb_array_elements(p_input->'roomMentionUserIds') e)
    or exists(select 1 from (
      select e#>>'{}' value,lag(e#>>'{}') over(order by ordinality) previous
      from jsonb_array_elements(p_input->'roomMentionUserIds') with ordinality as q(e,ordinality)
    ) ordered where previous is not null and value<=previous)
    then raise exception 'stale_plan' using errcode='PT409'; end if;

  v_plan:=atum.company_room_target_plan_v14(p_controller,p_digest,p_company,p_target,
    (p_input#>>'{fence,assignmentEpoch}')::bigint);
  if p_input->'roomMentionUserIds' is distinct from v_plan->'roomMentionUserIds'
    then raise exception 'stale_plan' using errcode='PT409'; end if;

  v_base:=jsonb_set(p_input-'roomMentionUserIds','{schemaVersion}','4'::jsonb);
  v_result:=atum.company_room_target_reconciled_v13(p_controller,p_digest,p_company,p_target,v_base);
  return jsonb_set(v_result,'{schemaVersion}','5'::jsonb);
end $$;

revoke all on function
  atum.company_room_target_plan_v14(uuid,text,uuid,jsonb,bigint),
  atum.company_room_target_reconciled_v14(uuid,text,uuid,jsonb,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function
  atum.company_room_target_plan_v14(uuid,text,uuid,jsonb,bigint),
  atum.company_room_target_reconciled_v14(uuid,text,uuid,jsonb,jsonb)
  to service_role;

comment on function atum.company_room_target_plan_v14(uuid,text,uuid,jsonb,bigint) is
  '0344 company-channel-rooms/1.4 exact company-admin/channel-owner Matrix room mention power set';

commit;
