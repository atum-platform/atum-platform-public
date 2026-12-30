-- 0258: platform half of atum.mobile-native-api/1.3, atum.app-bots/1.1
-- and atum.claims/2.1.
--
-- This admits the already configured iOS domain client to the existing app
-- onboarding authority. It adds no app route, app version, launch shape,
-- cohort, provider setting or disclosure activation. Moon remains at disclosure
-- 2 and Andy at 1 until both new readers have shipped; a later owner-reviewed
-- activation changes those rows to 3 and 2.
--
-- Rollback: supabase/rollbacks/0258_app_onboarding_provider.down.sql. It refuses
-- once an iOS initiation or consent exists because those facts are not safely
-- representable by the predecessor constraints.
begin;
set local lock_timeout = '10s';

do $guard$
declare moon_version integer; andy_version integer;
begin
  select disclosure_version into moon_version from atum_private.app_bots where slug='moon' for update;
  select disclosure_version into andy_version from atum_private.app_bots where slug='andy' for update;
  if moon_version is distinct from 2 or andy_version is distinct from 1 then
    raise exception '0258 refused: disclosure activation moved before both readers shipped';
  end if;
  if to_regprocedure('atum.matrix_confirm_app_link(uuid,uuid,uuid,text)') is null
    or to_regprocedure('atum.matrix_issue_app_link_initiation_v2(uuid,uuid,text,text,text,text,integer,integer)') is null
    or to_regprocedure('atum.app_bot_consent(uuid,text,integer,text)') is null then
    raise exception '0258 refused: app onboarding predecessor is incomplete';
  end if;
end $guard$;

-- Keep the public helper for the provider handoff, and add a paired helper for
-- the stored origin/redirect invariant. The HTTPS form is one exact host/path;
-- it has no port, query, fragment, credentials, escaping or trailing slash.
create or replace function atum_private.valid_matrix_link_return(uri text) returns boolean
language sql immutable set search_path='' as $$
  select coalesce(
    (uri ~ '^http://127[.]0[.]0[.]1:[1-9][0-9]{3,4}/atum/app-link/[A-Za-z0-9_-]{43}$'
      and case when uri ~ '^http://127[.]0[.]0[.]1:[1-9][0-9]{3,4}/' then
        split_part(split_part(uri,'/',3),':',2)::integer between 1024 and 65535 else false end)
    or uri ~ '^https://api[.]atumplatform[.]com/atum/app-link/[A-Za-z0-9_-]{43}$',false);
$$;
revoke all on function atum_private.valid_matrix_link_return(text) from public,anon,authenticated,service_role;

create function atum_private.valid_matrix_link_return(uri text,candidate_origin text) returns boolean
language sql immutable set search_path='' as $$
  select case candidate_origin
    when 'desktop' then coalesce(uri ~ '^http://127[.]0[.]0[.]1:[1-9][0-9]{3,4}/atum/app-link/[A-Za-z0-9_-]{43}$'
      and case when uri ~ '^http://127[.]0[.]0[.]1:[1-9][0-9]{3,4}/' then
        split_part(split_part(uri,'/',3),':',2)::integer between 1024 and 65535 else false end,false)
    when 'ios' then coalesce(uri ~ '^https://api[.]atumplatform[.]com/atum/app-link/[A-Za-z0-9_-]{43}$',false)
    else false end;
$$;
revoke all on function atum_private.valid_matrix_link_return(text,text) from public,anon,authenticated,service_role;

alter table atum.app_link_initiations
  drop constraint app_link_initiations_origin_check,
  drop constraint matrix_return_owner,
  drop constraint matrix_return_uri_valid,
  add constraint app_link_initiations_origin_check check (origin in ('desktop','browser','ios')),
  add constraint matrix_return_owner check (
    return_redirect_uri is null or (principal is not null and origin in ('desktop','ios'))),
  add constraint matrix_return_uri_valid check (
    return_redirect_uri is null or atum_private.valid_matrix_link_return(return_redirect_uri,origin));

-- The native client class is supplied only by the Shell after MAS
-- introspection. The lower private issuer still sees 'desktop' while it creates
-- and supersedes rows; the wrapper stores the final iOS origin and redirect in
-- the same transaction before any row is observable.
create or replace function atum.matrix_issue_app_link_initiation_v2(
  target_principal uuid,target_app_id uuid,candidate_origin text,candidate_ticket_hash text,
  candidate_provider_attempt_hash text,candidate_redirect_uri text,
  ticket_ttl_seconds integer default 120,binding_ttl_seconds integer default 1800)
returns jsonb language plpgsql security definer set search_path='' as $$
declare issued jsonb; initiation_id uuid;
begin
  if candidate_origin not in ('desktop','ios')
    or not atum_private.valid_matrix_link_return(candidate_redirect_uri,candidate_origin)
    then raise exception 'link_initiation_invalid_request' using errcode='22023'; end if;
  issued:=atum_private.issue_app_link_initiation_v2_owned(null,target_principal,target_app_id,'desktop',
    candidate_ticket_hash,candidate_provider_attempt_hash,ticket_ttl_seconds,binding_ttl_seconds);
  initiation_id:=(issued->>'initiation_id')::uuid;
  update atum.app_link_initiations
    set origin=candidate_origin,return_redirect_uri=candidate_redirect_uri
    where id=initiation_id and principal=target_principal and app_id=target_app_id;
  if not found then raise exception 'link_initiation_issue_failed' using errcode='55000'; end if;
  return issued;
