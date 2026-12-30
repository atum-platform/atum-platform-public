begin;
create or replace function atum.company_funding_check_v2(p_reservation uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_funding_reservations;h ledger.holds;
begin
  select * into r from atum_private.company_funding_reservations where id=p_reservation for update;
  if not found or r.scope_kind<>'company_channel' then
    return jsonb_build_object('schemaVersion',2,'error',jsonb_build_object('code','budget_exhausted'));
  end if;
  select * into h from ledger.holds where id=r.hold for share;
  if h.state<>'open' then return atum_private.company_funding_projection_v2(r,'closed');end if;
  if r.revoked_at is not null or not atum_private.company_funding_authority_current(r) then
    update atum_private.company_funding_reservations set revoked_at=coalesce(revoked_at,clock_timestamp()) where id=r.id returning * into r;
    update atum_private.cloud_model_grants set stopped_at=coalesce(stopped_at,clock_timestamp())
      where company_funding_reservation=r.id;
    return atum_private.company_funding_projection_v2(r,'revoked');
  end if;
  return atum_private.company_funding_projection_v2(r,'reserved');
end $$;
create or replace function atum.matrix_store_cloud_model_binding(p_token_digest text,p_controller uuid,p_credential_digest text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare admitted jsonb; result jsonb;
begin
  admitted:=atum.cloud_model_grant_check(p_token_digest,p_controller,p_credential_digest);
  if admitted->>'state' is distinct from 'active' then raise exception 'matrix_denied' using errcode='42501'; end if;
  select jsonb_build_object('owner',g.owner,'assistantId',a.id,'executorId',g.executor,'conversationId',i.room) into result
    from atum_private.cloud_model_grants g join atum.matrix_invocations i on i.fence=g.invocation
    join atum.assistants a on a.principal=g.agent and a.owner_principal=g.owner and a.status='active'
    where g.token_digest=p_token_digest and g.controller=p_controller and g.owner=(admitted->>'owner')::uuid;
  if result is null then raise exception 'matrix_denied' using errcode='42501'; end if;
  return result;
end $$;
drop function atum.cloud_model_grant_check(text,uuid,text);
alter function atum_private.cloud_model_grant_check_pre_0399(text,uuid,text) rename to cloud_model_grant_check;
alter function atum_private.cloud_model_grant_check(text,uuid,text) set schema atum;
grant execute on function atum.cloud_model_grant_check(text,uuid,text) to ledger_service;
notify pgrst, 'reload schema';
commit;
