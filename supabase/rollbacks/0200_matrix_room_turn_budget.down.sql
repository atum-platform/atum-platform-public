-- Owner-window rollback only, after group admission/default are quiesced.
-- Existing invocation/hold/history rows survive; only added metadata is removed.
begin;
create or replace function atum.matrix_invocation(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if atum_private.matrix_answering_fenced(atum_private.matrix_answering_executor_agent(p_owner,p_input->>'executorId')) then
    raise exception 'matrix_denied' using detail='cloud_answering';
  end if;
  return atum_private.matrix_invocation_selected(p_owner,p_input,false);
end $$;
drop trigger matrix_group_dispatch_cap on atum.matrix_invocations;
drop trigger matrix_group_claim_cap on atum.matrix_invocations;
drop function atum_private.matrix_group_claim_cap();
drop function atum.matrix_group_budget_capabilities(uuid);
drop function atum_private.matrix_group_invocation(uuid,jsonb);
drop table atum_private.matrix_group_room_policies;
drop index atum.matrix_invocations_room_day;
drop index atum.matrix_invocations_group_origin;
drop index atum.matrix_invocations_group_budget_day;
alter table atum.matrix_invocations drop constraint matrix_invocation_group_shape,
  drop column group_budget_day,drop column group_mode,drop column group_origin,drop column group_depth,drop column group_parent;
commit;
