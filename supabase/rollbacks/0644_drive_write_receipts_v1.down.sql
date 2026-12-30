-- Rollback for 0644_drive_write_receipts_v1.sql (RD-9 Drive + Wave W1b).
-- Refuses if atum_private.drive_write_operations holds any row (§6: a row is either a
-- live effect or a replay obligation), removes ONLY 0644's spliced line from
-- account_deletion_erase_principal (restoring the 0643 body byte-for-byte), drops the
-- 7 ingress functions, S10 operator/eraser helpers, and the receipts table, and asserts
-- the prior atum_drive_ingress function allowlist returns cleanly.
begin;
set local lock_timeout = '5s';

-- 1. Refuse destructive rollback while any operation row exists (§6).
do $refuse_nonempty$
begin
  if to_regclass('atum_private.drive_write_operations') is not null then
    -- Wait for in-flight writers and exclude new ones through DROP TABLE.
    lock table atum_private.drive_write_operations in access exclusive mode;
    if exists (select 1 from atum_private.drive_write_operations limit 1) then
      raise exception '0644 rollback refused: atum_private.drive_write_operations holds live or replay rows';
    end if;
  end if;
end $refuse_nonempty$;

-- 2. Remove ONLY 0644's spliced line from account_deletion_erase_principal.
do $restore_s10$
declare
  body      text;
  restored  text;
  call_line text := E'\n perform atum_private.drive_write_erase_principal(p);';
  call_bare text := 'perform atum_private.drive_write_erase_principal(p);';
  marker    text := 'perform atum_private.chat_memory_erase_principal(p);';
begin
  body := pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure);
  if length(body) - length(replace(body, call_line, '')) <> length(call_line) then
    raise exception '0644 rollback refused: drive_write_erase_principal hook drift in account_deletion_erase_principal';
  end if;
  restored := replace(body, call_line, '');
  if position(call_bare in restored) > 0 then
    raise exception '0644 rollback refused: residual drive_write_erase_principal reference remains';
  end if;
  if length(restored) - length(replace(restored, marker, '')) <> length(marker) then
    raise exception '0644 rollback refused: chat_memory_erase_principal marker drift after removal';
  end if;
  execute restored;
end $restore_s10$;

-- 3. Drop the 7 ingress-only RPCs (atum.*).
drop function atum.drive_write_advance(text, text, jsonb);
drop function atum.drive_write_claim(text, text, jsonb);
drop function atum.drive_write_live_reservations();
drop function atum.drive_write_open(text, text, jsonb);
drop function atum.drive_write_read(text, text, uuid);
drop function atum.drive_write_reap(integer);
drop function atum.drive_write_settle(text, text, jsonb);

-- 4. Drop S10 operator/eraser functions and internal helpers (atum_private.*).
drop function atum_private.account_deletion_operator_drive_write_attest(uuid, jsonb);
drop function atum_private.account_deletion_operator_drive_write_scope(uuid);
drop function atum_private.drive_write_erase_principal(uuid);
drop function atum_private.drive_write_purge_scope_digest(uuid, text, text, text[]);
drop function atum_private.drive_write_is_personal_node(text, text);
drop function atum_private.drive_write_fence_principal(text, text);
drop function atum_private.drive_write_row_json(atum_private.drive_write_operations);

-- 5. Drop receipts table (cascades indexes).
drop table atum_private.drive_write_operations;

-- 6. Prove the old 15-function atum_drive_ingress allowlist returns cleanly.
do $verify_allowlist$
declare
  v_actual   text[];
  v_expected text[] := array[
    'atum.company_drive_file_download_check_v12(uuid,uuid)',
    'atum.company_drive_file_ingress_check_v12(uuid,uuid)',
    'atum.company_drive_file_ingress_settle_v12(uuid,uuid,text,jsonb,text,integer,text,text)',
    'atum.company_drive_file_preview_settle_v12(uuid,text,text,integer)',
    'atum.company_drive_mount_token_verify(text)',
    'atum.drive_capture_owner_space(uuid)',
    'atum.drive_ingress_provision_begin(text,text)',
    'atum.drive_ingress_subject_check(text,text)',
    'atum.drive_mount_token_verify(text)',
    'atum.drive_share_ingress_check(text,uuid,text)',
    'atum.drive_share_ingress_storage(text,uuid,text)',
    'atum.team_space_file_index_backfill(uuid,integer)',
    'atum.team_space_file_index_backfill_settle(uuid,integer,text,text,text)',
    'atum.team_space_file_index_prune()',
    'atum.team_space_index_file(uuid,integer,text,text,text)'
  ];
begin
  select array_agg(p.oid::regprocedure::text order by p.oid::regprocedure::text collate "C")
    into v_actual
    from pg_catalog.pg_proc p
    join pg_catalog.pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'atum'
     and has_function_privilege('atum_drive_ingress', p.oid, 'EXECUTE');

  if v_actual is distinct from v_expected then
    raise exception '0644 rollback refused: atum_drive_ingress allowlist did not return cleanly (got %)', v_actual;
  end if;
end $verify_allowlist$;

notify pgrst, 'reload schema';
commit;
