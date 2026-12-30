-- 0261: new primary assistants start as "Atum Bot" (owner-approved first-run design,
-- 2026-10-20). Existing assistants keep their exact stored names: this migration contains no
-- data update or backfill.
--
-- The assistant-name rule remains protective everywhere else. Rule set v5 reserves every name
-- whose whole key starts with `atum`; its one primary-only exception was the whole key `atum`.
-- This migration snapshots that validator as `assistant_name_reserved_v5` and makes the public
-- server-side validator's v6 exception the whole key `atumbot` too. Consequently `Atum Bot`,
-- `Atum-Bot` and other names with the same assistant-name key are primary-only, exactly as `Atum`
-- and its key-equivalent forms are today. Longer identities such as `Atum Bot Official` remain
-- reserved. The legacy handle projection uses the same validator and treats the new default as a
-- placeholder, never as proof that its owner completed naming.
--
-- Primary provisioning is server-owned: apps/shell matrix provisioning creates a Matrix agent,
-- and this trigger creates its canonical assistant row. Cloud sign-up never supplies the name.
--
-- 0250-0259 are allocated to the coordinating launch branches. This is below the independent
-- 0290 hotfix reserve, so releases/i1a-andy-canary-assembly.lock.json correctly remains at 0290.
-- Rollback: supabase/rollbacks/0261_atum_bot_primary_name.down.sql.
begin;

do $$ begin
  if to_regprocedure('atum_private.assistant_name_reserved(text,boolean)') is null
      or to_regprocedure('atum_private.assistant_name_accept(text,boolean)') is null
      or to_regprocedure('atum_private.matrix_default_assistant()') is null then
    raise exception '0261 refused: 0192 assistant-name authority must be applied first';
  end if;

  -- Preserve the complete generated v5 implementation once. Rollback deliberately keeps this
  -- snapshot so the v6 wrapper can be removed and reapplied without copying its large generated
  -- body into a hand-authored migration.
  if to_regprocedure('atum_private.assistant_name_reserved_v5(text,boolean)') is null then
    alter function atum_private.assistant_name_reserved(text,boolean)
      rename to assistant_name_reserved_v5;
  end if;
end $$;

create or replace function atum_private.assistant_name_reserved(p text, is_default boolean)
returns boolean language sql immutable strict parallel safe
set search_path=pg_catalog,pg_temp as $f$
  select case
    when is_default and atum_private.assistant_name_key(p) = 'atumbot' then false
    else atum_private.assistant_name_reserved_v5(p,is_default)
  end
$f$;

-- Rebind the accepting validator to the v6 wrapper. All structured write paths call this function.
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

-- Direct table writes and the legacy handle projection enforce the same v6 policy.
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

-- A product placeholder is not an owner's naming answer. This is the 0100 body with the one new
-- placeholder appended; it changes no existing handle or assistant row.
create or replace function atum_private.assistant_mirror_to_handle()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if pg_trigger_depth() > 1 or not new.is_default then
    return new;
  end if;
  update atum.handles
    set assistant_name = new.display_name, assistant_naming_state = 'done'
    where user_id = new.owner_user_id
      and not (assistant_name is null and new.display_name in ('Trợ lý','Atum','Atum Bot'))
      and assistant_name is distinct from new.display_name;
  return new;
end;
$$;

-- The only default-name write for a new Matrix account. Existing default rows short-circuit the
-- trigger and are never renamed.
create or replace function atum_private.matrix_default_assistant() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.app_id is null and not exists (
    select 1 from atum.assistants where owner_principal=new.owner and is_default) then
    insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
      values(new.owner,new.principal,gen_random_uuid(),'Atum Bot',true);
  end if;
  return new;
end $$;

revoke all on function atum_private.assistant_name_reserved_v5(text,boolean),
  atum_private.assistant_name_reserved(text,boolean) from public,anon,authenticated;
grant execute on function atum_private.assistant_name_reserved_v5(text,boolean),
  atum_private.assistant_name_reserved(text,boolean) to service_role;

commit;
