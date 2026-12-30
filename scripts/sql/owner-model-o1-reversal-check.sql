do $$ begin
 if (select value from public.o1_reversal_rows) is distinct from jsonb_build_object(
 'proposals',(select jsonb_agg(to_jsonb(p) order by id) from atum_private.agent_management_proposals p),
 'actions',(select jsonb_agg(to_jsonb(a) order by request_id) from atum_private.agent_management_actions a),
 'log',(select jsonb_agg(to_jsonb(l) order by id) from atum_private.agent_management_log l),
 'origins',(select jsonb_agg(to_jsonb(o) order by id) from atum_private.agent_management_origins o)) then
  raise exception 'O1 reversal changed retained rows';end if;
 if exists(select 1 from public.o1_pre_0446 b join pg_proc p using(oid) where b.prosrc is distinct from case when p.proname='matrix_agent_create_finish' then
 (select prosrc from pg_proc where oid='atum_private.agent_management_pre_0446_finish(uuid,uuid,text,text,text)'::regprocedure) else p.prosrc end) then
  raise exception 'O1 reversal changed ledger or predecessor functions';end if;
end $$;
