-- Prepared rollback for 0650 (Plug-and-Play Wave A, Slice A2, PR 2):
-- restores the exact 0260 predecessor bodies of all five functions 0650 redefines
-- and restores both original CHECK constraints on
-- atum_private.app_onboarding_first_value_deliveries ONLY when no
-- `skipped_unsupported` row exists.
--
-- Kept on purpose:
--   - atum_private.app_bots.first_value_profile (and its column CHECK constraint)
--   - atum_private.app_onboarding_first_value_deliveries.first_value_profile
--     (and its column CHECK constraint)
-- Both the pre-A2-PR1 reader and the A2-PR1 reader (`resolveFirstValueProfile`)
-- continue working cleanly after rollback because the restored 0260 functions omit
-- `first_value_profile` from the internal lease projection.
-- Re-running supabase/migrations/0650_app_onboarding_first_value_profile.sql after
-- this rollback cleanly re-applies 0650.
begin;
set local lock_timeout='5s';

-- Refuse rather than clobber a successor, run twice, or violate constraints when
-- any `skipped_unsupported` delivery row exists.
do $$ begin
  if md5((select prosrc from pg_proc where oid='atum_private.enqueue_app_onboarding_first_value()'::regprocedure))
      is distinct from '28bb544245c78931812467d445bfada0'
    or md5((select prosrc from pg_proc where oid='atum.claim_app_onboarding_first_value_delivery(integer,text)'::regprocedure))
      is distinct from 'b9ea28cd08077c21048b7794a962c12e'
    or md5((select prosrc from pg_proc where oid='atum.prepare_app_onboarding_first_value_delivery(uuid,uuid,jsonb)'::regprocedure))
      is distinct from '841586305fc84c5c4570cc8e9d33bc9f'
    or md5((select prosrc from pg_proc where oid='atum.settle_app_onboarding_first_value_delivery(uuid,uuid,boolean,text,text,text,text,integer)'::regprocedure))
      is distinct from 'b7e858933dfeb374bf6772ab50c7e9a6'
    or md5((select prosrc from pg_proc where oid='atum.app_bot_onboarding_first_value(uuid,text,text,uuid,text,uuid,uuid,text)'::regprocedure))
      is distinct from '0e5fc24bed1b94758cd8724ddbb5dbcd' then
    raise exception '0650 rollback refused: successor bodies changed';
  end if;
  if exists(
    select 1 from atum_private.app_onboarding_first_value_deliveries
    where state='skipped_unsupported'
  ) then
    raise exception '0650 rollback refused: skipped_unsupported delivery rows exist';
  end if;
end $$;

alter table atum_private.app_onboarding_first_value_deliveries
  drop constraint app_onboarding_first_value_deliveries_state_check,
  drop constraint app_onboarding_first_value_deliveries_check,
  add constraint app_onboarding_first_value_deliveries_state_check
    check (state in ('pending','delivering','delivered')),
  add constraint app_onboarding_first_value_deliveries_check
    check ((state='pending' and lease_token is null and lease_expires_at is null and delivered_at is null
            and event_id is null and marker is null and response_digest is null)
        or (state='delivering' and lease_token is not null and lease_expires_at is not null and delivered_at is null
            and event_id is null and marker is null and response_digest is null)
        or (state='delivered' and lease_token is null and lease_expires_at is null and delivered_at is not null
            and event_id is not null and marker is not null and response_digest is not null));

drop trigger if exists app_onboarding_first_value_profile_immutable on atum_private.app_onboarding_first_value_deliveries;
drop function if exists atum_private.guard_app_onboarding_first_value_profile();

create or replace function atum_private.enqueue_app_onboarding_first_value() returns trigger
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

create or replace function atum.prepare_app_onboarding_first_value_delivery(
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

create or replace function atum.settle_app_onboarding_first_value_delivery(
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

create or replace function atum.app_bot_onboarding_first_value(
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
