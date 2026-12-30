begin;
drop function atum.provider_opencode_borrow(uuid);
drop function atum.chatgpt_carry_commit(uuid,text,integer,timestamptz,integer);
drop function atum.chatgpt_carry_status(uuid);
alter table atum_private.chatgpt_relays drop column migrated_at;
commit;
