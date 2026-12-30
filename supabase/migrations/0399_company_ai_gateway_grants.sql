-- 0399: Company grants are a separate authority from personal Store assistants.
-- 0396 and 0398 are independently reserved; no dependency on either or held roles.
begin;
create or replace function atum.company_funding_check_v2(p_reservation uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_funding_reservations;h ledger.holds;
begin
  select * into r from atum_private.company_funding_reservations where id=p_reservation for update;
  if not found or r.scope_kind not in ('company_channel','company_private_cos') then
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

-- Keep the checked company envelope, but name the admission used by model reserve/charge.
-- Dispatch/budget/receipt APIs keep their company-funding reservation identity.
alter function atum.cloud_model_grant_check(text,uuid,text) set schema atum_private;
alter function atum_private.cloud_model_grant_check(text,uuid,text) rename to cloud_model_grant_check_pre_0399;
revoke all on function atum_private.cloud_model_grant_check_pre_0399(text,uuid,text)
  from public,anon,authenticated,service_role,ledger_service;
create function atum.cloud_model_grant_check(p_token_digest text,p_controller uuid,p_credential_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare admitted jsonb; admission uuid;
begin
  admitted:=atum_private.cloud_model_grant_check_pre_0399(p_token_digest,p_controller,p_credential_digest);
  if admitted->>'state'='active' and admitted->>'funding'='company_wallet' then
    select g.reservation into admission from atum_private.cloud_model_grants g
      join atum_private.company_funding_reservations f on f.id=g.company_funding_reservation
        and f.cloud_admission_reservation=g.reservation and f.task=g.company_task
      join atum.cloud_admission_reservations a on a.id=g.reservation
        and a.company_funding_reservation=f.id and a.company_task=g.company_task
      where g.token_digest=p_token_digest and g.controller=p_controller
        and f.id=(admitted->>'reservationId')::uuid and a.funding='company_wallet';
    if admission is null then return jsonb_build_object('state','revoked');end if;
    admitted:=jsonb_set(admitted,'{reservationId}',to_jsonb(admission));
  end if;
  return admitted;
end $$;
revoke all on function atum.cloud_model_grant_check(text,uuid,text) from public,anon,authenticated,service_role;
grant execute on function atum.cloud_model_grant_check(text,uuid,text) to ledger_service;

create or replace function atum.matrix_store_cloud_model_binding(p_token_digest text,p_controller uuid,p_credential_digest text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare admitted jsonb; result jsonb;
begin
  begin
    admitted:=atum.cloud_model_grant_check(p_token_digest,p_controller,p_credential_digest);
  exception when sqlstate 'P0001' then
    if sqlerrm='matrix_denied' then raise exception 'matrix_denied' using errcode='42501';end if;
    raise;
  end;
  if admitted->>'state' is distinct from 'active' then raise exception 'matrix_denied' using errcode='42501'; end if;
  -- Company identities have no personal Store entitlement or assistants row.
  -- This branch is earned by the live SQL check, never a client funding selector.
  if admitted->>'funding'='company_wallet' and admitted->>'grantProfile' in
      ('atum.company-ai/1','atum.company-private-cos/1') then
    return jsonb_build_object('kind','company_wallet');
  end if;
  select jsonb_build_object('owner',g.owner,'assistantId',a.id,'executorId',g.executor,'conversationId',i.room) into result
    from atum_private.cloud_model_grants g join atum.matrix_invocations i on i.fence=g.invocation
    join atum.assistants a on a.principal=g.agent and a.owner_principal=g.owner and a.status='active'
    where g.token_digest=p_token_digest and g.controller=p_controller and g.owner=(admitted->>'owner')::uuid;
  if result is null then raise exception 'matrix_denied' using errcode='42501'; end if;
  return result;
end $$;
notify pgrst, 'reload schema';
commit;
