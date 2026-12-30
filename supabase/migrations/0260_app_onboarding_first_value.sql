-- 0260: durable, server-owned first-value delivery for atum.app-bots/1.2.
--
-- A confirmed app-link transaction inserts exactly one obligation for its
-- principal/app/initiation. The delivery worker cannot claim it before the
-- existing atum.app-lifecycle/2 receipt has made that exact link epoch ready,
-- a canonical room exists, current consent remains accepted, and the existing
-- app-bot Matrix identity is active. Provider or Matrix failures never roll
-- back the link: they return the obligation to retryable pending state.
--
-- Rollback: supabase/rollbacks/0260_app_onboarding_first_value.down.sql. It
-- refuses after any delivery obligation exists because dropping it would lose
-- durable retry/audit state.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regprocedure('atum.matrix_confirm_app_link_guarded(uuid,uuid,uuid,text,text,integer,text)') is null
    or to_regclass('atum_private.canonical_rooms') is null
    or to_regprocedure('atum.claim_app_lifecycle_delivery(integer)') is null then
    raise exception '0260 refused: app onboarding provider predecessor is incomplete';
  end if;
end $guard$;

create table atum_private.app_onboarding_first_value_deliveries (
  delivery_id uuid primary key default gen_random_uuid(),
  principal uuid not null references atum.principals(id) on delete restrict,
  app_id uuid not null references atum.apps(id) on delete restrict,
  app_version_id uuid not null,
  initiation_id uuid not null references atum.app_link_initiations(id) on delete restrict,
  claim_id uuid not null,
  installation_id uuid not null,
  link_epoch integer not null check (link_epoch between 1 and 2147483647),
  pairwise_subject text not null check (pairwise_subject ~ '^ps_[A-Za-z0-9_-]{43}$'),
  state text not null default 'pending' check (state in ('pending','delivering','delivered')),
  attempts integer not null default 0 check (attempts between 0 and 2147483647),
  next_attempt_at timestamptz not null default clock_timestamp(),
  lease_token uuid,
  lease_expires_at timestamptz,
  last_error_code text check (last_error_code is null or last_error_code ~ '^[a-z][a-z0-9_]{0,63}$'),
  content jsonb,
  content_digest text check (content_digest is null or content_digest ~ '^[a-f0-9]{64}$'),
  room_id text,
  bot_user_id text,
  event_id text check (event_id is null or (char_length(event_id) between 2 and 1024 and event_id like '$%')),
  marker text check (marker is null or marker in ('fresh_teaser','returning','welcome')),
  response_digest text check (response_digest is null or response_digest ~ '^[a-f0-9]{64}$'),
  delivered_at timestamptz,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  unique(principal,app_id,initiation_id),
  unique(claim_id),
  constraint app_onboarding_first_value_version_fk foreign key(app_version_id,app_id)
    references atum.app_versions(id,app_id) on delete restrict,
  constraint app_onboarding_first_value_claim_fk foreign key(claim_id,app_id)
    references atum.app_claims(id,app_id) on delete restrict,
  constraint app_onboarding_first_value_installation_fk foreign key(installation_id,app_id)
    references atum.app_installations(id,app_id) on delete restrict,
  check ((state='pending' and lease_token is null and lease_expires_at is null and delivered_at is null
          and event_id is null and marker is null and response_digest is null)
      or (state='delivering' and lease_token is not null and lease_expires_at is not null and delivered_at is null
          and event_id is null and marker is null and response_digest is null)
      or (state='delivered' and lease_token is null and lease_expires_at is null and delivered_at is not null
          and event_id is not null and marker is not null and response_digest is not null))
);
create index app_onboarding_first_value_pending_idx
  on atum_private.app_onboarding_first_value_deliveries(next_attempt_at,created_at,delivery_id)
  where state='pending';
create index app_onboarding_first_value_lease_idx
  on atum_private.app_onboarding_first_value_deliveries(lease_expires_at,delivery_id)
  where state='delivering';
