begin;
set local lock_timeout='5s';
drop function atum.agent_runtime_native_work_enrollments(text);
commit;
