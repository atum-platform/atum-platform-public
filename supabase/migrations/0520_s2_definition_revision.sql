-- Project the personal card revision from the same row snapshot as its SOUL.
-- The scoped account wrapper and its company branch retain their existing ACLs.
begin;
do $migration$
declare
  body text;
  seam constant text := $old$'persona',d.definition->>'soul'$old$;
begin
  body := pg_get_functiondef('atum.s2_personal_host_account(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure);
  if (length(body) - length(replace(body, seam, ''))) / length(seam) <> 1 then
    raise exception '0520 personal account predecessor drift';
  end if;
  execute replace(body, seam, seam || $new$,'definitionRevision',a.definition_revision$new$);
end $migration$;
commit;
