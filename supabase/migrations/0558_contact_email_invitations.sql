-- 0558 Personal "join Atum" email invitations (owner 2026-11-25: "Add contacts").
--
-- A person adds a contact by @handle or email. An email with no Atum account gets an invitation
-- to sign up; accepting it (opening the link once signed in) connects the two as contacts, which
-- on Matrix means the invitee's app opens the direct chat with the inviter.
--
-- Reused from the Team Space email invitation pipeline (0367/0408/0410), not rebuilt:
--   * the Shell's email fingerprint, AES-GCM sealing (ATUM_MATRIX_COMPANY_EMAIL_INVITATION_KEY) and
--     bearer digest (ATUM_MATRIX_COMPANY_INVITE_LINK_PEPPER);
--   * the at-most-once SES cron sender (claim -> begin marker -> send -> finish) and its outcomes;
--   * the public /j#<token> landing and the atum://join/<token> app hand-off.
-- What is new is only the personal ledger: one invitation row per (inviter, address) and its own
-- outbox. No company, membership or MAS state is read or written. Binding is by bearer possession
-- (the link), never by email ownership, so no verified-email provenance is needed.
--
-- Rollback: supabase/rollbacks/0558_contact_email_invitations.down.sql.
begin;
set local lock_timeout='5s';

create table atum_private.contact_invitations (
  id uuid primary key,
  inviter uuid not null references atum.principals(id),
  request uuid not null,
  email_fingerprint bytea not null check(octet_length(email_fingerprint)=32),
  fingerprint_key_version smallint not null check(fingerprint_key_version between 1 and 255),
  token_digest text not null unique check(token_digest ~ '^[0-9a-f]{64}$'),
  locale text not null check(locale in ('vi','en')),
  expires_at timestamptz not null,
  claimed_by uuid references atum.principals(id),
  claimed_at timestamptz,
  terminal_at timestamptz,
  created_at timestamptz not null default clock_timestamp(),
  unique(inviter,request),
  check((claimed_by is null)=(claimed_at is null)),
  check(claimed_by is distinct from inviter)
);
-- One live invitation per inviter and address: a repeat answers the same invitation, no new mail.
create unique index contact_invitations_one_live
  on atum_private.contact_invitations(inviter,email_fingerprint,fingerprint_key_version)
  where claimed_at is null and terminal_at is null;
create index contact_invitations_inviter_budget on atum_private.contact_invitations(inviter,created_at desc);
create index contact_invitations_target_budget
  on atum_private.contact_invitations(email_fingerprint,fingerprint_key_version,created_at desc);

create table atum_private.contact_invitation_outbox (
  id uuid primary key default gen_random_uuid(),
  invitation uuid not null unique references atum_private.contact_invitations(id),
  recipient_ciphertext bytea,
  token_ciphertext bytea,
  state text not null default 'queued' check(state in ('queued','sending','sent','failed','cancelled')),
  failure text check(failure in ('rejected','exhausted','unconfirmed')),
  attempts integer not null default 0 check(attempts>=0),
  due_at timestamptz not null default clock_timestamp(),
  lease_owner uuid,
  lease_until timestamptz,
  message_id text check(message_id ~ '^[A-Za-z0-9._=+-]{1,128}$'),
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  -- Sealed values live only while a send can still happen.
  check((state in ('queued','sending'))=(recipient_ciphertext is not null and token_ciphertext is not null)),
  check((state='failed')=(failure is not null))
);
create index contact_invitation_outbox_due on atum_private.contact_invitation_outbox(due_at)
  where state in ('queued','sending');

alter table atum_private.contact_invitations enable row level security;
alter table atum_private.contact_invitation_outbox enable row level security;
revoke all on atum_private.contact_invitations,atum_private.contact_invitation_outbox
  from public,anon,authenticated,service_role;