alter table atum_private.app_onboarding_first_value_deliveries enable row level security;
revoke all on atum_private.app_onboarding_first_value_deliveries
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- The claim redemption and this enqueue live in one transaction. A crash can
-- therefore leave neither side or both sides, never a linked account without
-- its durable first-value obligation. Replays do not transition claim status
-- and the unique initiation/claim keys are a second idempotency fence.
create function atum_private.enqueue_app_onboarding_first_value() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare initiation atum.app_link_initiations; claim atum.app_claims;
begin
  if new.event_type='claim.redeemed' and new.wire_profile='atum.app-lifecycle/2'
    and new.installation_id is not null and new.link_epoch is not null then
    select c.* into claim from atum.app_claims c
      where c.id=new.claim_id and c.app_id=new.app_id and c.status='redeemed';
    if not found then
      raise exception 'app_onboarding_first_value_claim_invalid' using errcode='55000';
    end if;
    -- Legacy auth.users links are outside the contained Matrix onboarding
    -- programme. They keep their lifecycle receipt and gain no first-value row.
    if claim.principal is null then return new; end if;
    if claim.installation_id is distinct from new.installation_id or claim.pairwise_subject is null then
      raise exception 'app_onboarding_first_value_claim_invalid' using errcode='55000';
    end if;
    select i.* into initiation from atum.app_link_initiations i
      where i.attached_claim_id=claim.id and i.principal=claim.principal and i.app_id=claim.app_id
        and i.return_consumed_at is not null
      order by i.issued_at desc,i.id desc limit 1;
    if not found then
      raise exception 'app_onboarding_first_value_initiation_missing' using errcode='55000';
    end if;
    insert into atum_private.app_onboarding_first_value_deliveries(
      principal,app_id,app_version_id,initiation_id,claim_id,installation_id,link_epoch,pairwise_subject)
    values(claim.principal,claim.app_id,claim.app_version_id,initiation.id,claim.id,
      new.installation_id,new.link_epoch,claim.pairwise_subject)
    on conflict (principal,app_id,initiation_id) do nothing;
  end if;
  return new;
end $$;
revoke all on function atum_private.enqueue_app_onboarding_first_value()
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create trigger app_claim_enqueue_onboarding_first_value
  after insert on atum.app_claim_lifecycle_outbox for each row
  execute function atum_private.enqueue_app_onboarding_first_value();

