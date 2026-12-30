-- Restore the name used by the exact predecessor of the provisioning rule.
-- Assistant rows created since the forward migration keep their saved names.
do $$
declare
  trigger_oid regprocedure := 'atum_private.matrix_default_assistant()'::regprocedure;
  old_name text;
begin
  select case md5(prosrc)
    when 'a113d50b1adc1d8072e2af136d7b65f3' then 'Trợ lý'
    when 'ca91e8b6c4628bd5ac6169f3cc04080c' then 'Atum Bot'
    when 'af026a6e26dbfb1d1bef3e878a892ff1' then 'Trợ lý'
    when '886afdf5bc10bd230a8f95000f494045' then 'Atum Bot'
  end into old_name
  from pg_proc where oid = trigger_oid;

  if old_name is null then
    raise exception '0598 rollback drift: atum_private.matrix_default_assistant()';
  end if;

  execute replace(pg_get_functiondef(trigger_oid), quote_literal('Atom'), quote_literal(old_name));
end $$;