-- Budgets, the same numbers as Team Space invitations: an inviter keeps at most 20 live links and
-- creates at most 20 a day; one address receives at most 3 invitations a day and 1 an hour.
create function atum.contact_invitation_create(
  p_actor uuid,p_request uuid,p_email_fingerprint bytea,p_fingerprint_key_version integer,
  p_token_digest text,p_recipient_ciphertext bytea,p_token_ciphertext bytea,p_locale text
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_row atum_private.contact_invitations; v_now timestamptz:=clock_timestamp(); v_wait integer;
begin
  if p_actor is null or p_request is null or p_email_fingerprint is null or octet_length(p_email_fingerprint)<>32
    or p_fingerprint_key_version is null or p_token_digest is null or p_token_digest !~ '^[0-9a-f]{64}$'
    or p_recipient_ciphertext is null or p_token_ciphertext is null or p_locale not in ('vi','en') then
    raise exception 'contact_invitation_invalid' using errcode='22023';
  end if;
  -- One person at a time: budgets are read and written under the inviter's lock.
  perform 1 from atum.principals where id=p_actor for update;
  if not found then raise exception 'matrix_denied' using errcode='42501'; end if;

  select * into v_row from atum_private.contact_invitations where inviter=p_actor and request=p_request;
  if found then
    return jsonb_build_object('schemaVersion',1,'state','queued','invitationId',v_row.id,
      'expiresAt',floor(extract(epoch from v_row.expires_at))::bigint,'replayed',true);
  end if;

  -- An expired live row is retired first, so it neither blocks a fresh invitation nor stays claimable.
  update atum_private.contact_invitations set terminal_at=v_now
    where inviter=p_actor and email_fingerprint=p_email_fingerprint
      and fingerprint_key_version=p_fingerprint_key_version
      and claimed_at is null and terminal_at is null and expires_at<=v_now;
  update atum_private.contact_invitation_outbox o set state='cancelled',recipient_ciphertext=null,
      token_ciphertext=null,lease_owner=null,lease_until=null,updated_at=v_now
    from atum_private.contact_invitations i
    where o.invitation=i.id and i.terminal_at=v_now and o.state='queued';

  select * into v_row from atum_private.contact_invitations
    where inviter=p_actor and email_fingerprint=p_email_fingerprint
      and fingerprint_key_version=p_fingerprint_key_version and claimed_at is null and terminal_at is null;
  if found then
    return jsonb_build_object('schemaVersion',1,'state','queued','invitationId',v_row.id,
      'expiresAt',floor(extract(epoch from v_row.expires_at))::bigint,'replayed',true);
  end if;

  if (select count(*) from atum_private.contact_invitations where inviter=p_actor
        and claimed_at is null and terminal_at is null)>=20
    or (select count(*) from atum_private.contact_invitations where inviter=p_actor
        and created_at>v_now-interval '1 day')>=20 then
    return jsonb_build_object('schemaVersion',1,'state','limited','retryAfterSeconds',3600);
  end if;
  select ceil(extract(epoch from (max(created_at)+interval '1 hour'-v_now)))::integer into v_wait
    from atum_private.contact_invitations
    where email_fingerprint=p_email_fingerprint and fingerprint_key_version=p_fingerprint_key_version
      and created_at>v_now-interval '1 hour';
  if v_wait is null and (select count(*) from atum_private.contact_invitations
      where email_fingerprint=p_email_fingerprint and fingerprint_key_version=p_fingerprint_key_version
        and created_at>v_now-interval '1 day')>=3 then
    v_wait:=3600;
  end if;
  if v_wait is not null then
    return jsonb_build_object('schemaVersion',1,'state','limited','retryAfterSeconds',greatest(v_wait,1));
  end if;

  insert into atum_private.contact_invitations
    (id,inviter,request,email_fingerprint,fingerprint_key_version,token_digest,locale,expires_at)
    values (gen_random_uuid(),p_actor,p_request,p_email_fingerprint,p_fingerprint_key_version,
      p_token_digest,p_locale,v_now+interval '14 days')
    returning * into v_row;
  insert into atum_private.contact_invitation_outbox(invitation,recipient_ciphertext,token_ciphertext)
    values (v_row.id,p_recipient_ciphertext,p_token_ciphertext);
  return jsonb_build_object('schemaVersion',1,'state','queued','invitationId',v_row.id,
    'expiresAt',floor(extract(epoch from v_row.expires_at))::bigint,'replayed',false);
end $$;

-- What the public /j page may learn: a live contact invitation, or nothing.
create function atum.contact_invitation_landing(p_token_digest text) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('schemaVersion',1,'kind',
    case when exists(select 1 from atum_private.contact_invitations
      where token_digest=p_token_digest and terminal_at is null and expires_at>clock_timestamp())
    then 'contact' else 'unavailable' end)
$$;

-- The signed-in invitee accepts. Idempotent for the same person; a link is one person's.
create function atum.contact_invitation_accept(p_actor uuid,p_token_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_row atum_private.contact_invitations; v_inviter text; v_now timestamptz:=clock_timestamp();
begin
  if p_actor is null or p_token_digest is null or p_token_digest !~ '^[0-9a-f]{64}$' then
    raise exception 'contact_invitation_invalid' using errcode='22023';
  end if;
  select * into v_row from atum_private.contact_invitations where token_digest=p_token_digest for update;
  if not found or (v_row.claimed_by is not null and v_row.claimed_by<>p_actor) then
    return jsonb_build_object('schemaVersion',1,'state','unavailable');
  end if;
  if v_row.inviter=p_actor then
    return jsonb_build_object('schemaVersion',1,'state','self');
  end if;
  select matrix_user into v_inviter from atum_private.human_matrix_users where principal=v_row.inviter;
  if v_inviter is null then
    return jsonb_build_object('schemaVersion',1,'state','unavailable');
  end if;
  if v_row.claimed_by=p_actor then
    return jsonb_build_object('schemaVersion',1,'state','accepted','inviterMatrixUser',v_inviter,'replayed',true);
  end if;
  if v_row.terminal_at is not null or v_row.expires_at<=v_now then
    return jsonb_build_object('schemaVersion',1,'state','unavailable');
  end if;
  update atum_private.contact_invitations set claimed_by=p_actor,claimed_at=v_now where id=v_row.id;
  -- Accepted before its mail went out (a shared link): the mail is no longer needed.
  update atum_private.contact_invitation_outbox set state='cancelled',recipient_ciphertext=null,
      token_ciphertext=null,lease_owner=null,lease_until=null,updated_at=v_now
    where invitation=v_row.id and state='queued';
  return jsonb_build_object('schemaVersion',1,'state','accepted','inviterMatrixUser',v_inviter,'replayed',false);
end $$;

-- ── Delivery: the same at-most-once protocol as company_email_invitation_deliver_* ──────────
create function atum.contact_invitation_deliver_claim(p_worker uuid,p_limit integer) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_now timestamptz:=clock_timestamp(); v_items jsonb;
begin
  if p_worker is null or p_limit is null or p_limit not between 1 and 50 then
    raise exception 'contact_invitation_invalid' using errcode='22023';
  end if;
  -- A worker that died after its begin marker: the provider may have accepted, so never resend.
  update atum_private.contact_invitation_outbox set state='failed',failure='unconfirmed',
      recipient_ciphertext=null,token_ciphertext=null,lease_owner=null,lease_until=null,updated_at=v_now
    where state='sending' and lease_until<v_now;
  -- Invitations no longer live need no mail.
  update atum_private.contact_invitation_outbox o set state='cancelled',recipient_ciphertext=null,
      token_ciphertext=null,lease_owner=null,lease_until=null,updated_at=v_now
    from atum_private.contact_invitations i
    where o.invitation=i.id and o.state='queued'
      and (i.claimed_at is not null or i.terminal_at is not null or i.expires_at<=v_now);
  with picked as (
    select o.id from atum_private.contact_invitation_outbox o
      where o.state='queued' and o.due_at<=v_now and (o.lease_until is null or o.lease_until<v_now)
      order by o.due_at limit p_limit for update skip locked
  ), leased as (
    update atum_private.contact_invitation_outbox o set lease_owner=p_worker,
        lease_until=v_now+interval '2 minutes',updated_at=v_now
      from picked where o.id=picked.id returning o.*
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'outboxId',l.id,'kind','contact','locale',i.locale,
      'inviterName',coalesce((select '@'||a.handle from atum_private.aliases a
        where a.principal=i.inviter and a.state='assigned' limit 1),''),
      'expiresAt',floor(extract(epoch from i.expires_at))::bigint,
      'recipientCiphertext',l.recipient_ciphertext,'tokenCiphertext',l.token_ciphertext) order by l.due_at),'[]'::jsonb)
    into v_items
    from leased l join atum_private.contact_invitations i on i.id=l.invitation;
  return jsonb_build_object('schemaVersion',1,'items',v_items);
