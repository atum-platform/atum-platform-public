-- 0650: First-value profile as server policy on atum_private.app_bots and
-- immutable delivery snapshot on atum_private.app_onboarding_first_value_deliveries
-- (Plug-and-Play Platform Architecture Wave A, Slice A2, PR 2).
--
-- 1. Server-owned policy column `first_value_profile` on atum_private.app_bots
--    (nullable, constrained to 'teaser_v1' | 'welcome_v1'); backfilled to
--    'teaser_v1' for Moon and 'welcome_v1' for Andy, leaving all other bots null.
-- 2. Immutable delivery snapshot column `first_value_profile` on
--    atum_private.app_onboarding_first_value_deliveries (nullable, constrained to
--    'teaser_v1' | 'welcome_v1'), backfilled from each delivery's app/bot and
--    enforced immutable after backfill (including NULL) by a BEFORE UPDATE trigger.
-- 3. Replaces both table CHECK constraints by exact name to admit the
--    'skipped_unsupported' terminal state with no lease, no delivered_at, no
--    event/marker/response digest, and last_error_code = 'profile_unsupported'.
--    Existing pending and lease partial indexes remain unaffected.
-- 4. Redefines all five participating 0260 functions behind strict predecessor
--    md5(prosrc) guards:
--    - atum_private.enqueue_app_onboarding_first_value: skips bots with null
--      first_value_profile and copies the bot's profile into the delivery snapshot.
--    - atum.claim_app_onboarding_first_value_delivery: claims only pending rows
--      with a non-null snapshot and projects first_value_profile from the row.
--    - atum.prepare_app_onboarding_first_value_delivery: verifies snapshot equals
--      the bot's current first_value_profile (raising
--      app_onboarding_first_value_profile_mismatch on drift) and checks marker
--      against the snapshot.
--    - atum.app_bot_onboarding_first_value: verifies snapshot equals the bot's
--      current first_value_profile on authorize (raising
--      app_onboarding_first_value_profile_mismatch on drift) and projects
--      first_value_profile for A2 PR 1's Shell reader (which strips it before the
--      frozen v1.2 wire response).
--    - atum.settle_app_onboarding_first_value_delivery: verifies snapshot equals
--      the bot's current first_value_profile on delivered=true and validates the
--      marker against the snapshot without naming any app slug, while continuing
--      to accept failure settlement (delivered=false, e.g. profile_mismatch).
-- 5. One-time reconciliation moves any pending delivery rows with a null
--    first_value_profile snapshot to state='skipped_unsupported' and
--    last_error_code='profile_unsupported', logging the reconciled row count.
--
-- Wire compatibility (P1-8): spec/app-bots/v1.2, packages/protocol/src/app-onboarding.ts,
-- and the lease envelope `profile` ('atum.app-onboarding-first-value/1') stay untouched.
-- Client trust: every new column, constraint, trigger, and function grant is server-owned;
-- zero anon or authenticated privileges.
-- Rollback: supabase/rollbacks/0650_app_onboarding_first_value_profile.down.sql restores
-- all five predecessor bodies and both original CHECK constraints only when no
-- skipped_unsupported row exists, while retaining both additive columns.
begin;
set local lock_timeout='5s';