create function atum.claim_app_onboarding_first_value_delivery(lease_seconds integer default 60, target_slug text default null)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare selected record; token uuid:=gen_random_uuid(); now_at timestamptz:=clock_timestamp();
begin
  if lease_seconds not between 15 and 300 then
    raise exception 'app_onboarding_first_value_invalid' using errcode='22023';
  end if;
  update atum_private.app_onboarding_first_value_deliveries
    set state='pending',lease_token=null,lease_expires_at=null,next_attempt_at=now_at,
      last_error_code='lease_expired',updated_at=now_at
    where state='delivering' and lease_expires_at<=now_at;

  select d.delivery_id,d.app_id,d.app_version_id,d.installation_id,d.link_epoch,d.pairwise_subject,
      d.attempts,d.content,d.content_digest,b.slug,b.matrix_user as bot_user_id,r.room_id,c.locale
    into selected
    from atum_private.app_onboarding_first_value_deliveries d
    join atum.principals principal on principal.id=d.principal and principal.kind='human' and principal.state='active'
    join atum.app_claims claim on claim.id=d.claim_id and claim.app_id=d.app_id and claim.status='redeemed'
    join atum.app_account_links link on link.id=claim.link_id and link.app_id=d.app_id
      and link.installation_id=d.installation_id and link.authority_state='active'
    join atum.app_installations installation on installation.id=d.installation_id and installation.app_id=d.app_id
      and installation.status='active' and installation.link_epoch=d.link_epoch
    join atum.app_claim_lifecycle_outbox lifecycle on lifecycle.claim_id=d.claim_id
      and lifecycle.app_id=d.app_id and lifecycle.installation_id=d.installation_id
      and lifecycle.link_epoch=d.link_epoch and lifecycle.event_type='claim.redeemed'
      and lifecycle.wire_profile='atum.app-lifecycle/2' and lifecycle.delivered_at is not null
    join atum_private.canonical_rooms r on r.owner=d.principal and r.app_id=d.app_id
    join atum_private.app_bots b on b.app_id=d.app_id and b.state='active' and b.matrix_user is not null
    join atum_private.app_bot_consents c on c.principal=d.principal and c.app_id=d.app_id
      and c.disclosure_version=b.disclosure_version and c.revoked_at is null
    join atum.apps app on app.id=d.app_id and app.status='active' and app.active_version_id=d.app_version_id
    where d.state='pending' and d.next_attempt_at<=now_at
      and (target_slug is null or b.slug=target_slug)
      and (d.room_id is null or (d.room_id=r.room_id and d.bot_user_id=b.matrix_user))
    order by d.next_attempt_at,d.created_at,d.delivery_id
    for update of d skip locked limit 1;
  if not found then return null; end if;
  if selected.attempts>=2147483647 then
    raise exception 'app_onboarding_first_value_attempts_exhausted' using errcode='55000';
  end if;
  update atum_private.app_onboarding_first_value_deliveries d
    set state='delivering',attempts=d.attempts+1,lease_token=token,
      room_id=selected.room_id,bot_user_id=selected.bot_user_id,
      lease_expires_at=now_at+make_interval(secs=>lease_seconds),last_error_code=null,updated_at=now_at
    where d.delivery_id=selected.delivery_id;
  return jsonb_build_object(
    'profile','atum.app-onboarding-first-value/1','delivery_id',selected.delivery_id,
    'lease_token',token,'app_slug',selected.slug,'app_version_id',selected.app_version_id,
    'pairwise_subject',selected.pairwise_subject,'installation_id',selected.installation_id,
    'link_epoch',selected.link_epoch,'room_id',selected.room_id,'bot_user_id',selected.bot_user_id,
    'locale',selected.locale,'content',selected.content,'content_digest',selected.content_digest);
end $$;
revoke all on function atum.claim_app_onboarding_first_value_delivery(integer,text)
  from public,anon,authenticated;
grant execute on function atum.claim_app_onboarding_first_value_delivery(integer,text) to service_role;

create function atum.settle_app_onboarding_first_value_delivery(
  target_delivery_id uuid,target_lease_token uuid,delivered boolean,
  response_event_id text,response_marker text,response_digest text,
  failure_error_code text,retry_after_seconds integer default 30)
returns text language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare row atum_private.app_onboarding_first_value_deliveries; slug text; now_at timestamptz:=clock_timestamp();
begin
  select * into row from atum_private.app_onboarding_first_value_deliveries
    where delivery_id=target_delivery_id for update;
  if not found or row.state<>'delivering' or row.lease_token is distinct from target_lease_token
    or row.lease_expires_at<=now_at then
    raise exception 'app_onboarding_first_value_lease_invalid' using errcode='42501';
  end if;
  select b.slug into slug from atum_private.app_bots b where b.app_id=row.app_id;
  if delivered then
    if response_event_id is null or char_length(response_event_id) not between 2 and 1024
      or response_event_id not like '$%' or response_digest is null or response_digest !~ '^[a-f0-9]{64}$'
      or response_marker is null or (slug='moon' and response_marker not in ('fresh_teaser','returning'))
      or (slug='andy' and response_marker is distinct from 'welcome')
      or slug not in ('moon','andy') or failure_error_code is not null then
      raise exception 'app_onboarding_first_value_receipt_invalid' using errcode='22023';
    end if;
    update atum_private.app_onboarding_first_value_deliveries
      set state='delivered',lease_token=null,lease_expires_at=null,event_id=response_event_id,
        marker=response_marker,response_digest=$6,delivered_at=now_at,last_error_code=null,updated_at=now_at
      where delivery_id=target_delivery_id;
    return 'delivered';
  end if;
  if response_event_id is not null or response_marker is not null or response_digest is not null
    or failure_error_code is null or failure_error_code !~ '^[a-z][a-z0-9_]{0,63}$'
    or retry_after_seconds not between 5 and 3600 then
    raise exception 'app_onboarding_first_value_failure_invalid' using errcode='22023';
  end if;
  update atum_private.app_onboarding_first_value_deliveries
    set state='pending',lease_token=null,lease_expires_at=null,last_error_code=failure_error_code,
      next_attempt_at=now_at+make_interval(secs=>retry_after_seconds),updated_at=now_at
    where delivery_id=target_delivery_id;
  return 'retry_scheduled';
