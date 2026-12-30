-- Included by the opt-in disposable group proof; not a production migration.
-- Canonical append order belongs to the message. Recipient sync rows may be
-- deleted with their account and wall-clock timestamps may move backwards.
-- Reuse the existing room lock and row; no global activity counter or new ledger.
alter table atum.conversations add column last_shared_order bigint not null default 0
 check(last_shared_order>=0),
 add constraint shared_proof_group_only check(not shared_proof or kind='group');
alter table atum.messages add column shared_order bigint;
create unique index messages_shared_order_idx
 on atum.messages(conversation_id,shared_order) where shared_order is not null;

create function atum_private.proof_message_order() returns trigger
language plpgsql security definer set search_path='' as $$
begin
 if tg_op='UPDATE' then
  if new.shared_order is distinct from old.shared_order
   or (old.shared_order is not null and (new.id,new.conversation_id) is distinct from (old.id,old.conversation_id)) then
   raise exception 'message_order_immutable' using errcode='42501';
  end if;
 elsif exists(select 1 from atum.conversations where id=new.conversation_id and shared_proof) then
  -- Held through commit: another writer cannot allocate an earlier visible order.
  if not atum_private.try_lock_group_conversation(new.conversation_id) then
   raise exception 'temporarily_unavailable' using errcode='40001';
  end if;
  update atum.conversations set last_shared_order=last_shared_order+1
   where id=new.conversation_id returning last_shared_order into new.shared_order;
 else
  new.shared_order:=null;
 end if;
 return new;
end $$;
-- Run before messages_00_enforce_safety: migration 0096's INSERT safety path
-- takes a blocking room lock. Fail fast here before that legacy reentry point.
create trigger messages_00_append_order before insert or update on atum.messages
 for each row execute function atum_private.proof_message_order();
revoke all on function atum_private.proof_message_order() from public,anon,authenticated;
