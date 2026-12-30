-- Reconcile S2 0088 with the human-room foundation. Two humans do not make a
-- group a direct conversation. Keep the new S2 queue unavailable for G1/G2;
-- later group delivery must supply room locking, epochs and addressed context.
create or replace function atum_private.addressed_conversation_allowed(actor uuid, conversation uuid)
returns boolean language sql stable security definer set search_path='' as $$
  select actor is not null
    and exists(select 1 from atum.conversations c where c.id=conversation and c.kind='direct')
    and atum.desktop_is_conversation_member(actor,conversation)
    and not atum.conversation_has_block(conversation,actor)
    and (select count(*)=2 and bool_and(p.participant_type='user')
      from atum.conversation_participants p where p.conversation_id=conversation)
    and not exists(select 1 from atum.account_memberships a where a.user_id=actor and a.status<>'active')
    and (not coalesce((select data_access_enforced from atum_private.account_membership_runtime_settings where singleton),true)
      or exists(select 1 from atum.account_memberships a where a.user_id=actor and a.status='active'));
$$;
