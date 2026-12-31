-- Disable admission and quiesce first. A used installation needs a forward
-- repair retaining all receipts, including unknown and stopped dispositions.
begin;
set local lock_timeout = '5s';
lock table atum_private.personal_mac_turns in access exclusive mode;
do $$ begin
  if exists (select from atum_private.personal_mac_turns) then raise exception 'personal_receipts_retained'; end if;
end $$;
drop function atum_private.personal_mac_record(uuid,text,text,jsonb),
  atum_private.personal_mac_check(uuid,uuid,jsonb),atum_private.personal_mac_bind(uuid,uuid,jsonb),
  atum_private.personal_mac_authority(uuid,uuid,text);
drop table atum_private.personal_mac_turns;
commit;
