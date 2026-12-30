-- 0348: cheap permission-checked company-board revision reads for live clients.
begin;
set local lock_timeout='10s';

do $guard$ begin
  if to_regprocedure('atum.company_board_view(uuid,uuid)') is not null then
    raise exception '0348 apply refused: company_board_view already exists';
  end if;
  if to_regclass('atum_private.company_boards') is null
    or to_regprocedure('atum_private.company_role_v13(uuid,uuid)') is null
  then raise exception '0348 refused: company board authority is required'; end if;
end $guard$;

create function atum.company_board_view(p_actor uuid,p_company uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.company_boards;
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  select * into b from atum_private.company_boards where company=p_company;
  if not found then raise exception 'matrix_not_found'; end if;
  return jsonb_build_object('schemaVersion',1,'companyId',p_company,'boardId',b.id,
    'revision',b.revision,
    'columns',jsonb_build_array('suggested','to_do','in_progress','blocked','done'));
end $$;

revoke all on function atum.company_board_view(uuid,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_board_view(uuid,uuid) to service_role;

commit;