do $$ begin
  if to_regclass('atum_private.app_bots') is null
    or to_regclass('atum_private.app_onboarding_first_value_deliveries') is null
    or to_regprocedure('atum_private.enqueue_app_onboarding_first_value()') is null
    or to_regprocedure('atum.claim_app_onboarding_first_value_delivery(integer,text)') is null
    or to_regprocedure('atum.prepare_app_onboarding_first_value_delivery(uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.settle_app_onboarding_first_value_delivery(uuid,uuid,boolean,text,text,text,text,integer)') is null
    or to_regprocedure('atum.app_bot_onboarding_first_value(uuid,text,text,uuid,text,uuid,uuid,text)') is null
    or not exists(
      select 1 from pg_constraint
      where conrelid='atum_private.app_onboarding_first_value_deliveries'::regclass
        and conname='app_onboarding_first_value_deliveries_state_check'
    )
    or not exists(
      select 1 from pg_constraint
      where conrelid='atum_private.app_onboarding_first_value_deliveries'::regclass
        and conname='app_onboarding_first_value_deliveries_check'
    ) then
    raise exception '0650 refused: first-value onboarding predecessors are absent';
  end if;
  if md5((select prosrc from pg_proc where oid='atum_private.enqueue_app_onboarding_first_value()'::regprocedure))
      is distinct from 'b59dfbf082039bb4d0c3f7c684747512'
    or md5((select prosrc from pg_proc where oid='atum.claim_app_onboarding_first_value_delivery(integer,text)'::regprocedure))
      is distinct from '12f70c4ec043f4bcfd981ee42b9eab63'
    or md5((select prosrc from pg_proc where oid='atum.prepare_app_onboarding_first_value_delivery(uuid,uuid,jsonb)'::regprocedure))
      is distinct from 'a85478e97abceadd62173b412964e696'
    or md5((select prosrc from pg_proc where oid='atum.settle_app_onboarding_first_value_delivery(uuid,uuid,boolean,text,text,text,text,integer)'::regprocedure))
      is distinct from 'a925c87830b4a073c7d6c1ebcf398e4e'
    or md5((select prosrc from pg_proc where oid='atum.app_bot_onboarding_first_value(uuid,text,text,uuid,text,uuid,uuid,text)'::regprocedure))
      is distinct from '824d9965a337cf83cefca6ef2a46678d' then
    raise exception '0650 refused: predecessor bodies changed';
  end if;
end $$;

-- 1. Bot policy column on atum_private.app_bots and seed backfill.
alter table atum_private.app_bots
  add column if not exists first_value_profile text
    constraint app_bots_first_value_profile_check
    check (first_value_profile is null or first_value_profile in ('teaser_v1','welcome_v1'));

update atum_private.app_bots
  set first_value_profile='teaser_v1'
  where slug='moon' and first_value_profile is null;
update atum_private.app_bots
  set first_value_profile='welcome_v1'
  where slug='andy' and first_value_profile is null;

-- 2. Immutable delivery snapshot column and existing-row backfill.
alter table atum_private.app_onboarding_first_value_deliveries
  add column if not exists first_value_profile text
    constraint app_onboarding_first_value_deliveries_profile_check
    check (first_value_profile is null or first_value_profile in ('teaser_v1','welcome_v1'));

update atum_private.app_onboarding_first_value_deliveries d
  set first_value_profile = case a.slug
    when 'moon' then 'teaser_v1'
    when 'andy' then 'welcome_v1'
    else b.first_value_profile
  end
  from atum.apps a
  left join atum_private.app_bots b on b.app_id=a.id
  where a.id=d.app_id
    and d.first_value_profile is null
    and (a.slug in ('moon','andy') or b.first_value_profile is not null);

create or replace function atum_private.guard_app_onboarding_first_value_profile() returns trigger
language plpgsql set search_path=pg_catalog,pg_temp as $$
begin
  if new.first_value_profile is distinct from old.first_value_profile then
    raise exception 'app_onboarding_first_value_profile_immutable' using errcode='55000';
  end if;
  return new;
end $$;
revoke all on function atum_private.guard_app_onboarding_first_value_profile()
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
drop trigger if exists app_onboarding_first_value_profile_immutable on atum_private.app_onboarding_first_value_deliveries;
create trigger app_onboarding_first_value_profile_immutable
  before update of first_value_profile on atum_private.app_onboarding_first_value_deliveries
  for each row execute function atum_private.guard_app_onboarding_first_value_profile();

-- 3. Replace both CHECK constraints by name to admit skipped_unsupported.
alter table atum_private.app_onboarding_first_value_deliveries
  drop constraint app_onboarding_first_value_deliveries_state_check,
  drop constraint app_onboarding_first_value_deliveries_check,
  add constraint app_onboarding_first_value_deliveries_state_check
    check (state in ('pending','delivering','delivered','skipped_unsupported')),
  add constraint app_onboarding_first_value_deliveries_check
    check ((state='pending' and lease_token is null and lease_expires_at is null and delivered_at is null
            and event_id is null and marker is null and response_digest is null)
        or (state='delivering' and lease_token is not null and lease_expires_at is not null and delivered_at is null
            and event_id is null and marker is null and response_digest is null)
        or (state='delivered' and lease_token is null and lease_expires_at is null and delivered_at is not null
            and event_id is not null and marker is not null and response_digest is not null)
        or (state='skipped_unsupported' and lease_token is null and lease_expires_at is null and delivered_at is null
            and event_id is null and marker is null and response_digest is null
            and last_error_code is not null and last_error_code='profile_unsupported'));

