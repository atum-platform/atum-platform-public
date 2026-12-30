-- 0408: Team Space email-invitation delivery state, lease/send/finish authority,
-- a creator-readable mail status, and a content-free landing lookup for /j.
--
-- 0367 queued an encrypted outbox row but had no sender. This adds the state a
-- sender needs (sent / failed, lease, attempt marker, provider message id) and
-- the private service-role RPCs the Shell cron worker calls:
--   claim  -> lease queued rows, validate they are still worth sending
--   begin  -> durable "about to call the provider" marker (the idempotency fence)
--   finish -> record sent / retry / rejected / unconfirmed
--
-- Idempotency: at-most-once per attempt. `begin` is committed before the
-- provider call; a lease that expires after `begin` with no `finish` is an
-- unknown outcome and becomes `failed/unconfirmed`; it is never resent.
--
-- Account existence stays hidden: an invitation for an existing verified
-- account queues a token-free `notice` row, so the status read, the budget
-- and the timing look the same for both branches. A repeat request for an
-- address that already has a pending invitation (or a membership) in the
-- inviter's own company is answered like the unknown-address repeat: accepted,
-- nothing new queued. Anything the 0406 body refuses for a reason outside that
-- company (capacity elsewhere, a full roster) runs the unknown-address path.
--
-- Lock order is the authority mutations' order everywhere: company -> subject (invite link or
-- directory invitation) -> outbox row. `begin` takes the same order (share locks on the company and
-- subject, then the outbox row) so a cancel/revoke/claim/retirement either commits before begin's
-- revalidation or waits until begin's marker is committed. Paths that already hold an outbox row
-- (claim, finish) never wait for a company/subject lock: they skip it and rely on reconciliation.
-- The create wrapper calls the 0406 body first, as 0367 did.
-- Rollback: supabase/rollbacks/0408_team_space_email_invite_delivery.down.sql.
begin;
set local lock_timeout='10s';

do $$ begin
  if to_regclass('atum_private.company_email_invitation_outbox') is null
    or to_regprocedure('atum.company_email_invitation_create(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text)') is null
    or to_regprocedure('atum_private.company_can_invite(uuid,uuid)') is null
    or to_regclass('atum_private.company_invitation_attempts') is null then
    raise exception '0408 requires the 0367 outbox and the 0406 invite policy';
  end if;
end $$;

-- Replace the two 0367 state checks (names are auto-generated) with named ones.
do $$ declare c record; begin
  for c in select conname from pg_constraint
    where conrelid='atum_private.company_email_invitation_outbox'::regclass and contype='c'
      and pg_get_constraintdef(oid) ~ '\mstate\M' loop
    execute format('alter table atum_private.company_email_invitation_outbox drop constraint %I',c.conname);
  end loop;
end $$;

alter table atum_private.company_email_invitation_outbox
  add column kind text not null default 'invite' check(kind in ('invite','notice')),
  add column directory_invitation uuid references atum_private.company_invitation_attempts(id),
  add column lease_owner uuid,
  add column attempt_started_at timestamptz,
  add column sent_at timestamptz,
  add column provider_message_id text check(provider_message_id ~ '^[A-Za-z0-9._=+-]{1,128}$'),
  add column failure_code text check(failure_code in ('rejected','exhausted','unconfirmed'));
alter table atum_private.company_email_invitation_outbox alter column invitation drop not null;

alter table atum_private.company_email_invitation_outbox
  add constraint company_email_outbox_state check(state in ('queued','sent','failed','cancelled')),
  add constraint company_email_outbox_recipient check((state='queued')=(recipient_ciphertext is not null)),
  add constraint company_email_outbox_token check(
    (kind='invite' and (state='queued')=(token_ciphertext is not null))
    or (kind='notice' and token_ciphertext is null)),
  add constraint company_email_outbox_subject check(
    (kind='invite' and invitation is not null and directory_invitation is null)
    or (kind='notice' and invitation is null and directory_invitation is not null)),
  add constraint company_email_outbox_sent check(state<>'sent' or (sent_at is not null and provider_message_id is not null)),
  add constraint company_email_outbox_failed check((state='failed')=(failure_code is not null)),
  add constraint company_email_outbox_notice_unique unique(directory_invitation,delivery_generation);
