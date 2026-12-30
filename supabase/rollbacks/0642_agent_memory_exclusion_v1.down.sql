-- Rollback for 0642_agent_memory_exclusion_v1.sql (REQ-AGENT-INCOGNITO-01 Wave P1).
-- Removes only 0642's chat_memory_erase_principal(p) hook from account_deletion_erase_principal,
-- verifies byte-for-byte predecessor restoration and intact 0641 marker, and drops all 0642
-- RPCs, internal helpers, and tables.
begin;
set local lock_timeout = '5s';

-- 1. Remove S10 erase injection from account_deletion_erase_principal.
do $$
declare
  body text;
  restored text;
  call_line text := E'\n perform atum_private.chat_memory_erase_principal(p);';
  call_bare text := 'perform atum_private.chat_memory_erase_principal(p);';
  marker text := 'perform atum_private.work_phone_erase_principal(p);';
begin
  body := pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure);
  if length(body) - length(replace(body, call_line, '')) <> length(call_line) then
    raise exception '0642 rollback refused: chat_memory_erase_principal hook drift in account_deletion_erase_principal';
  end if;
  restored := replace(body, call_line, '');
  if position(call_bare in restored) > 0 then
    raise exception '0642 rollback refused: residual chat_memory_erase_principal reference remains';
  end if;
  if length(restored) - length(replace(restored, marker, '')) <> length(marker) then
    raise exception '0642 rollback refused: work_phone_erase_principal marker drift after removal';
  end if;
  execute restored;
end $$;

-- 2. Drop service-only RPCs (atum.*).
drop function atum.chat_memory_list(uuid);
drop function atum.chat_memory_room_read(uuid, text);
drop function atum.chat_memory_set(uuid, text, boolean, bigint, uuid);
drop function atum.chat_memory_set_boundary(uuid, text, bigint, text, bigint);
drop function atum.chat_memory_check(uuid, text, bigint);
drop function atum.chat_memory_effect_open(uuid, text, bigint, text);
drop function atum.chat_memory_effect_claim(uuid, uuid, text);
drop function atum.chat_memory_effect_cancel(uuid, uuid);
drop function atum.chat_memory_effect_close(uuid, text);
drop function atum.chat_memory_effect_list_open(uuid, text);
drop function atum.chat_memory_purge_ack(uuid, text, bigint, bigint);
drop function atum.chat_memory_capability_observe(uuid, uuid, text, bigint, uuid, text);

-- 3. Drop private helpers (atum_private.*).
drop function atum_private.chat_memory_erase_principal(uuid);
drop function atum_private.chat_memory_gate(uuid);
drop function atum_private.chat_memory_room_json(uuid, text, atum_private.chat_memory_room);
drop function atum_private.chat_memory_bump_0259(uuid);
drop function atum_private.chat_memory_capability_enforced(uuid, text);
drop function atum_private.chat_memory_eligibility(uuid, text);
drop function atum_private.chat_memory_epoch_ms(timestamptz);
drop function atum_private.chat_memory_room_id_valid(text);

-- 4. Drop tables (cascades indexes).
drop table atum_private.chat_memory_capability;
drop table atum_private.chat_memory_effect;
drop table atum_private.chat_memory_room;
drop table atum_private.chat_memory_owner;

notify pgrst, 'reload schema';
commit;
