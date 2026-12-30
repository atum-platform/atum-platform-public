-- Remove only the read-only verified-event fact readers. Nothing else 0334
-- created exists, so this rollback cannot touch company data.
begin;
set local lock_timeout='10s';
drop function if exists atum.company_ai_verified_facts(uuid,text,uuid,text,text);
drop function if exists atum.company_board_verified_facts(uuid,text,uuid,uuid,text,text,uuid);
drop function if exists atum.company_board_verified_room(uuid,text,uuid,uuid);
drop function if exists atum_private.company_verified_sender(uuid,uuid,text);
commit;