create index company_email_invitation_outbox_due
  on atum_private.company_email_invitation_outbox(due_at,id) where state='queued';

-- A terminal send failure frees the one-live-invite slot so the inviter can retry
-- with a fresh invitation (the 0367 target budget still applies).
-- Lock order: revoke/claim take company -> link -> outbox, while the callers of this helper
-- (claim, finish) already hold the outbox row. Waiting for the link here would invert that order,
-- so the link is taken with SKIP LOCKED: this never waits and cannot deadlock. If a concurrent
-- transaction holds the link and later rolls back, the link stays live while its mail is failed;
-- that is repaired durably by company_email_invite_reconcile (below), which runs at every claim
-- sweep and before the create wrapper reuses a live link.
create function atum_private.company_email_outbox_fail(p_outbox uuid,p_code text) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_row atum_private.company_email_invitation_outbox;
begin
  update atum_private.company_email_invitation_outbox
    set state='failed',failure_code=p_code,recipient_ciphertext=null,token_ciphertext=null,
      lease_owner=null,lease_until=null,updated_at=clock_timestamp()
    where id=p_outbox and state='queued' returning * into v_row;
  if found and v_row.kind='invite' then
    perform 1 from atum_private.company_invite_links
      where id=v_row.invitation and claimed_at is null and terminal_at is null for update skip locked;
    if found then
      update atum_private.company_invite_links set terminal_at=clock_timestamp()
        where id=v_row.invitation and claimed_at is null and terminal_at is null;
    end if;
  end if;
end $$;

-- Durable repair for the skipped case above: a live email link whose mail has failed is terminated.
-- Called with no outbox row held (claim sweep), links are taken with SKIP LOCKED so a link being
-- revoked or claimed right now is simply picked up by the next sweep.
create function atum_private.company_email_invite_reconcile(p_limit integer) returns integer
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_count integer;
begin
  with stuck as (
    select l.id from atum_private.company_invite_links l
      where l.binding_kind='email' and l.claimed_at is null and l.revoked_at is null and l.terminal_at is null
        and exists(select 1 from atum_private.company_email_invitation_outbox o
          where o.invitation=l.id and o.state='failed')
      order by l.created_at limit p_limit for update of l skip locked)
  update atum_private.company_invite_links l set terminal_at=clock_timestamp()
    from stuck where l.id=stuck.id;
  get diagnostics v_count=row_count;
  return v_count;
end $$;

create function atum_private.company_email_outbox_cancel(p_outbox uuid) returns void
language sql security definer set search_path=pg_catalog,pg_temp as $$
  update atum_private.company_email_invitation_outbox
    set state='cancelled',recipient_ciphertext=null,token_ciphertext=null,
      lease_owner=null,lease_until=null,updated_at=clock_timestamp()
    where id=p_outbox and state='queued'
$$;

-- One validity rule for "is this queued mail still worth sending", shared by claim and begin so
-- the two cannot drift. Zero rows = not worth sending. Reads without locking the subject rows
-- (the caller holds the outbox row), so it cannot invert the link-before-outbox lock order.
create function atum_private.company_email_outbox_live(p_kind text,p_invitation uuid,p_directory uuid)
returns table(company_name text,expires_at timestamptz)
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select w.display_name,x.expires_at from (
    select l.company,l.expires_at from atum_private.company_invite_links l
      where p_kind='invite' and l.id=p_invitation and l.claimed_at is null and l.revoked_at is null
        and l.terminal_at is null and l.expires_at>clock_timestamp() and l.uses<l.max_uses
    union all
    select a.company,a.expires_at from atum_private.company_invitation_attempts a
      where p_kind='notice' and a.id=p_directory and a.state='pending' and a.expires_at>clock_timestamp()
  ) x join atum_private.company_workspaces w on w.principal=x.company and w.retired_at is null
$$;

create function atum.company_email_invitation_deliver_claim(p_worker uuid,p_limit integer) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_row atum_private.company_email_invitation_outbox; v_items jsonb:='[]'::jsonb;
  v_expires timestamptz; v_name text;
