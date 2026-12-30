-- Disable the T1 controller surface without deleting a room, session, sealed
-- custody record, removal witness, or immutable room binding. Those records are
-- needed to reconcile uncertain provider effects before a later repair.
begin;

revoke execute on function atum.company_channel_manager_assign(uuid,text,text,text,text),
  atum.company_channel_manager_assignment(uuid,text),
  atum.company_channel_manager_controller(uuid,text,uuid,jsonb),
  atum.company_channel_work(uuid,text,bigint,uuid,uuid),
  atum.company_channel_room_controller(uuid,text,uuid,uuid,jsonb),
  atum.company_member_removal_complete(uuid,text,uuid,uuid)
  from service_role;

-- Restore the T0 projection so a retained external room effect is not exposed
-- as ready while the T1 controller route is disabled.
create or replace function atum_private.company_channel_projection(
  p_actor uuid,p_company uuid,p_channel uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_channels; authority_generation bigint;
begin
  perform atum_private.company_role(p_actor,p_company);
  select * into c from atum_private.company_channels
    where company=p_company and id=p_channel;
  if not found then raise exception 'matrix_not_found'; end if;
  select generation into authority_generation
    from atum_private.company_workspaces where principal=p_company;
  return jsonb_build_object(
    'schemaVersion',1,
    'channel',jsonb_build_object(
      'id',c.id,'companyId',c.company,'displayName',c.display_name,
      'visibility',c.visibility,'state',c.state,'projectId',c.project,
      'authorityGeneration',authority_generation,'channelGeneration',c.generation
    ),
    'memberPrincipals',coalesce((
      select jsonb_agg(m.member order by m.member)
      from atum_private.company_memberships m
      join atum.principals p on p.id=m.member
      where m.company=p_company and m.state='active'
        and p.kind='human' and p.state='active'
    ),'[]'::jsonb),
    'room',jsonb_build_object('state','not_provisioned','roomId',null)
  );
end $$;
revoke all on function atum_private.company_channel_projection(uuid,uuid,uuid)
  from public,anon,authenticated,service_role;

commit;