end $$;
revoke all on function atum.matrix_issue_app_link_initiation_v2(uuid,uuid,text,text,text,text,integer,integer)
  from public,anon,authenticated;
grant execute on function atum.matrix_issue_app_link_initiation_v2(uuid,uuid,text,text,text,text,integer,integer)
  to service_role;

alter table atum_private.app_bot_consents
  drop constraint app_bot_consents_accepted_via_check,
  add constraint app_bot_consents_accepted_via_check check (accepted_via in ('desktop','ios'));

-- `p_accepted_via` is not an HTTP field. The Shell derives it from the
-- admitted MAS client id and calls this service-role-only function. The four-
-- argument predecessor remains for internal old-client compatibility and is
-- permanently desktop-derived.
create function atum.app_bot_consent(p_principal uuid,p_slug text,p_version integer,p_locale text,p_accepted_via text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots;
begin
  select * into b from atum_private.app_bots where slug=p_slug;
  if not found or p_locale not in ('vi','en','ja','zh','zh-hant')
    or p_accepted_via not in ('desktop','ios')
    then raise exception 'app_bot_invalid' using errcode='22023'; end if;
  if p_version<>b.disclosure_version
    then raise exception 'disclosure_version_stale' using errcode='PT409'; end if;
  if not exists(select 1 from atum.principals where id=p_principal and kind='human' and state='active')
    then raise exception 'matrix_denied' using errcode='42501'; end if;
  insert into atum_private.app_bot_consents(
    principal,app_id,disclosure_version,locale,accepted_via,revoked_at)
  values(p_principal,b.app_id,p_version,p_locale,p_accepted_via,null)
  on conflict(principal,app_id) do update set
    disclosure_version=excluded.disclosure_version,locale=excluded.locale,
    accepted_via=excluded.accepted_via,accepted_at=clock_timestamp(),revoked_at=null;
  return atum.app_bot_status(p_principal,p_slug);
end $$;
revoke all on function atum.app_bot_consent(uuid,text,integer,text,text) from public,anon,authenticated;
grant execute on function atum.app_bot_consent(uuid,text,integer,text,text) to service_role;

create or replace function atum.app_bot_consent(p_principal uuid,p_slug text,p_version integer,p_locale text)
returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum.app_bot_consent(p_principal,p_slug,p_version,p_locale,'desktop');
$$;
revoke all on function atum.app_bot_consent(uuid,text,integer,text) from public,anon,authenticated;
grant execute on function atum.app_bot_consent(uuid,text,integer,text) to service_role;

-- Guarded auto-confirm transports the two visible decisions; it grants
-- nothing by assertion. This transaction re-reads the current bot disclosure,
-- unrevoked consent, transport provenance, latest provider-bound attempt and
-- attached claim before the established one-time return authority commits.
create function atum.matrix_confirm_app_link_guarded(
  target_principal uuid,target_app_id uuid,target_initiation_id uuid,candidate_return_code_hash text,
  candidate_origin text,candidate_disclosure_version integer,candidate_exact_pair_source text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  initiation atum.app_link_initiations;
  bot atum_private.app_bots;
  consent atum_private.app_bot_consents;
begin
  if candidate_origin not in ('desktop','ios') or candidate_exact_pair_source is distinct from 'provider_page'
    then raise exception 'matrix_return_denied' using errcode='42501'; end if;
  perform atum_private.require_app_owner(null,target_principal);
  perform pg_advisory_xact_lock(atum_private.app_owner_lock_key('identity',target_app_id,null,target_principal));
  select * into initiation from atum.app_link_initiations
    where id=target_initiation_id and principal=target_principal and app_id=target_app_id for update;
  if not found or initiation.origin is distinct from candidate_origin
    or not atum_private.valid_matrix_link_return(initiation.return_redirect_uri,initiation.origin)
    or initiation.state not in ('bound','consumed')
    or (initiation.state='bound' and initiation.superseded_by_initiation_id is not null)
    or initiation.attached_claim_id is null
    or not exists(select 1 from atum.app_claims claim
      where claim.id=initiation.attached_claim_id and claim.app_id=target_app_id
        and claim.link_attempt_hash=initiation.provider_attempt_hash
        and claim.status in ('pending','redeemed')
        and (claim.principal is null or claim.principal=target_principal))
    then raise exception 'matrix_return_denied' using errcode='42501'; end if;

  select * into bot from atum_private.app_bots where app_id=target_app_id for share;
  if not found or candidate_disclosure_version is distinct from bot.disclosure_version
    then raise exception 'disclosure_version_stale' using errcode='PT409'; end if;
  select * into consent from atum_private.app_bot_consents
    where principal=target_principal and app_id=target_app_id for share;
  if not found or consent.revoked_at is not null
    or consent.disclosure_version is distinct from bot.disclosure_version
    then raise exception 'disclosure_version_stale' using errcode='PT409'; end if;
  if consent.accepted_via is distinct from candidate_origin
    then raise exception 'matrix_return_denied' using errcode='42501'; end if;

  return atum.matrix_confirm_app_link(target_principal,target_app_id,target_initiation_id,candidate_return_code_hash);
end $$;
revoke all on function atum.matrix_confirm_app_link_guarded(uuid,uuid,uuid,text,text,integer,text)
  from public,anon,authenticated;
grant execute on function atum.matrix_confirm_app_link_guarded(uuid,uuid,uuid,text,text,integer,text)
  to service_role;

commit;