end $$;
revoke all on function atum.settle_app_onboarding_first_value_delivery(uuid,uuid,boolean,text,text,text,text,integer)
  from public,anon,authenticated;
grant execute on function atum.settle_app_onboarding_first_value_delivery(uuid,uuid,boolean,text,text,text,text,integer)
  to service_role;


-- Re-read authority immediately before publication and settlement. A prepared plan
-- is immutable but does not confer authority after disconnect/relink or room change.
create function atum_private.app_onboarding_first_value_current(target_delivery_id uuid)
returns boolean language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select exists(select 1
    from atum_private.app_onboarding_first_value_deliveries d
    join atum.principals principal on principal.id=d.principal and principal.kind='human' and principal.state='active'
    join atum.app_claims claim on claim.id=d.claim_id and claim.app_id=d.app_id and claim.status='redeemed'
    join atum.app_account_links link on link.id=claim.link_id and link.app_id=d.app_id
      and link.installation_id=d.installation_id and link.authority_state='active'
    join atum.app_installations installation on installation.id=d.installation_id and installation.app_id=d.app_id
      and installation.status='active' and installation.link_epoch=d.link_epoch
    join atum.app_claim_lifecycle_outbox lifecycle on lifecycle.claim_id=d.claim_id
      and lifecycle.app_id=d.app_id and lifecycle.installation_id=d.installation_id
      and lifecycle.link_epoch=d.link_epoch and lifecycle.event_type='claim.redeemed'
      and lifecycle.wire_profile='atum.app-lifecycle/2' and lifecycle.delivered_at is not null
    join atum_private.canonical_rooms r on r.owner=d.principal and r.app_id=d.app_id
    join atum_private.app_bots b on b.app_id=d.app_id and b.state='active' and b.matrix_user is not null
    join atum_private.app_bot_consents c on c.principal=d.principal and c.app_id=d.app_id
      and c.disclosure_version=b.disclosure_version and c.revoked_at is null
    join atum.apps app on app.id=d.app_id and app.status='active' and app.active_version_id=d.app_version_id
    where d.delivery_id=target_delivery_id and d.room_id=r.room_id and d.bot_user_id=b.matrix_user
  );
$$;
revoke all on function atum_private.app_onboarding_first_value_current(uuid) from public,anon,authenticated,service_role;

create function atum.prepare_app_onboarding_first_value_delivery(
  target_delivery_id uuid,target_lease_token uuid,event_content jsonb)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.app_onboarding_first_value_deliveries; slug text;
begin
  select * into d from atum_private.app_onboarding_first_value_deliveries where delivery_id=target_delivery_id for update;
  if not found or d.state<>'delivering' or d.lease_token is distinct from target_lease_token
    or d.lease_expires_at<=clock_timestamp() or not atum_private.app_onboarding_first_value_current(d.delivery_id) then
    raise exception 'app_onboarding_first_value_lease_invalid' using errcode='42501';
  end if;
  select b.slug into slug from atum_private.app_bots b where b.app_id=d.app_id;
  if event_content is null or jsonb_typeof(event_content)<>'object'
    or event_content->>'msgtype' is distinct from 'm.text'
    or coalesce(char_length(event_content->>'body'),0) not between 1 and 16000
    or event_content#>>'{com.atum.app_onboarding,delivery_id}' is distinct from d.delivery_id::text
    or event_content#>>'{com.atum.app_onboarding,app_slug}' is distinct from slug
    or event_content#>>'{com.atum.app_onboarding,profile}' is distinct from 'atum.app-onboarding-first-value/1' then
    raise exception 'app_onboarding_first_value_content_invalid' using errcode='22023';
  end if;
  if d.content is not null and d.content<>event_content then
    raise exception 'app_onboarding_first_value_content_changed' using errcode='22023';
  end if;
  update atum_private.app_onboarding_first_value_deliveries set content=event_content,
    content_digest=encode(sha256(convert_to(atum.action_canonical_json(event_content),'UTF8')),'hex')
    where delivery_id=d.delivery_id;
  return true;
