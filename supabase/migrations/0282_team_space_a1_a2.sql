-- 0282: Team Space A1 joinable browse and A2 caller invitation directory.
-- Frozen contract: atum.company-workspace/1.6.
begin;
set local lock_timeout='10s';

do $guard$ begin
  if to_regprocedure('atum.company_channel_read_v16(uuid,text,uuid,uuid)') is not null
    or to_regprocedure('atum.company_invitation_self_read_v16(uuid)') is not null then
    raise exception '0282 apply refused: already applied or partial state';
  end if;
  if to_regprocedure('atum.company_channel_read_v14(uuid,text,uuid,uuid)') is null
    or to_regprocedure('atum_private.company_invitation_expire(uuid,uuid)') is null then
    raise exception '0282 refused: apply Team Space migrations 0277 and 0278 first';
  end if;
end $guard$;

-- Wire 1.6 gets a new projection instead of widening the closed 1.4/1.5
-- schema-version-5 response. The actor must still be an active company member;
-- browse grants metadata only and does not alter channel admission.
create function atum.company_channel_read_v16(
  p_actor uuid,p_operation text,p_company uuid,p_channel uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_channels jsonb;
begin
  if p_actor is null or p_company is null or p_operation<>'browse' or p_channel is not null
    then raise exception 'matrix_invalid'; end if;
  perform atum_private.company_role_v13(p_actor,p_company);
  select coalesce(jsonb_agg(jsonb_build_object(
      'id',ch.id,'companyId',ch.company,'displayName',ch.display_name,
      'visibility','public','topic',ch.topic,'purpose',ch.purpose,'state',ch.state,
      'memberCount',(select count(*) from atum_private.company_channel_admissions a
        join atum_private.company_memberships m on m.company=a.company and m.member=a.member
          and m.admission_epoch=a.membership_epoch and m.state='active'
        where a.company=ch.company and a.channel=ch.id and a.state='active'),
      'joined',atum_private.company_channel_audience(p_actor,ch.company,ch.id),
      'channelGeneration',ch.generation)
      ||case when ch.system_key is null then '{}'::jsonb
        else jsonb_build_object('systemKey','default') end order by ch.id),'[]'::jsonb)
    into v_channels from atum_private.company_channels ch
    where ch.company=p_company and ch.visibility='public';
  return jsonb_build_object('schemaVersion',7,'channels',v_channels);
end $$;

-- The not-yet-admitted caller cannot know a company ID in advance. Resolve all
-- their pending attempts from the authenticated actor, expire them through the
-- existing lifecycle, and project no target/inviter/roster data.
create function atum.company_invitation_self_read_v16(p_actor uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_company uuid; v_invitations jsonb;
begin
  if p_actor is null then raise exception 'matrix_invalid'; end if;
  for v_company in
    select distinct i.company from atum_private.company_invitation_attempts i
      where i.target=p_actor and i.state='pending'
  loop
    perform atum_private.company_invitation_expire(v_company,null);
  end loop;
  select coalesce(jsonb_agg(jsonb_build_object(
      'id',i.id,'companyId',i.company,'companyDisplayName',w.display_name,
      'role',i.role,'expiresAt',extract(epoch from i.expires_at)::bigint)
      order by i.created_at desc,i.id),'[]'::jsonb)
    into v_invitations
    from atum_private.company_invitation_attempts i
    join atum_private.company_workspaces w on w.principal=i.company and w.retired_at is null
    where i.target=p_actor and i.state='pending' and i.expires_at>clock_timestamp();
  return jsonb_build_object('schemaVersion',7,'invitations',v_invitations);
end $$;

revoke all on function atum.company_channel_read_v16(uuid,text,uuid,uuid),
  atum.company_invitation_self_read_v16(uuid)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_channel_read_v16(uuid,text,uuid,uuid),
  atum.company_invitation_self_read_v16(uuid) to service_role;

commit;