-- 4. One-time reconciliation of any pending deliveries with a null snapshot.
do $$
declare reconciled integer;
begin
  update atum_private.app_onboarding_first_value_deliveries
    set state='skipped_unsupported',
        last_error_code='profile_unsupported',
        updated_at=clock_timestamp()
    where state='pending' and first_value_profile is null;
  get diagnostics reconciled = row_count;
  raise notice '0650 reconciled % pending unsupported first-value delivery rows', reconciled;
end $$;

-- 5. Redefine all five participating functions.
create or replace function atum_private.enqueue_app_onboarding_first_value() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare initiation atum.app_link_initiations; claim atum.app_claims; profile text;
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
    select b.first_value_profile into profile from atum_private.app_bots b where b.app_id=claim.app_id;
    if profile is null then return new; end if;
    select i.* into initiation from atum.app_link_initiations i
      where i.attached_claim_id=claim.id and i.principal=claim.principal and i.app_id=claim.app_id
        and i.return_consumed_at is not null
      order by i.issued_at desc,i.id desc limit 1;
    if not found then
      raise exception 'app_onboarding_first_value_initiation_missing' using errcode='55000';
    end if;
    insert into atum_private.app_onboarding_first_value_deliveries(
      principal,app_id,app_version_id,initiation_id,claim_id,installation_id,link_epoch,pairwise_subject,first_value_profile)
    values(claim.principal,claim.app_id,claim.app_version_id,initiation.id,claim.id,
      new.installation_id,new.link_epoch,claim.pairwise_subject,profile)
    on conflict (principal,app_id,initiation_id) do nothing;
  end if;
  return new;
end $$;

create or replace function atum.claim_app_onboarding_first_value_delivery(lease_seconds integer default 60, target_slug text default null)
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
      d.attempts,d.content,d.content_digest,d.first_value_profile,b.slug,b.matrix_user as bot_user_id,r.room_id,c.locale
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
    where d.state='pending' and d.first_value_profile is not null and d.next_attempt_at<=now_at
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
    'lease_token',token,'app_slug',selected.slug,'first_value_profile',selected.first_value_profile,
    'app_version_id',selected.app_version_id,
    'pairwise_subject',selected.pairwise_subject,'installation_id',selected.installation_id,
    'link_epoch',selected.link_epoch,'room_id',selected.room_id,'bot_user_id',selected.bot_user_id,
    'locale',selected.locale,'content',selected.content,'content_digest',selected.content_digest);
end $$;

create or replace function atum.prepare_app_onboarding_first_value_delivery(
  target_delivery_id uuid,target_lease_token uuid,event_content jsonb)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.app_onboarding_first_value_deliveries; slug text; bot_profile text; marker text;
begin
  select * into d from atum_private.app_onboarding_first_value_deliveries where delivery_id=target_delivery_id for update;
  if not found or d.state<>'delivering' or d.lease_token is distinct from target_lease_token
    or d.lease_expires_at<=clock_timestamp() or not atum_private.app_onboarding_first_value_current(d.delivery_id) then
    raise exception 'app_onboarding_first_value_lease_invalid' using errcode='42501';
  end if;
  select b.slug,b.first_value_profile into slug,bot_profile from atum_private.app_bots b where b.app_id=d.app_id;
  if d.first_value_profile is null or bot_profile is null
    or d.first_value_profile is distinct from bot_profile then
    raise exception 'app_onboarding_first_value_profile_mismatch' using errcode='42501';
  end if;
  marker:=case when event_content is not null and jsonb_typeof(event_content)='object'
    then event_content#>>'{com.atum.app_onboarding,marker}' else null end;
  if event_content is null or jsonb_typeof(event_content)<>'object'
    or event_content->>'msgtype' is distinct from 'm.text'
    or coalesce(char_length(event_content->>'body'),0) not between 1 and 16000
    or event_content#>>'{com.atum.app_onboarding,delivery_id}' is distinct from d.delivery_id::text
    or event_content#>>'{com.atum.app_onboarding,app_slug}' is distinct from slug
    or event_content#>>'{com.atum.app_onboarding,profile}' is distinct from 'atum.app-onboarding-first-value/1'
    or marker is null
    or (d.first_value_profile='teaser_v1' and marker not in ('fresh_teaser','returning'))
    or (d.first_value_profile='welcome_v1' and marker is distinct from 'welcome')
    or d.first_value_profile not in ('teaser_v1','welcome_v1') then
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

