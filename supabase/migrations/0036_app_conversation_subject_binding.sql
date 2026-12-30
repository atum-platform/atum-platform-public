-- Subject binding for app-facing conversation creation.
--
-- `0035` bound the *subject* of an app-facing shared-memory write to a
-- relationship: an app may write for a user only when the app is a `specialist`
-- participant of a conversation in which that user is a `user` participant.
-- The binding was defeated by a sibling endpoint on the same credential class.
--
-- `POST /api/platform/messages` accepts an optional `conversation_id`. When it
-- is supplied the route verifies both participants and fails closed. When it is
-- omitted the route called `atum.ensure_specialist_conversation(owner_id =>
-- body.user_id, ...)` with a **client-supplied** subject and no relationship
-- check at all -- minting the conversation *and* the specialist+user
-- participant pair. An app credential holding `messages.write` + `memory.write`
-- could therefore: (1) post a message naming any user with no `conversation_id`,
-- manufacturing the participant pair, then (2) promote memory for that user,
-- because the pair it had just created satisfied
-- `atum.app_memory_subject_is_bound`. Two steps, full bypass, same defect class
-- as `0035` itself: a client-supplied subject acted on without a relationship
-- check, violating standing rule 1 in `PLAN-OF-RECORD.md` §6.
--
-- Two fences land here, so the bypass fails at BOTH steps and neither fence
-- depends on a route remembering to call the other.
--
-- Fence 1 -- an app may not mint a conversation for a subject it has no
-- user-authored relationship to. `atum.ensure_app_specialist_conversation` is
-- the only app-facing minting path, it derives the specialist slug from the
-- authenticated app id (the app cannot name another app), and it refuses before
-- touching any subject-scoped row.
--
-- Fence 2 -- a conversation minted by an app is recorded as app-origin and is
-- **non-authorizing**: it does not, by itself, satisfy the memory binding. So
-- even if some future caller finds another way to mint a participant pair, the
-- brain stays closed. `atum.app_memory_subject_is_bound` is rewritten to
-- require positive, user-authored evidence rather than the mere existence of a
-- participant pair.
--
-- What is deliberately NOT done, per the standing owner ruling (power >
-- control, §6 rule 7): nothing here touches the assistant. Trợ lý writes notes
-- for a **server-resolved** owner (`troly-adapter.ts:226`) and `/api/mention`
-- runs in group conversations that carry no specialist participant. Neither
-- path passes through these functions. This is an app-facing trust boundary
-- only.

-- ---------------------------------------------------------------------------
-- Conversation origin ledger
-- ---------------------------------------------------------------------------
-- Server-owned provenance for specialist conversations: who caused the row to
-- exist. Absence of a row means "created before this migration", which is
-- treated as user-origin -- every pre-existing specialist conversation in this
-- lineage was minted either by the user-authenticated `POST /api/conversations`
-- or by `atum.decide_introduction` (a user accepting an introduction). Stated
-- plainly: a conversation created by the vulnerable `else` branch during the
-- window before this migration is also unmarked and would read as user-origin.
-- Production is at `0026` and never had the route; nonproduction is reset from
-- migrations, so there is no such row to repair here. Going forward the mark is
-- exact, because the app-facing path is the only unprivileged minting path and
-- it always records itself.
create table atum.conversation_origins (
  conversation_id uuid primary key
    references atum.conversations (id) on delete cascade,
  origin text not null check (origin in ('user', 'app')),
  origin_app_id uuid references atum.apps (id) on delete restrict,
  created_at timestamptz not null default now(),
  constraint conversation_origins_app_origin_has_app
    check ((origin = 'app') = (origin_app_id is not null))
);

comment on table atum.conversation_origins is
  'Server-written provenance for specialist conversations. origin = app marks a conversation an application minted for a subject; such a conversation does not by itself authorize an app-supplied memory subject.';

