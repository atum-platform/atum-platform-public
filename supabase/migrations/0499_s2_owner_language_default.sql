-- S2 enrollment defaults to English until an owner preference is known.
-- 0495 retains the 0490 personal projection under s2_personal_host_account.
begin;
do $migration$
declare
  body text;
  changed text;
begin
  body := pg_get_functiondef('atum.s2_personal_host_account(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure);
  if position($old$owner_language text := 'vi'$old$ in body) = 0 then
    raise exception '0499 predecessor drift: owner language initializer';
  end if;
  if position($old$'ownerLanguage',coalesce(owner_language,'vi')$old$ in body) = 0 then
    raise exception '0499 predecessor drift: owner language projection';
  end if;
  changed := replace(body, $old$owner_language text := 'vi'$old$, $new$owner_language text := 'en'$new$);
  changed := replace(changed, $old$'ownerLanguage',coalesce(owner_language,'vi')$old$,
    $new$'ownerLanguage',coalesce(owner_language,'en')$new$);
  changed := replace(changed,
    'Read it only when installed; retain its default otherwise.',
    'Read it only when installed; use English without an owner preference.');
  execute changed;
end $migration$;
-- Keep the company patch independent of 0495's parallel guard/snapshot changes.
-- Only these three exact seams are required; every seam must occur once.
do $migration$
declare
  body text;
  changed text;
  seam text;
begin
  body := pg_get_functiondef('atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure);
  foreach seam in array array[
    $old$declare b jsonb; result jsonb;$old$,
    $old$select jsonb_build_object('ownerPrincipal',p_owner$old$,
    $old$'ownerLanguage','vi'$old$
  ] loop
    if (length(body)-length(replace(body,seam,'')))/length(seam) <> 1 then
      raise exception '0499 company predecessor drift: %',seam;
    end if;
  end loop;
  changed := replace(body, $old$declare b jsonb; result jsonb;$old$,
    $new$declare b jsonb; result jsonb; owner_language text := 'en';$new$);
  changed := replace(changed, $old$select jsonb_build_object('ownerPrincipal',p_owner$old$,
    $new$-- 0441 is held in production; do not bind its optional table at CREATE time.
 if to_regclass('atum_private.owner_languages') is not null then
   execute 'select coalesce(
     (select language from atum_private.owner_languages where owner=$1),
     (select l.language from atum_private.company_workspaces w
       join atum_private.owner_languages l on l.owner=w.owner
       where w.principal=$1 and w.retired_at is null),
     ''en'')'
     into owner_language using p_owner;
 end if;
 select jsonb_build_object('ownerPrincipal',p_owner$new$);
  changed := replace(changed, $old$'ownerLanguage','vi'$old$,
    $new$'ownerLanguage',coalesce(owner_language,'en')$new$);
  if changed=body then raise exception '0499 company predecessor drift: unchanged'; end if;
  execute changed;
end $migration$;
-- pg_get_functiondef includes SECURITY DEFINER and SET search_path; CREATE OR
-- REPLACE preserves owner/ACL. Reassert exactly the access boundary from 0495.
revoke all on function atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint) from public,anon,authenticated;
grant execute on function atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint) to service_role;
commit;
