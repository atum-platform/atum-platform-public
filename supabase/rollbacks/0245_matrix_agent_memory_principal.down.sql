-- 0245 rollback: drop the two principal-aware memory functions. They own no
-- state (memory rows live in atum_private.assistant_memory, untouched), so
-- nothing is erased. A repeated rollback is a no-op.
-- Forward rollback: supabase/migrations/0245_matrix_agent_memory_principal.sql.
begin;
drop function if exists atum.matrix_write_agent_memory(uuid,uuid,bigint,boolean,jsonb);
drop function if exists atum.matrix_read_agent_memory(uuid,uuid);
commit;
