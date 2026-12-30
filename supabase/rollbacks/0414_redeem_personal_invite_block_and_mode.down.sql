-- Rollback of 0414: restores the 0003 body of atum.redeem_personal_invite (no block check,
-- unfiltered pair lookup). Data is untouched; healed redemption rows keep their corrected room.
begin;
set local lock_timeout='10s';
create or replace function atum.redeem_personal_invite(invite_token text, redeemer_id uuid)
returns table (status text, conversation_id uuid)
language plpgsql security definer set search_path = '' as $$
declare
  target_invite atum.invites%rowtype;
  existing_conversation uuid;
  inviter_name text;
  redeemer_name text;
begin
  select * into target_invite from atum.invites where token = invite_token for update;
  if not found then return query select 'not_found'::text, null::uuid; return; end if;
  if target_invite.inviter_user_id = redeemer_id then return query select 'self'::text, null::uuid; return; end if;
  select r.conversation_id into existing_conversation from atum.invite_redemptions r
  where r.invite_id = target_invite.id and r.redeemer_user_id = redeemer_id;
  if existing_conversation is not null then
    return query select 'redeemed'::text, existing_conversation; return;
  end if;
  if target_invite.expires_at is not null and target_invite.expires_at <= now() then
    return query select 'expired'::text, null::uuid; return;
  end if;
  if target_invite.max_uses > 0 and target_invite.use_count >= target_invite.max_uses then
    return query select 'exhausted'::text, null::uuid; return;
  end if;
  perform pg_advisory_xact_lock(hashtextextended(
    least(target_invite.inviter_user_id::text, redeemer_id::text) || ':' ||
    greatest(target_invite.inviter_user_id::text, redeemer_id::text), 0));
  select cp1.conversation_id into existing_conversation
  from atum.conversation_participants cp1
  join atum.conversation_participants cp2 on cp2.conversation_id = cp1.conversation_id
  where cp1.user_id = target_invite.inviter_user_id and cp2.user_id = redeemer_id
    and not exists (select 1 from atum.conversation_participants extra
      where extra.conversation_id = cp1.conversation_id and extra.id not in (cp1.id, cp2.id))
  limit 1;
  select display_name into inviter_name from atum.handles where user_id = target_invite.inviter_user_id;
  select display_name into redeemer_name from atum.handles where user_id = redeemer_id;
  if existing_conversation is null then
    insert into atum.conversations (user_id) values (target_invite.inviter_user_id) returning id into existing_conversation;
    insert into atum.conversation_participants (conversation_id, participant_type, user_id, display_name)
    values (existing_conversation, 'user', target_invite.inviter_user_id, inviter_name),
           (existing_conversation, 'user', redeemer_id, redeemer_name);
  end if;
  insert into atum.contacts (owner_user_id, contact_user_id)
  values (target_invite.inviter_user_id, redeemer_id), (redeemer_id, target_invite.inviter_user_id)
  on conflict (owner_user_id, contact_user_id) do nothing;
  insert into atum.invite_redemptions (invite_id, redeemer_user_id, conversation_id)
  values (target_invite.id, redeemer_id, existing_conversation);
  update atum.invites set use_count = use_count + 1 where id = target_invite.id;
  return query select 'redeemed'::text, existing_conversation;
end;
$$;
commit;