end $$;

create function atum.contact_invitation_deliver_begin(p_worker uuid,p_outbox uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_now timestamptz:=clock_timestamp();
begin
  -- The invitation is locked first (accept's order), so an acceptance either lands before the
  -- marker (nothing is sent) or after it.
  perform 1 from atum_private.contact_invitations i join atum_private.contact_invitation_outbox o
    on o.invitation=i.id where o.id=p_outbox for update of i;
  update atum_private.contact_invitation_outbox o set state='sending',attempts=o.attempts+1,
      lease_until=v_now+interval '2 minutes',updated_at=v_now
    from atum_private.contact_invitations i
    where o.id=p_outbox and o.invitation=i.id and o.state='queued' and o.lease_owner=p_worker
      and o.lease_until>=v_now and i.claimed_at is null and i.terminal_at is null and i.expires_at>v_now;
  return found;
end $$;

create function atum.contact_invitation_deliver_finish(p_worker uuid,p_outbox uuid,p_outcome jsonb) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_now timestamptz:=clock_timestamp(); v_result text:=p_outcome->>'result';
  v_row atum_private.contact_invitation_outbox;
begin
  select * into v_row from atum_private.contact_invitation_outbox where id=p_outbox and lease_owner=p_worker for update;
  if not found then return; end if;
  if v_result='defer' and v_row.state='queued' then
    -- The sealed values could not be opened: nothing was sent, keep them for a fixed key.
    update atum_private.contact_invitation_outbox set lease_owner=null,lease_until=null,
        due_at=v_now+interval '5 minutes',updated_at=v_now where id=p_outbox;
  elsif v_row.state<>'sending' then
    return;
  elsif v_result='sent' and (p_outcome->>'messageId') ~ '^[A-Za-z0-9._=+-]{1,128}$' then
    update atum_private.contact_invitation_outbox set state='sent',message_id=p_outcome->>'messageId',
        recipient_ciphertext=null,token_ciphertext=null,lease_owner=null,lease_until=null,updated_at=v_now
      where id=p_outbox;
  elsif v_result='retry' and v_row.attempts<5 then
    update atum_private.contact_invitation_outbox set state='queued',lease_owner=null,lease_until=null,
        due_at=v_now+(array[interval '1 minute',interval '5 minutes',interval '30 minutes',interval '2 hours'])[v_row.attempts],
        updated_at=v_now where id=p_outbox;
  else
    update atum_private.contact_invitation_outbox set state='failed',
        failure=case when v_result='retry' then 'exhausted' when v_result='rejected' then 'rejected' else 'unconfirmed' end,
        recipient_ciphertext=null,token_ciphertext=null,lease_owner=null,lease_until=null,updated_at=v_now
      where id=p_outbox;
  end if;
end $$;

revoke all on function
  atum.contact_invitation_create(uuid,uuid,bytea,integer,text,bytea,bytea,text),
  atum.contact_invitation_landing(text),
  atum.contact_invitation_accept(uuid,text),
  atum.contact_invitation_deliver_claim(uuid,integer),
  atum.contact_invitation_deliver_begin(uuid,uuid),
  atum.contact_invitation_deliver_finish(uuid,uuid,jsonb)
  from public,anon,authenticated;
grant execute on function
  atum.contact_invitation_create(uuid,uuid,bytea,integer,text,bytea,bytea,text),
  atum.contact_invitation_landing(text),
  atum.contact_invitation_accept(uuid,text),
  atum.contact_invitation_deliver_claim(uuid,integer),
  atum.contact_invitation_deliver_begin(uuid,uuid),
  atum.contact_invitation_deliver_finish(uuid,uuid,jsonb)
  to service_role;
commit;
