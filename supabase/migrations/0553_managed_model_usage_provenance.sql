-- Add stored route provenance to the existing read-only projections. Keep
-- their ACLs, ownership checks, alias/amount fields and ordering intact.
begin;

do $migration$
declare
  definition text;
  rewritten text;
begin
  select pg_get_functiondef('atum.owner_managed_usage_history(integer)'::regprocedure) into definition;
  rewritten := replace(replace(definition,
    $old$'display_name', turn.display_name,$old$,
    $new$'display_name', turn.display_name, 'provider_model', turn.provider_model,$new$),
    $old$reservations.access_alias, aliases.display_name, reservations.status$old$,
    $new$reservations.access_alias, aliases.display_name, reservations.provider_model, reservations.status$new$);
  if rewritten = definition or rewritten not like '%reservations.provider_model, reservations.status%'
    or rewritten not like '%turn.provider_model,%' then
    raise exception '0553: unexpected owner usage history body';
  end if;
  execute rewritten;

  select pg_get_functiondef('atum.admin_user_detail(uuid,integer,timestamptz,text)'::regprocedure) into definition;
  rewritten := replace(definition,
    $old$'model', s.model, 'outcome', s.outcome$old$,
    $new$'model', s.model, 'provider_model', case when s.kind = 'turn' then (
      select pin.candidate->>'modelId'
      from atum.matrix_invocations i
      join atum_private.execution_model_pins pin on pin.task_id = i.task_id
      where i.owner = p_principal and i.fence = substring(s.key from 6)::uuid
    ) end, 'outcome', s.outcome$new$);
  if rewritten = definition then
    raise exception '0553: unexpected admin user detail body';
  end if;
  execute rewritten;

  -- The two live routes retain their existing ceiling behavior. New shelf
  -- routes need room for their full admitted hold, including cache writes.
  select pg_get_functiondef('atum_private.matrix_model_eligibility(uuid,uuid,text,text)'::regprocedure) into definition;
  rewritten := replace(definition,
    $old$  select * into enrollment from atum_private.cloud_enrollments$old$,
    $new$  if c.alias not in ('nguyet-thuc','nhat-thuc')
    and c.max_turn_micro_protons > dispatch.model_ceiling_micro_protons then return 'cost_limit'; end if;
  select * into enrollment from atum_private.cloud_enrollments$new$);
  if rewritten = definition then
    raise exception '0553: unexpected model eligibility body';
  end if;
  execute rewritten;
end
$migration$;

commit;