begin
  if p_worker is null or p_limit is null or p_limit not between 1 and 20 then raise exception 'matrix_invalid'; end if;
  perform atum_private.company_email_invite_reconcile(50);
  for v_row in
    select * from atum_private.company_email_invitation_outbox
      where state='queued' and due_at<=clock_timestamp()
        and (lease_until is null or lease_until<=clock_timestamp())
      order by due_at,id limit p_limit for update skip locked
  loop
    if v_row.attempt_started_at is not null then
      -- A previous attempt reached the provider boundary and never reported back.
      perform atum_private.company_email_outbox_fail(v_row.id,'unconfirmed');
      continue;
    end if;
    select l.company_name,l.expires_at into v_name,v_expires
      from atum_private.company_email_outbox_live(v_row.kind,v_row.invitation,v_row.directory_invitation) l;
    if not found then perform atum_private.company_email_outbox_cancel(v_row.id); continue; end if;
    update atum_private.company_email_invitation_outbox
      set lease_owner=p_worker,lease_until=clock_timestamp()+interval '2 minutes',
        attempts=attempts+1,updated_at=clock_timestamp()
      where id=v_row.id;
    v_items:=v_items||jsonb_build_array(jsonb_build_object(
      'outboxId',v_row.id,'kind',v_row.kind,'locale',v_row.locale,'companyName',v_name,
      'expiresAt',extract(epoch from v_expires)::bigint,
      'recipientCiphertext','\x'||encode(v_row.recipient_ciphertext,'hex'),
      'tokenCiphertext',case when v_row.token_ciphertext is null then null
        else '\x'||encode(v_row.token_ciphertext,'hex') end));
  end loop;
  return jsonb_build_object('schemaVersion',1,'items',v_items);
end $$;

