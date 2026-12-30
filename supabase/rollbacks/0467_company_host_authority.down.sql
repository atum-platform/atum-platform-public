begin;
set local lock_timeout='10s';
do $$ declare f record;
begin
 if exists(select 1 from atum_private.company_board_evidence_requests where host_agent is not null)
   or exists(select 1 from atum_private.company_project_readers where host_agent is not null)
   or exists(select 1 from atum_private.company_board_evidence_v11_requests where host_agent is not null)
   or exists(select 1 from atum_private.company_project_reader_receipts where host_agent is not null)
   or exists(select 1 from atum_private.company_board_reminder_occurrences where claim_host_agent is not null)
   then raise exception '0467 rollback refused: native domain state occupied; drain/reconcile first';end if;
 for f in select * from atum_private.company_host_migration_functions loop
   if (select md5(prosrc) from pg_proc where oid=to_regprocedure(f.signature)) is distinct from f.body_md5
     then raise exception '0467 rollback successor drift: %',f.signature;end if;
 end loop;
 drop trigger company_host_reader_fence on atum_private.company_project_readers;
 for f in select * from atum_private.company_host_migration_functions where predecessor is not null loop execute f.predecessor;end loop;
 for f in select * from atum_private.company_host_migration_functions where predecessor is null loop execute 'drop function '||f.signature;end loop;
end $$;
alter table atum_private.company_board_evidence_requests drop constraint company_board_evidence_host_actor;
drop index atum_private.company_board_evidence_controller_request;
drop index atum_private.company_board_evidence_host_request;
alter table atum_private.company_board_evidence_requests drop column host_agent,alter column controller set not null,
 add primary key(controller,request);
alter table atum_private.company_board_evidence_v11_requests drop constraint company_board_evidence_v11_host_actor;
drop index atum_private.company_board_evidence_v11_controller_request;
drop index atum_private.company_board_evidence_v11_host_request;
alter table atum_private.company_board_evidence_v11_requests drop column host_agent,alter column controller set not null,
 add primary key(controller,request);
alter table atum_private.company_board_reminder_occurrences drop constraint company_board_reminder_claim_shape,drop column claim_host_agent,
 add constraint company_board_reminder_claim_shape check((claim_controller is null)=(claim_expires_at is null)
   and (claim_controller is null or claim_generation>=1) and (claim_controller is null or claimed_at is not null));
alter table atum_private.company_project_reader_receipts drop constraint company_project_receipt_host_shape,
 drop column host_agent,drop column host_generation,drop column host_binding_revision;
alter table atum_private.company_project_readers drop column host_agent;
drop table atum_private.company_host_migration_functions;
notify pgrst,'reload schema';
commit;
