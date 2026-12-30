-- 0261 rollback: future Matrix primaries return to the prior "Atum" placeholder and the v5
-- primary-name rule. Existing names are never rewritten. If an Atum Bot primary was created while
-- 0261 was active, rollback refuses rather than silently renaming that account or installing a
-- constraint its stored identity violates. The retained v5 validator snapshot keeps reversal safe
-- and permits a clean reapply of 0261.
begin;

do $$ begin
  if to_regprocedure('atum_private.assistant_name_reserved_v5(text,boolean)') is null then
    raise exception '0261 rollback refused: v5 validator snapshot is missing';
  end if;

  if exists(select 1 from atum.assistants
      where is_default and atum_private.assistant_name_key(display_name)='atumbot') then
    raise exception '0261 rollback refused: Atum Bot primary names exist';
  end if;
end $$;

-- Restore the v5 answer through the stable function name. The v5 snapshot remains private and
-- inert behind this wrapper so rollback and reapply do not duplicate the generated rule body.
create or replace function atum_private.assistant_name_reserved(p text, is_default boolean)
returns boolean language sql immutable strict parallel safe
set search_path=pg_catalog,pg_temp as $f$
  select atum_private.assistant_name_reserved_v5(p,is_default)
$f$;

create or replace function atum_private.assistant_name_accept(p text, is_default boolean) returns text
language plpgsql immutable parallel safe set search_path=pg_catalog,pg_temp as $f$
declare
  v text;
begin
  if p is null or char_length(p) > 4096 then
    raise exception 'assistant_name_invalid' using errcode = '22023';
  end if;
  v := atum_private.assistant_name_normalize(p);
  if not atum_private.assistant_name_shape_ok(v) then
    raise exception 'assistant_name_invalid' using errcode = '22023';
  end if;
  if atum_private.assistant_name_reserved(v, coalesce(is_default, false)) then
    raise exception 'assistant_name_reserved' using errcode = '22023';
  end if;
  return v;
end
$f$;

alter table atum.assistants drop constraint assistants_display_name_valid;
alter table atum.assistants add constraint assistants_display_name_valid check (
  atum_private.assistant_name_shape_ok(display_name)
  and not atum_private.assistant_name_reserved(display_name,is_default)
) not valid;
alter table atum.assistants validate constraint assistants_display_name_valid;

alter table atum.handles drop constraint handles_assistant_name_valid;
alter table atum.handles add constraint handles_assistant_name_valid check (
  assistant_name is null or (
    atum_private.assistant_name_shape_ok(assistant_name)
    and not atum_private.assistant_name_reserved(assistant_name,true)
  )
) not valid;
alter table atum.handles validate constraint handles_assistant_name_valid;

create or replace function atum_private.assistant_mirror_to_handle()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if pg_trigger_depth() > 1 or not new.is_default then
    return new;
  end if;
  update atum.handles
    set assistant_name = new.display_name, assistant_naming_state = 'done'
    where user_id = new.owner_user_id
      and not (assistant_name is null and new.display_name in ('Trợ lý','Atum'))
      and assistant_name is distinct from new.display_name;
  return new;
end;
$$;

create or replace function atum_private.matrix_default_assistant() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.app_id is null and not exists (
    select 1 from atum.assistants where owner_principal=new.owner and is_default) then
    insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
      values(new.owner,new.principal,gen_random_uuid(),'Atum',true);
  end if;
  return new;
end $$;

revoke all on function atum_private.assistant_name_reserved_v5(text,boolean),
  atum_private.assistant_name_reserved(text,boolean) from public,anon,authenticated;
grant execute on function atum_private.assistant_name_reserved_v5(text,boolean),
  atum_private.assistant_name_reserved(text,boolean) to service_role;

commit;