end $$;
revoke all on function atum.prepare_app_onboarding_first_value_delivery(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function atum.prepare_app_onboarding_first_value_delivery(uuid,uuid,jsonb) to service_role;

-- The existing app-bot credential AND live process lease scope all host work.
-- No provider token or Matrix token crosses this interface.
create function atum.app_bot_onboarding_first_value(
  p_host uuid,p_digest text,p_slug text,p_instance uuid,p_operation text,
  p_delivery uuid default null,p_lease uuid default null,p_event_id text default null)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; d atum_private.app_onboarding_first_value_deliveries;
  result jsonb; person text; settled text;
begin
  select * into b from atum_private.app_bots where slug=p_slug;
  if not found or p_instance is null then raise exception 'app_bot_invalid' using errcode='22023'; end if;
  b:=atum_private.app_bot_host_check(p_host,p_digest,b.app_id,p_instance);
  if b.state<>'active' then raise exception 'app_bot_unavailable' using errcode='PT503'; end if;
  if p_operation='claim' then
    result:=atum.claim_app_onboarding_first_value_delivery(60,p_slug);
    if result is null then return null; end if;
    select * into d from atum_private.app_onboarding_first_value_deliveries where delivery_id=(result->>'delivery_id')::uuid;
  else
    select * into d from atum_private.app_onboarding_first_value_deliveries where delivery_id=p_delivery for update;
    if not found or d.app_id<>b.app_id then raise exception 'app_bot_invalid' using errcode='42501'; end if;
    if p_operation='settle' and d.state='delivered' and d.event_id=p_event_id then
      return jsonb_build_object('state','delivered');
    end if;
    if d.state<>'delivering' or d.lease_token is distinct from p_lease or d.lease_expires_at<=clock_timestamp()
      or not atum_private.app_onboarding_first_value_current(d.delivery_id) then
      raise exception 'app_onboarding_first_value_lease_invalid' using errcode='42501';
    end if;
    if p_operation='settle' then
      if d.content is null then raise exception 'app_bot_invalid' using errcode='22023'; end if;
      settled:=atum.settle_app_onboarding_first_value_delivery(d.delivery_id,p_lease,true,p_event_id,
        d.content#>>'{com.atum.app_onboarding,marker}',d.content_digest,null,30);
      return jsonb_build_object('state',settled);
    end if;
    if p_operation<>'authorize' or d.content is null then raise exception 'app_bot_invalid' using errcode='22023'; end if;
    result:=jsonb_build_object('delivery_id',d.delivery_id,'lease_token',d.lease_token,'room_id',d.room_id,
      'bot_user_id',d.bot_user_id,'app_slug',p_slug,'content',d.content,'content_digest',d.content_digest,
      'created_at',floor(extract(epoch from d.created_at)*1000)::bigint);
  end if;
  select h.matrix_user into person from atum_private.human_matrix_users h where h.principal=d.principal;
  if person is null then raise exception 'app_bot_person_missing' using errcode='42501'; end if;
  return result || jsonb_build_object('person_user_id',person);
end $$;
revoke all on function atum.app_bot_onboarding_first_value(uuid,text,text,uuid,text,uuid,uuid,text) from public,anon,authenticated;
grant execute on function atum.app_bot_onboarding_first_value(uuid,text,text,uuid,text,uuid,uuid,text) to service_role;

commit;
