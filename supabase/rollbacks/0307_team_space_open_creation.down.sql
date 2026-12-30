-- Rollback of 0307: company creation goes back to the pilot allowlist (0248's body, byte for byte).
-- Nothing is dropped or deleted: companies already created while creation was open stay, and so do their members. They keep
-- working; only a NEW company needs an allowlist row again (atum_private.company_creation_allowlist).
-- Refuses (unsafe_0307_rollback) unless the function is exactly 0307's or already 0248's, so a later change is never overwritten.
begin;
set local lock_timeout = '5s';

do $$
declare v_body text := md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.company_admitted(uuid)')));
begin
  if coalesce(v_body not in ('4f69e52dfff9d6730d2ec2d421384149', '554173803050501754ace13456c25dc1'), true) then
    raise exception 'unsafe_0307_rollback: company_admitted is neither 0307''s nor 0248''s body';
  end if;
end $$;

create or replace function atum_private.company_admitted(p_actor uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select exists (select 1 from atum_private.company_creation_allowlist a where a.principal=p_actor)
$$;
comment on function atum_private.company_admitted(uuid) is null;

commit;
