begin;

do $rollback$
declare
  definition text;
  rewritten text;
begin
  select pg_get_functiondef('atum.owner_managed_usage_history(integer)'::regprocedure) into definition;
  rewritten := replace(replace(definition,
    $old$'display_name', turn.display_name, 'provider_model', turn.provider_model,$old$,
    $new$'display_name', turn.display_name,$new$),
    $old$reservations.access_alias, aliases.display_name, reservations.provider_model, reservations.status$old$,
    $new$reservations.access_alias, aliases.display_name, reservations.status$new$);
  if rewritten = definition or rewritten like '%provider_model%' then
    raise exception '0553 rollback: unexpected owner usage history body';
  end if;
  execute rewritten;

  select pg_get_functiondef('atum.admin_user_detail(uuid,integer,timestamptz,text)'::regprocedure) into definition;
  rewritten := replace(definition,
    $old$'model', s.model, 'provider_model', case when s.kind = 'turn' then (
      select pin.candidate->>'modelId'
      from atum.matrix_invocations i
      join atum_private.execution_model_pins pin on pin.task_id = i.task_id
      where i.owner = p_principal and i.fence = substring(s.key from 6)::uuid
    ) end, 'outcome', s.outcome$old$,
    $new$'model', s.model, 'outcome', s.outcome$new$);
  if rewritten = definition then
    raise exception '0553 rollback: unexpected admin user detail body';
  end if;
  execute rewritten;

  select pg_get_functiondef('atum_private.matrix_model_eligibility(uuid,uuid,text,text)'::regprocedure) into definition;
  rewritten := replace(definition,
    $old$  if c.alias not in ('nguyet-thuc','nhat-thuc')
    and c.max_turn_micro_protons > dispatch.model_ceiling_micro_protons then return 'cost_limit'; end if;
  select * into enrollment from atum_private.cloud_enrollments$old$,
    $new$  select * into enrollment from atum_private.cloud_enrollments$new$);
  if rewritten = definition then
    raise exception '0553 rollback: unexpected model eligibility body';
  end if;
  execute rewritten;
end
$rollback$;

commit;
