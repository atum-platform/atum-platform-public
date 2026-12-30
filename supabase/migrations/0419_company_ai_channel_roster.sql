-- Versioned, task-bound roster. Existing context and membership contracts are unchanged.
begin;
create function atum.company_ai_channel_roster_v1(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare ctx jsonb;c uuid;ch uuid;members jsonb;
begin
  -- Reuse the complete executor/lease/run/requester/channel authority chain.
  ctx:=atum.company_ai_context(p_controller,p_credential_digest,p_executor,p_input);
  c:=(ctx#>>'{scope,companyId}')::uuid; ch:=(ctx#>>'{scope,channelId}')::uuid;
  with humans as (
    select m.member principal,hu.matrix_user user_id,atum_private.company_member_handle(m.member) handle,
      'human'::text kind,case when w.owner=m.member then 'owner' else m.role end role
    from unnest(atum_private.company_channel_expected_members(c,ch)) e(member)
    join atum_private.company_memberships m on m.company=c and m.member=e.member
    join atum_private.company_workspaces w on w.principal=c
    join atum.principal_identities i on i.principal=m.member and i.issuer=w.issuer
    join atum_private.human_matrix_users hu on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
  ), services as (
    select o.principal,o.user_id,atum_private.company_member_handle(o.principal) handle,
      'assistant'::text kind,o.kind role
    from atum_private.company_ai_service_observations o
    join atum.principals p on p.id=o.principal and p.state='active'
    where o.company=c and o.channel=ch and o.membership='join'
      and ((o.kind='company_cos' and exists(select 1 from atum_private.company_ai_agents ai
        join atum_private.company_ai_channel_memberships cm on cm.company=ai.company and cm.agent=ai.agent
        where ai.company=c and ai.agent=o.principal and ai.enabled and cm.channel=ch and cm.desired
          and cm.assignment_epoch=ai.assignment_epoch))
        or (o.kind='project_reader' and exists(select 1 from atum_private.company_project_reader_memberships rm
          join atum_private.company_project_readers pr on pr.executor=rm.reader
          join atum_private.company_project_sources ps on ps.id=rm.source and ps.company=rm.company and ps.project=rm.project
          where rm.company=c and rm.channel=ch and pr.principal=o.principal and rm.desired and ps.state='active')))
      and exists(select 1 from atum_private.company_channel_rooms r
        where r.company=c and r.channel=ch and r.room=o.room)
  ), roster as (select * from humans union all select * from services)
  select coalesce(jsonb_agg(jsonb_build_object('userId',user_id,'handle',handle,'kind',kind,'role',role)
    order by user_id),'[]'::jsonb) into members from roster;
  return jsonb_build_object('schemaVersion',1,'companyId',c,'channelId',ch,'members',members);
end $$;
revoke all on function atum.company_ai_channel_roster_v1(uuid,text,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service;
grant execute on function atum.company_ai_channel_roster_v1(uuid,text,uuid,jsonb) to service_role;
commit;
