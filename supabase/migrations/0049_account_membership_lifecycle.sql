-- Close the two activation-readiness exits left by 0048 without enabling the
-- account-membership feature. Authenticated callers receive only a self-bound
-- active/inactive answer. Irreversible Auth deletion remains a direct database
-- operator action and requires the separately inspected membership UUID.

create function atum.has_active_account_membership()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select (select auth.uid()) is not null and exists (
    select 1
    from atum.account_memberships membership
    where membership.user_id = (select auth.uid())
      and membership.status = 'active'
  );
$$;

revoke all on function atum.has_active_account_membership()
  from public, anon, authenticated, service_role;
grant execute on function atum.has_active_account_membership()
  to authenticated;

create table atum_private.account_membership_runtime_settings (
  singleton boolean primary key default true check (singleton),
  data_access_enforced boolean not null default false,
  updated_at timestamptz not null default now()
);

insert into atum_private.account_membership_runtime_settings (
  singleton, data_access_enforced
) values (true, false);

create trigger account_membership_runtime_settings_set_updated_at
  before update on atum_private.account_membership_runtime_settings
  for each row execute function atum.set_updated_at();

alter table atum_private.account_membership_runtime_settings enable row level security;
revoke all on atum_private.account_membership_runtime_settings
  from public, anon, authenticated, service_role;

-- Retain no raw Auth identifier or operation key after account deletion. A
-- per-operation random salt and digest let the direct operator prove an exact
-- retry without making either deleted identifier recoverable from the receipt.
create table atum_private.account_membership_delete_receipts (
  membership_id uuid primary key references atum.account_memberships (id) on delete restrict,
  verification_salt bytea not null check (octet_length(verification_salt) = 32),
  verification_digest bytea not null check (octet_length(verification_digest) = 32),
  completed_at timestamptz not null default now()
);

alter table atum_private.account_membership_delete_receipts enable row level security;
revoke all on atum_private.account_membership_delete_receipts
  from public, anon, authenticated, service_role;

create function atum.account_membership_data_access_allowed()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((
    select not settings.data_access_enforced or (
      (select auth.uid()) is not null and exists (
        select 1
        from atum.account_memberships membership
        where membership.user_id = (select auth.uid())
          and membership.status = 'active'
      )
    )
    from atum_private.account_membership_runtime_settings settings
    where settings.singleton
  ), false);
$$;

revoke all on function atum.account_membership_data_access_allowed()
  from public, anon, authenticated, service_role;
grant execute on function atum.account_membership_data_access_allowed()
  to authenticated;

