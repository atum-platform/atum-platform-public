-- 0414: personal-invite redemption respects blocks and never returns a non-direct room.
--
-- Security-audit leads (2026-11-06), both in atum.redeem_personal_invite (0003, never redefined):
--   * invites/redeem_personal_invite/existing-conversation-not-mode-filtered
--     The "existing conversation" lookup matched any room whose only participant rows were the
--     inviter and the redeemer. A provider-created anonymous room (mode 'anonymous', two real user
--     participants) matched, so the redeemer received the anonymous room id and could link a named
--     person to the anonymous peer. The lookup now matches only a normal direct conversation, as
--     ensure_direct_conversation (0086) does; otherwise a fresh normal direct conversation is made.
--     A redemption row that an earlier release stored against such a room is healed on the next
--     redemption instead of being returned again.
--   * invites/redeem_personal_invite/no-block-check
--     The function never consulted atum.blocks, so a blocked user holding a still-valid token
--     re-created both contact rows (and a conversation) for a blocked pair, and a later unblock
--     reported 'connected' instead of 'none'. A pair with a block in either direction now gets the
--     same neutral 'not_found' as an unknown token, so the block itself is not revealed.
--
-- Same signature, grants and result shape as 0003.
create or replace function atum.redeem_personal_invite(invite_token text, redeemer_id uuid)
returns table (status text, conversation_id uuid)
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_invite atum.invites%rowtype;
  existing_conversation uuid;
  stored_conversation uuid;
  healing boolean := false;
begin
  select * into target_invite
  from atum.invites
  where token = invite_token
  for update;

  if not found then return query select 'not_found'::text, null::uuid; return; end if;
  if target_invite.inviter_user_id = redeemer_id then return query select 'self'::text, null::uuid; return; end if;
  if atum.is_blocked_between(target_invite.inviter_user_id, redeemer_id) then
    return query select 'not_found'::text, null::uuid; return;
  end if;

  select r.conversation_id into stored_conversation
  from atum.invite_redemptions r
  where r.invite_id = target_invite.id and r.redeemer_user_id = redeemer_id;
  if stored_conversation is not null then
    if exists (
      select 1 from atum.conversations stored_room
      where stored_room.id = stored_conversation
        and stored_room.mode = 'normal' and stored_room.kind = 'direct'
    ) then
      return query select 'redeemed'::text, stored_conversation;
      return;
    end if;
    -- Recorded by an earlier release against a non-direct (anonymous) room: never return it.
    healing := true;
  end if;

  if not healing then
    if target_invite.expires_at is not null and target_invite.expires_at <= now() then
      return query select 'expired'::text, null::uuid; return;
    end if;
    if target_invite.max_uses > 0 and target_invite.use_count >= target_invite.max_uses then
      return query select 'exhausted'::text, null::uuid; return;
    end if;
  end if;

  perform pg_advisory_xact_lock(hashtextextended(
    least(target_invite.inviter_user_id::text, redeemer_id::text) || ':' ||
    greatest(target_invite.inviter_user_id::text, redeemer_id::text), 0
  ));
  -- Recheck after the pair lock so a concurrent block cannot race redemption.
  if atum.is_blocked_between(target_invite.inviter_user_id, redeemer_id) then
    return query select 'not_found'::text, null::uuid; return;
  end if;

  -- The shared direct-room authority (0086): normal direct rooms only, same pair lock (re-entrant).
  -- The block was re-checked above under that lock, so its interaction_blocked raise cannot fire here.
  existing_conversation := atum.ensure_direct_conversation(target_invite.inviter_user_id, redeemer_id);

  if healing then
    -- Already redeemed once: correct the stored room only. No new contact rows (the member may
    -- have removed the contact since) and no extra use.
    update atum.invite_redemptions r set conversation_id = existing_conversation
    where r.invite_id = target_invite.id and r.redeemer_user_id = redeemer_id;
    return query select 'redeemed'::text, existing_conversation;
    return;
  end if;

  insert into atum.contacts (owner_user_id, contact_user_id)
  values
    (target_invite.inviter_user_id, redeemer_id),
    (redeemer_id, target_invite.inviter_user_id)
  on conflict (owner_user_id, contact_user_id) do nothing;

  insert into atum.invite_redemptions (invite_id, redeemer_user_id, conversation_id)
  values (target_invite.id, redeemer_id, existing_conversation);
  update atum.invites set use_count = use_count + 1 where id = target_invite.id;

  return query select 'redeemed'::text, existing_conversation;
end;
$$;
