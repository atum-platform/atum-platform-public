-- Schema rollback for 0391. A `retained` Company AI operation has no 0321
-- equivalent (it is neither committed nor uncertain), so the rollback refuses
-- while one exists rather than relabel provider evidence. Roll the Shell back
-- first: the 0391 Shell calls the retain RPCs this drops.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if exists(select 1 from atum_private.company_ai_session_operations where state='retained') then
    raise exception '0391 rollback refused: a retained Company AI rotation exists';
  end if;
end
$guard$;

drop function atum.company_project_reader_session_retain(uuid,text,uuid,jsonb);
drop function atum.company_channel_manager_session_retain(uuid,text,uuid,jsonb);
drop function atum.company_ai_session_rotate_begin(uuid,text,uuid,jsonb);
drop function atum.company_ai_session_retain(uuid,text,uuid,jsonb);
drop function atum_private.session_retain_input(jsonb);
drop trigger company_project_readers_session_operation_stamp on atum_private.company_project_readers;
drop trigger company_channel_manager_session_operation_stamp on atum_private.company_channel_manager;
drop function atum_private.session_operation_stamp();
alter table atum_private.company_project_readers drop column session_operation_at;
alter table atum_private.company_channel_manager drop column session_operation_at;
alter table atum_private.company_ai_session_operations
  drop constraint company_ai_session_operations_retained_check,
  drop constraint company_ai_session_operations_state_check,
  add constraint company_ai_session_operations_state_check
    check(state in ('pending','committed','uncertain','revoked'));

commit;