create or replace function atum.is_conversation_participant(target_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select atum.account_membership_data_access_allowed() and exists (
    select 1
    from atum.conversation_participants participant
    where participant.conversation_id = target_conversation_id
      and participant.user_id = (select auth.uid())
  );
$$;

create or replace function atum.can_use_conversation_live(target_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select atum.account_membership_data_access_allowed() and exists (
    select 1
    from atum.conversations conversation
    join atum.conversation_participants mine
      on mine.conversation_id = conversation.id
      and mine.user_id = (select auth.uid())
    where conversation.id = target_conversation_id
      and conversation.mode = 'normal'
      and not exists (
        select 1
        from atum.conversation_participants peer
        join atum.blocks block on
          (block.blocker_user_id = mine.user_id and block.blocked_user_id = peer.user_id)
          or (block.blocker_user_id = peer.user_id and block.blocked_user_id = mine.user_id)
        where peer.conversation_id = conversation.id
          and peer.participant_type = 'user'
          and peer.user_id <> mine.user_id
      )
  );
$$;

create or replace function atum.can_read_raw_conversation(target_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select atum.account_membership_data_access_allowed() and exists (
    select 1
    from atum.conversations conversation
    join atum.conversation_participants participant
      on participant.conversation_id = conversation.id
      and participant.user_id = (select auth.uid())
    where conversation.id = target_conversation_id
      and conversation.mode = 'normal'
  );
$$;

create or replace function atum.can_read_raw_message(
  target_conversation_id uuid,
  message_created_at timestamptz
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select atum.account_membership_data_access_allowed() and exists (
    select 1
    from atum.conversations conversation
    join atum.conversation_participants participant
      on participant.conversation_id = conversation.id
      and participant.user_id = (select auth.uid())
    left join atum.conversation_participant_settings settings
      on settings.conversation_id = participant.conversation_id
      and settings.user_id = participant.user_id
    where conversation.id = target_conversation_id
      and conversation.mode = 'normal'
      and (settings.cleared_at is null or message_created_at > settings.cleared_at)
  );
$$;

create or replace function atum.can_receive_anonymous_live(target_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select atum.account_membership_data_access_allowed() and exists (
    select 1
    from atum.conversations conversation
    join atum.conversation_participants participant
      on participant.conversation_id = conversation.id
     and participant.participant_type = 'user'
     and participant.user_id = (select auth.uid())
    where conversation.id = target_conversation_id
      and conversation.mode = 'anonymous'
      and not atum.conversation_has_block(conversation.id, participant.user_id)
  );
$$;

create or replace function atum.can_receive_conversation_safety(target_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select atum.account_membership_data_access_allowed() and exists (
    select 1
    from atum.conversation_participants participant
    where participant.conversation_id = target_conversation_id
      and participant.participant_type = 'user'
      and participant.user_id = (select auth.uid())
  );
$$;

create or replace function atum.get_anonymous_conversation_presentations()
returns table (
  conversation_id uuid,
  policy_id text,
  alias_label text,
  avatar_key text,
  room_code text,
  source_label text
)
language sql
stable
security definer
set search_path = ''
as $$
  select
    presentation.conversation_id,
    presentation.policy_id,
    presentation.alias_label,
    presentation.avatar_key,
    presentation.room_code,
    presentation.source_label
  from atum.conversation_anonymous_presentations presentation
  join atum.conversation_participants participant
    on participant.conversation_id = presentation.conversation_id
   and participant.participant_type = 'user'
   and participant.user_id = (select auth.uid())
  where atum.account_membership_data_access_allowed()
    and presentation.revealed_at is null;
$$;

create or replace function atum.desktop_can_receive_sync(target_user_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select atum.account_membership_data_access_allowed()
    and target_user_id is not null
    and target_user_id = (select auth.uid());
$$;

create or replace function atum.desktop_can_use_typing(target_conversation_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select atum.account_membership_data_access_allowed()
    and target_conversation_id is not null
    and atum.desktop_is_conversation_member((select auth.uid()), target_conversation_id);
$$;

create policy account_membership_active_data_fence
  on atum.app_memory_grants as restrictive for all to authenticated
  using ((select atum.account_membership_data_access_allowed()))
  with check ((select atum.account_membership_data_access_allowed()));
create policy account_membership_active_data_fence
  on atum.contacts as restrictive for all to authenticated
  using ((select atum.account_membership_data_access_allowed()))
  with check ((select atum.account_membership_data_access_allowed()));
create policy account_membership_active_data_fence
  on atum.conversation_participants as restrictive for all to authenticated
  using ((select atum.account_membership_data_access_allowed()))
  with check ((select atum.account_membership_data_access_allowed()));
create policy account_membership_active_data_fence
  on atum.conversations as restrictive for all to authenticated
  using ((select atum.account_membership_data_access_allowed()))
  with check ((select atum.account_membership_data_access_allowed()));
create policy account_membership_active_data_fence
  on atum.handles as restrictive for all to authenticated
  using ((select atum.account_membership_data_access_allowed()))
  with check ((select atum.account_membership_data_access_allowed()));
create policy account_membership_active_data_fence
  on atum.introductions as restrictive for all to authenticated
  using ((select atum.account_membership_data_access_allowed()))
  with check ((select atum.account_membership_data_access_allowed()));
create policy account_membership_active_data_fence
  on atum.invite_redemptions as restrictive for all to authenticated
  using ((select atum.account_membership_data_access_allowed()))
  with check ((select atum.account_membership_data_access_allowed()));
create policy account_membership_active_data_fence
  on atum.invites as restrictive for all to authenticated
  using ((select atum.account_membership_data_access_allowed()))
  with check ((select atum.account_membership_data_access_allowed()));
create policy account_membership_active_data_fence
  on atum.memory_accesses as restrictive for all to authenticated
  using ((select atum.account_membership_data_access_allowed()))
  with check ((select atum.account_membership_data_access_allowed()));
create policy account_membership_active_data_fence
  on atum.memory_entries as restrictive for all to authenticated
  using ((select atum.account_membership_data_access_allowed()))
  with check ((select atum.account_membership_data_access_allowed()));
create policy account_membership_active_data_fence
  on atum.message_reactions as restrictive for all to authenticated
  using ((select atum.account_membership_data_access_allowed()))
  with check ((select atum.account_membership_data_access_allowed()));
create policy account_membership_active_data_fence
  on atum.messages as restrictive for all to authenticated
  using ((select atum.account_membership_data_access_allowed()))
  with check ((select atum.account_membership_data_access_allowed()));
create policy account_membership_active_data_fence
  on atum.specialist_interest as restrictive for all to authenticated
  using ((select atum.account_membership_data_access_allowed()))
  with check ((select atum.account_membership_data_access_allowed()));
create policy account_membership_active_data_fence
  on realtime.messages as restrictive for all to authenticated
  using ((select atum.account_membership_data_access_allowed()))
  with check ((select atum.account_membership_data_access_allowed()));

create function atum_private.operator_retire_and_delete_account_membership(
  target_user_id uuid,
  expected_membership_id uuid,
  reason_code text,
  stable_idempotency_key text
)
returns table (
  retired_membership_id uuid,
  outcome text,
  auth_user_deleted boolean
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  membership atum.account_memberships%rowtype;
  receipt atum_private.account_membership_delete_receipts%rowtype;
  receipt_salt bytea;
  supplied_retry_digest bytea;
  locked_auth_user_id uuid;
  deleted_user_count integer;
begin
  if target_user_id is null or expected_membership_id is null
     or reason_code is null
     or char_length(trim(reason_code)) not between 1 and 500
     or stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 1 and 100 then
    raise exception 'invalid_account_membership_retire_delete' using errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(
    'atum.account-membership:' || target_user_id::text, 0
  ));

  select candidate.* into membership
  from atum.account_memberships candidate
  where candidate.id = expected_membership_id
  for update;

  if membership.id is null then
    raise exception 'account_membership_not_found' using errcode = '22023';
  end if;

  select candidate.* into receipt
  from atum_private.account_membership_delete_receipts candidate
  where candidate.membership_id = membership.id
  for update;

  if membership.status = 'deleted' and membership.user_id is null then
    if receipt.membership_id is null then
      raise exception 'account_membership_retire_delete_ambiguous' using errcode = '55000';
    end if;
    supplied_retry_digest := extensions.digest(
      receipt.verification_salt
      || uuid_send(target_user_id)
      || int4send(octet_length(convert_to(stable_idempotency_key, 'UTF8')))
      || convert_to(stable_idempotency_key, 'UTF8'),
      'sha256'
    );
    if supplied_retry_digest is distinct from receipt.verification_digest then
      raise exception 'account_membership_retire_delete_retry_mismatch' using errcode = '22023';
    end if;
    if exists (select 1 from auth.users account where account.id = target_user_id) then
      raise exception 'account_membership_retire_delete_ambiguous' using errcode = '55000';
    end if;
    return query select membership.id, 'already_deleted'::text, false;
    return;
  end if;

  if membership.user_id is distinct from target_user_id then
    raise exception 'account_membership_confirmation_mismatch' using errcode = '22023';
  end if;
  if receipt.membership_id is not null then
    raise exception 'account_membership_retire_delete_ambiguous' using errcode = '55000';
  end if;

  select account.id into locked_auth_user_id
  from auth.users account
  where account.id = target_user_id
  for update;
  if locked_auth_user_id is null then
    raise exception 'account_membership_auth_user_missing' using errcode = '22023';
  end if;

  perform atum_private.retire_account_membership(
    target_user_id, reason_code, stable_idempotency_key
  );

  receipt_salt := extensions.gen_random_bytes(32);
  insert into atum_private.account_membership_delete_receipts (
    membership_id, verification_salt, verification_digest
  ) values (
    membership.id,
    receipt_salt,
    extensions.digest(
      receipt_salt
      || uuid_send(target_user_id)
      || int4send(octet_length(convert_to(stable_idempotency_key, 'UTF8')))
      || convert_to(stable_idempotency_key, 'UTF8'),
      'sha256'
    )
  );

  delete from auth.users account where account.id = target_user_id;
  get diagnostics deleted_user_count = row_count;
  if deleted_user_count <> 1 then
    raise exception 'account_membership_auth_delete_failed' using errcode = '55000';
  end if;

  return query select membership.id, 'retired_and_deleted'::text, true;
end;
$$;

revoke all on function atum_private.operator_retire_and_delete_account_membership(uuid,uuid,text,text)
  from public, anon, authenticated, service_role;
