-- 0441 rollback: restore 0333's assignments body (without ownerLanguage) and the exact Apple account-erasure wrapper (without
-- the language row), then drop the erase and report functions and the owner-keyed table. The stored language is a
-- derived projection of the owner's own app setting, not referential state: dropping the table is the complete
-- reversal, and the controller ignores an absent field and keeps its configured default. A repeated rollback is a
-- no-op. Forward migration: supabase/migrations/0441_owner_language.sql.
begin;

create or replace function atum_private.operator_erase_account_provider_location_state(p_owner uuid)
returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
      begin
        -- Keep the wrapped eraser's own error for an absent principal.
        if p_owner is null then raise exception 'matrix_invalid'; end if;
        perform atum_private.apple_tombstone_account(p_owner);
        return atum_private.operator_erase_account_provider_location_state_pre_apple(p_owner);
      end $$;

revoke all on function atum_private.operator_erase_account_provider_location_state(uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create or replace function atum.cloud_controller_assignments(
  p_controller uuid,p_credential_digest text,p_after bigint default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;
begin
  if p_after is not null and p_after<0 then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied'; end if;
  select coalesce(jsonb_agg(item order by change_id),'[]'::jsonb) into result from (
    select e.change_id,jsonb_strip_nulls(jsonb_build_object(
      'changeId',e.change_id,'executorId',e.executor,'enrollmentId',e.id,
      'kind',e.kind,'ownerPrincipal',e.owner,'_ownerIssuer',coalesce(b.issuer,m.issuer),
      '_ownerMasUser',coalesce(b.subject,oi.subject),'agentPrincipal',e.agent,
      'agentUserId',m.matrix_user,'deviceId',x.device,'enrollmentState',e.state,
      'trust',e.trust,'disclosureVersion',e.disclosure_version,
      'ownerDevice',e.owner_device,'conversationBootstrap',
        case when lifecycle.request is not null and lifecycle.room_id is null then true end,
      'ownerTimeZone',(select z.zone from atum_private.owner_time_zones z where z.owner=e.owner),
      'ownerLocation',(select case when l.enabled and coalesce(l.city,l.region,l.country) is not null
          then jsonb_strip_nulls(jsonb_build_object('city',l.city,'region',l.region,'country',l.country))
        end from atum_private.owner_locations l where l.owner=e.owner),
      'handoffUntil',case when e.handoff_until is null then null
        else floor(extract(epoch from e.handoff_until)*1000) end)) item
    from atum_private.cloud_enrollments e join atum.matrix_executors x on x.id=e.executor
      left join atum.matrix_agents m on m.principal=e.agent and m.owner=e.owner
      left join atum_private.cloud_owner_reader_bindings b on b.enrollment=e.id
      left join atum.principal_identities oi on oi.principal=e.owner and oi.issuer=m.issuer
      left join atum_private.mobile_agent_lifecycle_requests lifecycle on lifecycle.enrollment=e.id
    where e.controller=p_controller and (p_after is null or e.change_id>p_after)
      and (e.state<>'revoked' or e.updated_at>clock_timestamp()-interval '24 hours')
    order by e.change_id limit 100
  ) rows;
  return jsonb_build_object('assignments',result,
    'cursor','c'||coalesce((result->-1->>'changeId')::bigint,p_after,0),'pollAfterMs',5000);
end $$;

revoke all on function atum.cloud_controller_assignments(uuid,text,bigint)
  from public,anon,authenticated;
grant execute on function atum.cloud_controller_assignments(uuid,text,bigint) to service_role;

drop function if exists atum.owner_language_erase(uuid);
drop function if exists atum.owner_language_report(uuid,text,text);
drop table if exists atum_private.owner_languages;

commit;