alter table atum.conversation_origins enable row level security;
revoke all on atum.conversation_origins from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- User-authored relationship evidence
-- ---------------------------------------------------------------------------
-- Every disjunct below is something only the *user* can cause. None of them is
-- reachable with an app credential, which is what makes this non-circular: an
-- app cannot manufacture its own authority.
create function atum.app_subject_relationship_is_authorized(
  target_app_id uuid,
  target_user_id uuid
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select target_app_id is not null
    and target_user_id is not null
    and exists (
      select 1
      from atum.apps app
      where app.id = target_app_id
        and app.status = 'active'
        and (
          -- (i) The user opened the conversation themselves: a conversation
          -- between this subject and this app that the app did not mint.
          exists (
            select 1
            from atum.conversations conversation
            left join atum.conversation_origins origin
              on origin.conversation_id = conversation.id
            where conversation.user_id = target_user_id
              and conversation.specialist = app.slug
              and coalesce(origin.origin, 'user') = 'user'
          )
          -- (ii) The user actually spoke to the app. This is what makes an
          -- app-origin bootstrap thread become a real relationship: the moment
          -- the subject replies in it, the app is bound.
          or exists (
            select 1
            from atum.conversation_participants app_participant
            join atum.conversation_participants subject_participant
              on subject_participant.conversation_id = app_participant.conversation_id
              and subject_participant.participant_type = 'user'
              and subject_participant.user_id = target_user_id
            join atum.messages message
              on message.conversation_id = app_participant.conversation_id
              and message.sender_type = 'user'
              and message.sender_id = target_user_id::text
            where app_participant.participant_type = 'specialist'
              and app_participant.specialist = app.slug
          )
          -- (iii) The user declared interest in the app from the shell.
          or exists (
            select 1 from atum.specialist_interest interest
            where interest.user_id = target_user_id
              and interest.specialist = app.slug
          )
          -- (iv) The user installed the app. Canonically the right concept and
          -- the intended long-term signal; dormant today by design (0027/0028),
          -- so it is included but never the only disjunct.
          or exists (
            select 1 from atum.app_installations installation
            where installation.app_id = app.id
              and installation.user_id = target_user_id
              and installation.status = 'active'
          )
          -- (v) The user accepted an introduction to this app. Keeps
          -- `atum.decide_introduction` working without rewriting it.
          or exists (
            select 1 from atum.introductions introduction
            where introduction.user_id = target_user_id
              and introduction.to_app_id = app.id
              and introduction.status = 'accepted'
          )
        )
    );
$$;

comment on function atum.app_subject_relationship_is_authorized(uuid, uuid) is
  'True when the subject has themselves authorized a relationship with the app: opened the conversation, spoke in it, declared interest, installed the app, or accepted an introduction. None of these is reachable with an app credential.';

-- ---------------------------------------------------------------------------
-- Fence 1: the only app-facing conversation minting path
-- ---------------------------------------------------------------------------
create function atum.ensure_app_specialist_conversation(
  writer_app_id uuid,
  subject_user_id uuid
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  writer atum.apps%rowtype;
  existing_id uuid;
  result_id uuid;
begin
  select * into writer from atum.apps app
  where app.id = writer_app_id and app.status = 'active';
  if writer.id is null then
    raise exception 'unauthorized_conversation_app' using errcode = '42501';
  end if;

  -- Fail closed before any statement that could touch a subject-scoped row or
  -- an `auth.users` foreign key. The identical error is raised whether the
  -- subject does not exist or exists without a relationship, so the endpoint
  -- cannot be used to enumerate users -- including via the timing-free
  -- difference between "foreign key violation" and "created".
  if not atum.app_subject_relationship_is_authorized(writer.id, subject_user_id) then
    raise exception 'app_conversation_not_authorized' using errcode = '42501';
  end if;

  select conversation.id into existing_id
  from atum.conversations conversation
  where conversation.user_id = subject_user_id
    and conversation.specialist = writer.slug;

  result_id := atum.ensure_specialist_conversation(
    subject_user_id, writer.slug, writer.display_name
  );

  -- Only a row this call actually created is marked app-origin. A conversation
  -- the user already opened keeps its (absent or 'user') origin.
  if existing_id is null then
    insert into atum.conversation_origins (conversation_id, origin, origin_app_id)
    values (result_id, 'app', writer.id)
    on conflict (conversation_id) do nothing;
  end if;

  return result_id;
end;
$$;

comment on function atum.ensure_app_specialist_conversation(uuid, uuid) is
  'App-facing specialist-conversation bootstrap. Derives the specialist slug from the authenticated app, refuses any subject the user has not authorized, and marks a conversation it mints as app-origin so the mint cannot become memory authority.';

-- ---------------------------------------------------------------------------
-- The user-authenticated minting path
-- ---------------------------------------------------------------------------
-- Identical behavior to the raw function plus explicit user-origin provenance.
-- `owner_id` must be resolved server-side from an authenticated session; the
-- raw minter is revoked from `service_role` below so this and the gated app
-- wrapper are the only minting entrypoints any route can reach.
create function atum.ensure_user_specialist_conversation(
  owner_id uuid,
  specialist_id text,
  specialist_name text
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  result_id uuid;
begin
  result_id := atum.ensure_specialist_conversation(owner_id, specialist_id, specialist_name);
  insert into atum.conversation_origins (conversation_id, origin, origin_app_id)
  values (result_id, 'user', null)
  on conflict (conversation_id) do nothing;
  return result_id;
end;
$$;

comment on function atum.ensure_user_specialist_conversation(uuid, text, text) is
  'User-authenticated specialist-conversation creation. owner_id must come from a verified session, never from a request body.';

-- ---------------------------------------------------------------------------
-- Fence 2: the memory binding no longer trusts a bare participant pair
-- ---------------------------------------------------------------------------
-- `0035` bound on conversation membership alone. Membership is now provably
-- forgeable by an app (that is the bug this migration closes), so membership is
-- kept as a necessary condition and user-authored authority is added as a
-- second, independent one. Rewritten rather than dropped so
-- `atum.promote_app_memory_entry` picks the change up with no further edit and
-- every existing caller is fenced at once.
create or replace function atum.app_memory_subject_is_bound(
  target_app_id uuid,
  target_user_id uuid
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select target_app_id is not null
    and target_user_id is not null
    and exists (
      select 1
      from atum.apps app
      join atum.conversation_participants app_participant
        on app_participant.participant_type = 'specialist'
        and app_participant.specialist = app.slug
      join atum.conversation_participants subject_participant
        on subject_participant.conversation_id = app_participant.conversation_id
        and subject_participant.participant_type = 'user'
        and subject_participant.user_id = target_user_id
      where app.id = target_app_id
        and app.status = 'active'
    )
    and atum.app_subject_relationship_is_authorized(target_app_id, target_user_id);
$$;

comment on function atum.app_memory_subject_is_bound(uuid, uuid) is
  'True when the app shares a conversation with the subject AND the subject has themselves authorized the relationship. A conversation an app minted for the subject does not on its own satisfy this.';

-- ---------------------------------------------------------------------------
-- Grants
-- ---------------------------------------------------------------------------
-- The raw minter loses `service_role`, which is the role every route reaches
-- the database through. After this migration no request path can mint a
-- specialist conversation without passing one of the two wrappers above;
-- `atum.decide_introduction` still reaches it because a `security definer`
-- function runs as its owner.
revoke all on function atum.ensure_specialist_conversation(uuid, text, text)
  from public, anon, authenticated, service_role;

revoke all on function atum.app_subject_relationship_is_authorized(uuid, uuid)
  from public, anon, authenticated;
revoke all on function atum.ensure_app_specialist_conversation(uuid, uuid)
  from public, anon, authenticated;
revoke all on function atum.ensure_user_specialist_conversation(uuid, text, text)
  from public, anon, authenticated;

grant execute on function atum.app_subject_relationship_is_authorized(uuid, uuid) to service_role;
grant execute on function atum.ensure_app_specialist_conversation(uuid, uuid) to service_role;
grant execute on function atum.ensure_user_specialist_conversation(uuid, text, text) to service_role;