-- `begin` re-checks validity in the transaction that commits the marker, under the same lock order the
-- authority mutations use (company -> subject -> outbox row). It reads the row unlocked to learn the
-- company and subject, share-locks the company and the subject, and only then locks and re-reads the
-- outbox row. A cancel/revoke/claim/retirement therefore either committed before this revalidation
-- (the row is cancelled here, nothing is sent) or waits for the company lock until the marker is
-- committed. A mutation that commits after that point races the external send; finish still records
-- provider-accepted mail after such a cancellation and nothing is ever resent.
create function atum.company_email_invitation_deliver_begin(p_worker uuid,p_outbox uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_row atum_private.company_email_invitation_outbox; v_company uuid;
begin
  if p_worker is null or p_outbox is null then raise exception 'matrix_invalid'; end if;
  select * into v_row from atum_private.company_email_invitation_outbox
    where id=p_outbox and state='queued' and lease_owner=p_worker
      and lease_until>clock_timestamp() and attempt_started_at is null;
  if not found then return false; end if;
  if v_row.kind='invite' then
    select l.company into v_company from atum_private.company_invite_links l where l.id=v_row.invitation;
  else
    select a.company into v_company from atum_private.company_invitation_attempts a where a.id=v_row.directory_invitation;
  end if;
  if v_company is not null then
    perform 1 from atum_private.company_workspaces where principal=v_company for share;
    if v_row.kind='invite' then
      perform 1 from atum_private.company_invite_links where id=v_row.invitation for share;
    else
      perform 1 from atum_private.company_invitation_attempts where id=v_row.directory_invitation for share;
    end if;
  end if;
  select * into v_row from atum_private.company_email_invitation_outbox
    where id=p_outbox and state='queued' and lease_owner=p_worker
      and lease_until>clock_timestamp() and attempt_started_at is null for update;
  if not found then return false; end if;
  perform 1 from atum_private.company_email_outbox_live(v_row.kind,v_row.invitation,v_row.directory_invitation);
  if not found then
    perform atum_private.company_email_outbox_cancel(p_outbox);
    return false;
  end if;
  update atum_private.company_email_invitation_outbox
    set attempt_started_at=clock_timestamp(),lease_until=clock_timestamp()+interval '90 seconds',
      updated_at=clock_timestamp()
    where id=p_outbox;
  return true;
end $$;

create function atum.company_email_invitation_deliver_finish(p_worker uuid,p_outbox uuid,p_outcome jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_row atum_private.company_email_invitation_outbox; v_result text; v_message text; v_state text;
begin
  if p_worker is null or p_outbox is null or jsonb_typeof(p_outcome)<>'object'
    or (p_outcome->>'result') is null
    or (p_outcome->>'result') not in ('sent','retry','rejected','unconfirmed','defer') then
    raise exception 'matrix_invalid';
  end if;
  v_result:=p_outcome->>'result';
  v_message:=p_outcome->>'messageId';
  if v_result='sent' and (v_message is null or v_message !~ '^[A-Za-z0-9._=+-]{1,128}$') then
    raise exception 'matrix_invalid';
  end if;
  select * into v_row from atum_private.company_email_invitation_outbox where id=p_outbox for update;
  if not found or v_row.lease_owner is distinct from p_worker then
    raise exception 'delivery_lease_lost' using errcode='PT409';
  end if;
  if v_result='sent' then
    update atum_private.company_email_invitation_outbox
      set sent_at=clock_timestamp(),provider_message_id=v_message,
        state=case when state='queued' then 'sent' else state end,
        recipient_ciphertext=null,token_ciphertext=null,lease_owner=null,lease_until=null,
        updated_at=clock_timestamp()
      where id=p_outbox;
  elsif v_result='defer' then
    -- The worker could not open the sealed values (operator-side key/config problem). Nothing was
    -- sent and nothing is lost: give the claim back (it does not count as an attempt), keep the
    -- ciphertext and look again later. Never applies once the provider boundary was reached.
    if v_row.state='queued' and v_row.attempt_started_at is null then
      update atum_private.company_email_invitation_outbox
        set lease_owner=null,lease_until=null,attempts=greatest(attempts-1,0),
          due_at=clock_timestamp()+interval '5 minutes',updated_at=clock_timestamp()
        where id=p_outbox;
    end if;
  elsif v_result='retry' and v_row.state='queued' and v_row.attempts<5 then
    update atum_private.company_email_invitation_outbox
      set attempt_started_at=null,lease_owner=null,lease_until=null,
        due_at=clock_timestamp()+make_interval(secs=>(array[60,300,1800,7200])[v_row.attempts]),
        updated_at=clock_timestamp()
      where id=p_outbox;
  elsif v_result='retry' then
    perform atum_private.company_email_outbox_fail(p_outbox,'exhausted');
  else
    perform atum_private.company_email_outbox_fail(p_outbox,
      case when v_result='rejected' then 'rejected' else 'unconfirmed' end);
  end if;
  select state into v_state from atum_private.company_email_invitation_outbox where id=p_outbox;
  return jsonb_build_object('schemaVersion',1,'state',v_state);
end $$;

-- Mail status for the inviter (or an owner/admin). Denial is uniform so an
-- unknown id and an unauthorized caller are indistinguishable.
create function atum.company_email_invitation_status(p_actor uuid,p_company uuid,p_invitation uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_row atum_private.company_email_invitation_outbox; v_requester boolean;
begin
  if p_actor is null or p_company is null or p_invitation is null then raise exception 'matrix_invalid'; end if;
  perform atum_private.company_actor(p_actor);
  select exists(select 1 from atum_private.company_email_invitation_requests r
    where r.company=p_company and r.invitation=p_invitation and r.actor=p_actor) into v_requester;
  if not exists(select 1 from atum_private.company_email_invitation_requests r
      where r.company=p_company and r.invitation=p_invitation)
    or not coalesce(atum_private.company_can_invite(p_actor,p_company),false)
    or not (v_requester or coalesce(atum_private.company_role_v13(p_actor,p_company) in ('owner','admin'),false)) then
    raise exception 'matrix_denied';
  end if;
  select * into v_row from atum_private.company_email_invitation_outbox o
    where o.invitation=p_invitation or o.directory_invitation=p_invitation
    order by o.delivery_generation desc limit 1;
  if not found then
    -- An existing-account request that needed no mail (already a member, or a full roster) has
    -- no outbox row: it reads as cancelled, the same state an unknown address shows once its
    -- invite is claimed.
    if exists(select 1 from atum_private.company_email_invitation_requests r
        where r.company=p_company and r.invitation=p_invitation and r.target_kind='existing') then
      return jsonb_build_object('schemaVersion',10,'invitationId',p_invitation,'mailStatus','cancelled',
        'sentAt',null,'failure',null);
    end if;
    raise exception 'matrix_denied';
  end if;
  return jsonb_build_object('schemaVersion',10,'invitationId',p_invitation,
    'mailStatus',case when v_row.sent_at is not null then 'sent' else v_row.state end,
    'sentAt',case when v_row.sent_at is null then null else extract(epoch from v_row.sent_at)::bigint end,
    'failure',v_row.failure_code);
end $$;

-- Content-free: the public /j page learns only whether a bearer is a live share
-- link, a live email-bound invite, or neither. No company, inviter or address.
create function atum.company_invite_link_landing(p_token_digest text) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v_kind text;
begin
  if p_token_digest is null or p_token_digest !~ '^[0-9a-f]{64}$' then raise exception 'matrix_invalid'; end if;
  select l.binding_kind into v_kind from atum_private.company_invite_links l
    join atum_private.company_workspaces w on w.principal=l.company and w.retired_at is null
    where l.token_digest=p_token_digest and l.revoked_at is null and l.terminal_at is null
      and l.claimed_at is null and l.expires_at>clock_timestamp() and l.uses<l.max_uses;
  return jsonb_build_object('schemaVersion',1,'kind',case when found then v_kind else 'unavailable' end);
end $$;

-- Existing verified accounts get a token-free notice mail under the same target
-- budget as an unknown address, so both outcomes cost and look the same.
alter function atum.company_email_invitation_create(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text)
  rename to company_email_invitation_create_pre_0408;
revoke all on function atum.company_email_invitation_create_pre_0408(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text)
  from public,anon,authenticated,service_role;

-- The same two target-budget limits the 0406 body applies to an unknown address.
create function atum_private.company_email_target_budget(p_fingerprint bytea,p_key_version integer) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if (select count(*) from atum_private.company_email_invitation_outbox
      where email_fingerprint=p_fingerprint and fingerprint_key_version=p_key_version
        and created_at>clock_timestamp()-interval '24 hours')>=3
    then raise exception 'email_invite_limited' using errcode='PT429',detail='86400'; end if;
  if exists(select 1 from atum_private.company_email_invitation_outbox
      where email_fingerprint=p_fingerprint and fingerprint_key_version=p_key_version
        and created_at>clock_timestamp()-interval '1 hour')
    then raise exception 'email_invite_limited' using errcode='PT429',detail='3600'; end if;
end $$;

-- Where the 0406 body refused an address that has an account with `invitation_unavailable`, an
-- unknown address would have been accepted, so the refusal itself is what a company inviter could use
-- to tell which addresses have accounts. Two kinds of refusal exist, and they are answered differently:
--   * the target already has standing in THIS company (an active/invited/revoking membership or a
--     pending invitation): the coordinator-accepted residual. The request is acknowledged like an
--     unknown address's repeat: a pending directory invitation is reused (a notice that was never
--     queued, or failed or was cancelled, is requeued under the same live-link cap and target budget an
--     unknown address's fresh invite would pay); with nothing to reuse (already a member) it is
--     acknowledged with no mail and reads as `cancelled`.
--   * anything else (the target is at its membership capacity in OTHER companies, this company's roster
--     is full, ...): this function returns NULL and the caller runs the unknown-address path for the
--     request, so response, mail status, link cap and budgets are identical to an unknown address.
--     The recipient's own claim is what finally meets the capacity limit, exactly as for any account.
-- Locks are taken in the same order as the 0406 body (request, inviter, target).
create function atum_private.company_email_invitation_known_repeat(
  p_actor uuid,p_company uuid,p_request uuid,p_email_fingerprint bytea,p_fingerprint_key_version integer,
  p_target_matrix_user text,p_locale text,p_recipient_ciphertext bytea
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_target uuid; v_attempt atum_private.company_invitation_attempts; v_latest atum_private.company_email_invitation_outbox;
  v_invitation uuid; v_expires timestamptz; v_result jsonb; v_prior jsonb;
begin
  perform pg_advisory_xact_lock(hashtextextended('company-email-request:'||p_actor::text||':'||p_request::text,367));
  select r.result into v_prior from atum_private.company_email_invitation_requests r
    where r.actor=p_actor and r.request=p_request;
  if found then return jsonb_set(v_prior,'{replayed}','true'::jsonb); end if;
  perform pg_advisory_xact_lock(hashtextextended('company-email-inviter:'||p_actor::text,367));
  if (select count(*) from atum_private.company_email_invitation_requests
      where actor=p_actor and created_at>clock_timestamp()-interval '24 hours')>=20
    then raise exception 'email_invite_limited' using errcode='PT429',detail='86400'; end if;
  if (select count(*) from atum_private.company_email_invitation_requests
      where actor=p_actor and created_at>clock_timestamp()-interval '1 hour')>=10
    then raise exception 'email_invite_limited' using errcode='PT429',detail='3600'; end if;
  perform pg_advisory_xact_lock(hashtextextended('company-email-target:'||
    p_fingerprint_key_version::text||':'||encode(p_email_fingerprint,'hex'),367));
  perform 1 from atum_private.company_workspaces where principal=p_company and retired_at is null;
  if not found or not coalesce(atum_private.company_can_invite(p_actor,p_company),false)
    then raise exception 'matrix_denied'; end if;
  select h.principal into v_target from atum_private.human_matrix_users h
    where h.matrix_user=p_target_matrix_user
      and h.issuer=(select issuer from atum_private.company_workspaces where principal=p_company);
  if v_target is null then raise exception 'email_invite_identity_unavailable'; end if;

  if not exists(select 1 from atum_private.company_memberships
        where company=p_company and member=v_target and state in ('active','invited','revoking'))
    and not exists(select 1 from atum_private.company_invitation_attempts
        where company=p_company and target=v_target and state='pending') then
    return null;
  end if;

  select * into v_attempt from atum_private.company_invitation_attempts
    where company=p_company and target=v_target
    order by (state='pending') desc,created_at desc limit 1;
  if found then
    v_invitation:=v_attempt.id; v_expires:=v_attempt.expires_at;
    if v_attempt.state='pending' and v_attempt.expires_at>clock_timestamp() then
      select * into v_latest from atum_private.company_email_invitation_outbox
        where directory_invitation=v_attempt.id order by delivery_generation desc limit 1;
      if not found or v_latest.state in ('failed','cancelled') then
        -- Same checks, same order, as an unknown address's fresh invite: live-link cap, then budget.
        if (select count(*) from atum_private.company_invite_links
            where company=p_company and revoked_at is null and terminal_at is null
              and expires_at>clock_timestamp() and uses<max_uses)>=20
          then raise exception 'invite_link_limit_reached' using errcode='PT409'; end if;
        perform atum_private.company_email_target_budget(p_email_fingerprint,p_fingerprint_key_version);
        insert into atum_private.company_email_invitation_outbox
          (id,kind,directory_invitation,delivery_generation,email_fingerprint,fingerprint_key_version,
           recipient_ciphertext,locale)
          values(gen_random_uuid(),'notice',v_attempt.id,coalesce(v_latest.delivery_generation,0)+1,
            p_email_fingerprint,p_fingerprint_key_version,p_recipient_ciphertext,p_locale);
      end if;
    end if;
  else
    v_invitation:=gen_random_uuid(); v_expires:=clock_timestamp()+interval '7 days';
  end if;
  v_result:=jsonb_build_object('schemaVersion',10,'invitationId',v_invitation,'state','accepted',
    'mailStatus','accepted','expiresAt',extract(epoch from v_expires)::bigint,'replayed',false);
  insert into atum_private.company_email_invitation_requests
    (actor,request,company,email_fingerprint,fingerprint_key_version,locale,target_kind,invitation,result)
    values(p_actor,p_request,p_company,p_email_fingerprint,p_fingerprint_key_version,p_locale,'existing',
      v_invitation,v_result);
  return v_result;
end $$;

create function atum.company_email_invitation_create(
  p_actor uuid,p_company uuid,p_request uuid,p_email_fingerprint bytea,p_fingerprint_key_version integer,
  p_target_matrix_user text,p_link uuid,p_token_digest text,p_recipient_ciphertext bytea,
  p_token_ciphertext bytea,p_locale text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_result jsonb; v_kind text; v_invitation uuid; v_target text:=p_target_matrix_user;
begin
  begin
    v_result:=atum.company_email_invitation_create_pre_0408(p_actor,p_company,p_request,p_email_fingerprint,
      p_fingerprint_key_version,v_target,p_link,p_token_digest,p_recipient_ciphertext,
      p_token_ciphertext,p_locale);
  exception when others then
    if v_target is null or sqlerrm is distinct from 'invitation_unavailable' then raise; end if;
    v_result:=atum_private.company_email_invitation_known_repeat(p_actor,p_company,p_request,p_email_fingerprint,
      p_fingerprint_key_version,v_target,p_locale,p_recipient_ciphertext);
    if v_result is not null then return v_result; end if;
    -- No standing in this company: the refusal was capacity or identity, which must not be visible.
    -- Run the request exactly as an unknown address's.
    v_target:=null;
    v_result:=atum.company_email_invitation_create_pre_0408(p_actor,p_company,p_request,p_email_fingerprint,
      p_fingerprint_key_version,null,p_link,p_token_digest,p_recipient_ciphertext,p_token_ciphertext,p_locale);
  end;
  select r.target_kind,r.invitation into v_kind,v_invitation from atum_private.company_email_invitation_requests r
    where r.actor=p_actor and r.request=p_request;
  if v_kind='pending' and v_invitation is distinct from p_link and (v_result->>'replayed')::boolean is false
    and exists(select 1 from atum_private.company_email_invitation_outbox o
      where o.invitation=v_invitation and o.state='failed') then
    -- The 0406 body reused a live link whose mail already failed terminally (its termination was skipped
    -- by the failure helper). Terminate it now, under the company and target locks the body still holds,
    -- and run the request once more so it creates a replacement under the live-link cap and target budget.
    update atum_private.company_invite_links set terminal_at=clock_timestamp()
      where id=v_invitation and claimed_at is null and revoked_at is null and terminal_at is null;
    delete from atum_private.company_email_invitation_requests where actor=p_actor and request=p_request;
    v_result:=atum.company_email_invitation_create_pre_0408(p_actor,p_company,p_request,p_email_fingerprint,
      p_fingerprint_key_version,null,p_link,p_token_digest,p_recipient_ciphertext,p_token_ciphertext,p_locale);
    select r.target_kind,r.invitation into v_kind,v_invitation from atum_private.company_email_invitation_requests r
      where r.actor=p_actor and r.request=p_request;
  end if;
  if v_kind='existing' and (v_result->>'replayed')::boolean is false then
    -- The pre-0408 body holds the target advisory lock until commit. Same checks, same order, as
    -- the unknown-address branch: link cap, then target budget.
    if (select count(*) from atum_private.company_invite_links
        where company=p_company and revoked_at is null and terminal_at is null
          and expires_at>clock_timestamp() and uses<max_uses)>=20
      then raise exception 'invite_link_limit_reached' using errcode='PT409'; end if;
    perform atum_private.company_email_target_budget(p_email_fingerprint,p_fingerprint_key_version);
    insert into atum_private.company_email_invitation_outbox
      (id,kind,directory_invitation,email_fingerprint,fingerprint_key_version,recipient_ciphertext,locale)
      values(gen_random_uuid(),'notice',v_invitation,p_email_fingerprint,p_fingerprint_key_version,
        p_recipient_ciphertext,p_locale)
      on conflict (directory_invitation,delivery_generation) do nothing;
  end if;
  return v_result;
end $$;

revoke all on function atum_private.company_email_outbox_fail(uuid,text),
  atum_private.company_email_outbox_cancel(uuid),
  atum_private.company_email_invite_reconcile(integer),
  atum_private.company_email_outbox_live(text,uuid,uuid),
  atum_private.company_email_target_budget(bytea,integer),
  atum_private.company_email_invitation_known_repeat(uuid,uuid,uuid,bytea,integer,text,text,bytea)
  from public,anon,authenticated,service_role;
revoke all on function atum.company_email_invitation_deliver_claim(uuid,integer),
  atum.company_email_invitation_deliver_begin(uuid,uuid),
  atum.company_email_invitation_deliver_finish(uuid,uuid,jsonb),
  atum.company_email_invitation_status(uuid,uuid,uuid),
  atum.company_invite_link_landing(text),
  atum.company_email_invitation_create(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text)
  from public,anon,authenticated;
grant execute on function atum.company_email_invitation_deliver_claim(uuid,integer),
  atum.company_email_invitation_deliver_begin(uuid,uuid),
  atum.company_email_invitation_deliver_finish(uuid,uuid,jsonb),
  atum.company_email_invitation_status(uuid,uuid,uuid),
  atum.company_invite_link_landing(text),
  atum.company_email_invitation_create(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text)
  to service_role;

commit;
