-- Give newly provisioned Matrix primaries the same default in every locale.
-- Handle the live and repository histories, preserving each trigger's policy.
-- Existing assistant rows and their names are untouched.
do $$
declare
  trigger_oid regprocedure := 'atum_private.matrix_default_assistant()'::regprocedure;
  old_name text;
begin
  select case md5(prosrc)
    when '38ea364b0188fda9efe8431314deffae' then 'Trợ lý'   -- live predecessor
    when '2420be5a1cae9a1d2d59f0daae480b9b' then 'Atum Bot' -- 0261 predecessor
    when '486865e6f93898bf5ae0f2b251acdc6a' then 'Trợ lý'   -- 0449 live variant
    when '3d0e83573fcdcc5a31243ccec8d25505' then 'Atum Bot' -- 0449 repository variant
  end into old_name
  from pg_proc where oid = trigger_oid;

  if old_name is null then
    raise exception '0598 predecessor drift: atum_private.matrix_default_assistant()';
  end if;

  execute replace(pg_get_functiondef(trigger_oid), quote_literal(old_name), quote_literal('Atom'));
end $$;