create or replace function atum.settle_app_onboarding_first_value_delivery(
  target_delivery_id uuid,target_lease_token uuid,delivered boolean,
  response_event_id text,response_marker text,response_digest text,
  failure_error_code text,retry_after_seconds integer default 30)
returns text language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare row atum_private.app_onboarding_first_value_deliveries; bot_profile text; now_at timestamptz:=clock_timestamp();
begin
  select * into row from atum_private.app_onboarding_first_value_deliveries
    where delivery_id=target_delivery_id for update;
  if not found or row.state<>'delivering' or row.lease_token is distinct from target_lease_token
    or row.lease_expires_at<=now_at then
    raise exception 'app_onboarding_first_value_lease_invalid' using errcode='42501';
  end if;
  if delivered then
    select b.first_value_profile into bot_profile from atum_private.app_bots b where b.app_id=row.app_id;
    if row.first_value_profile is null or bot_profile is null
      or row.first_value_profile is distinct from bot_profile then
      raise exception 'app_onboarding_first_value_profile_mismatch' using errcode='42501';
    end if;
    if response_event_id is null or char_length(response_event_id) not between 2 and 1024
      or response_event_id not like '$%' or response_digest is null or response_digest !~ '^[a-f0-9]{64}$'
      or response_marker is null
      or (row.first_value_profile='teaser_v1' and response_marker not in ('fresh_teaser','returning'))
      or (row.first_value_profile='welcome_v1' and response_marker is distinct from 'welcome')
      or row.first_value_profile not in ('teaser_v1','welcome_v1')
      or failure_error_code is not null then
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

create or replace function atum.app_bot_onboarding_first_value(
  p_host uuid,p_digest text,p_slug text,p_instance uuid,p_operation text,
  p_delivery uuid default null,p_lease uuid default null,p_event_id text default null)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; d atum_private.app_onboarding_first_value_deliveries;
  result jsonb; person text; settled text; marker text;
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
    if d.first_value_profile is null or b.first_value_profile is null
      or d.first_value_profile is distinct from b.first_value_profile then
      raise exception 'app_onboarding_first_value_profile_mismatch' using errcode='42501';
    end if;
    marker:=d.content#>>'{com.atum.app_onboarding,marker}';
    if marker is null
      or (d.first_value_profile='teaser_v1' and marker not in ('fresh_teaser','returning'))
      or (d.first_value_profile='welcome_v1' and marker is distinct from 'welcome')
      or d.first_value_profile not in ('teaser_v1','welcome_v1') then
      raise exception 'app_onboarding_first_value_profile_mismatch' using errcode='42501';
    end if;
    result:=jsonb_build_object('delivery_id',d.delivery_id,'lease_token',d.lease_token,'room_id',d.room_id,
      'bot_user_id',d.bot_user_id,'app_slug',p_slug,'first_value_profile',d.first_value_profile,
      'content',d.content,'content_digest',d.content_digest,
      'created_at',floor(extract(epoch from d.created_at)*1000)::bigint);
  end if;
  select h.matrix_user into person from atum_private.human_matrix_users h where h.principal=d.principal;
  if person is null then raise exception 'app_bot_person_missing' using errcode='42501'; end if;
  return result || jsonb_build_object('person_user_id',person);
end $$;

revoke all on function atum_private.enqueue_app_onboarding_first_value()
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.claim_app_onboarding_first_value_delivery(integer,text),
  atum.prepare_app_onboarding_first_value_delivery(uuid,uuid,jsonb),
  atum.settle_app_onboarding_first_value_delivery(uuid,uuid,boolean,text,text,text,text,integer),
  atum.app_bot_onboarding_first_value(uuid,text,text,uuid,text,uuid,uuid,text)
  from public,anon,authenticated;
grant execute on function atum.claim_app_onboarding_first_value_delivery(integer,text),
  atum.prepare_app_onboarding_first_value_delivery(uuid,uuid,jsonb),
  atum.settle_app_onboarding_first_value_delivery(uuid,uuid,boolean,text,text,text,text,integer),
  atum.app_bot_onboarding_first_value(uuid,text,text,uuid,text,uuid,uuid,text)
  to service_role;

commit;
