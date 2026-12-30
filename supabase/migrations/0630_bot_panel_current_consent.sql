-- 0630: a Bot API v2 signed panel requires the person's current consent to the bot.
--
-- Defect: 0400/0403/0411 issue, redeem and authorize an `atum.app-launch/2` panel launch without
-- asking whether the person has accepted the bot's current disclosure. The app-owned binding
-- (`bot_panel_bindings`) only says whether the independent specialist has linked; it is not consent.
-- So a person who withdrew consent, or whose consent names an older disclosure version, still
-- received a signed panel, and a launch issued under consent stayed redeemable after a withdrawal.
--
-- Fix: one private predicate, atum_private.bot_panel_consent_state(bot, principal, at), reusing the
-- existing consent rule rather than inventing one:
--   - catalog (0629 atum.app_bot_catalog): only a bot with a bound Matrix identity is listed;
--   - membership (0629 atum_private.bot_api_sender_eligible over the 0411 person reference): the
--     panel admits exactly whom Bot API chat admits (active bot: everyone; acceptance: the named
--     cohort; any other state: nobody);
--   - version (0185/0629 catalog `accepted`): an unrevoked consent row at the bot's current
--     disclosure_version, accepted no later than `at`.
-- `at` is the launch's issue time, so a consent withdrawn or re-accepted (any re-accept stamps a new
-- accepted_at) after issue never revives an older launch. Issue (0411 body) refuses before any
-- attempt, binding, pairwise ID or code is written: no current consent -> `app_launch_not_linked`
-- (the 0266 consent-backed launch refusal; Shell 403 `not_linked`), catalog or membership miss ->
-- `app_launch_app_unavailable` (Shell 403, the cohort-hiding answer). bot_panel_launch_authorized
-- (0400 body), which both redemption and activation call, adds the same predicate at issue time.
-- The predicate takes FOR SHARE on the bot and consent rows, so a withdrawal or disclosure bump
-- serialises after an in-flight issue/redemption and is seen by every later one.
--
-- Unchanged: the v1 launch path (delegated before any of this), the app-owned binding revision and
-- `linked` checks, the 0411 person reference and its `bot_api_person_unrecorded` refusal, the signed
-- payload bytes, grants on every public function. Client trust: the predicate is private
-- (no grant to any client role, service_role included); no column or table is added.
--
-- Rollback: supabase/rollbacks/0630_bot_panel_current_consent.down.sql restores the exact 0411 issue
-- body and 0400 authorization body and drops the predicate.
begin;

do $$ begin
  if to_regprocedure('atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text)') is null
    or to_regprocedure('atum.bot_panel_launch_authorized(uuid,uuid)') is null
    or to_regprocedure('atum_private.bot_api_person_ref(uuid)') is null
    or to_regprocedure('atum_private.bot_api_sender_eligible(uuid,text)') is null
    or to_regclass('atum_private.app_bot_consents') is null then
    raise exception '0630 refused: panel or consent predecessors are absent';
  end if;
  if md5((select prosrc from pg_proc
      where oid='atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text)'::regprocedure))
      is distinct from '32fd7a4c59ee4d7282942e2d835b8c10'
    or md5((select prosrc from pg_proc where oid='atum.bot_panel_launch_authorized(uuid,uuid)'::regprocedure))
      is distinct from '0b6bafca3015cc25dc5a206e279a7db3' then
    raise exception '0630 refused: predecessor bodies changed';
  end if;
end $$;

-- 'current' | 'consent_required' | 'unavailable'. Never raises; null inputs are 'unavailable'.
create function atum_private.bot_panel_consent_state(p_bot uuid,p_principal uuid,p_at timestamptz) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; ref text;
begin
  if p_bot is null or p_principal is null or p_at is null then return 'unavailable'; end if;
  -- Catalog: atum.app_bot_catalog (0629) lists only a bot whose Matrix identity is bound.
  select * into b from atum_private.app_bots where app_id=p_bot and matrix_user is not null for share;
  if not found then return 'unavailable'; end if;
  -- Membership: the Bot API admission predicate (0629) under the chat reference (0411).
  ref:=atum_private.bot_api_person_ref(p_principal);
  if ref is null or not atum_private.bot_api_sender_eligible(b.app_id,ref) then return 'unavailable'; end if;
  -- Version: the catalog's `accepted` rule, accepted no later than the launch (ms, as issued_at is).
  perform 1 from atum_private.app_bot_consents c
    where c.principal=p_principal and c.app_id=b.app_id and c.revoked_at is null
      and c.disclosure_version=b.disclosure_version
      and date_trunc('milliseconds',c.accepted_at)<=p_at
    for share;
  return case when found then 'current' else 'consent_required' end;
end $$;
revoke all on function atum_private.bot_panel_consent_state(uuid,uuid,timestamptz)
  from public,anon,authenticated,service_role;

-- 0411 body; the only change is the consent block before matrix_bot_panel_status (which writes the
-- binding and attempt), with the 0411 person-reference refusal moved ahead of it unchanged.
create or replace function atum.matrix_issue_app_launch_code_for_version(
 target_principal uuid,target_app_id uuid,expected_app_version_id uuid,target_route_id text,
 target_desktop_generation integer,candidate_code_hash text,target_issuer text,target_audience text
) returns jsonb language plpgsql security definer set search_path='' as $$
declare a atum_private.bot_api_apps; b atum_private.bot_panel_bindings; endpoint atum.app_launch_endpoints;
 app atum.apps; subject jsonb; key text; launch uuid:=gen_random_uuid(); issued timestamptz:=date_trunc('milliseconds',clock_timestamp());
 expires timestamptz; canonical text; u bigint; ref text; consent text;
begin
 select * into endpoint from atum.app_launch_endpoints where app_id=target_app_id and app_version_id=expected_app_version_id for share;
 if endpoint.launch_profile is distinct from 'atum.app-launch/2' then
   return atum.matrix_issue_app_launch_code_for_version_pre_0400(target_principal,target_app_id,expected_app_version_id,
     target_route_id,target_desktop_generation,candidate_code_hash,target_issuer,target_audience);
 end if;
 perform atum_private.require_app_owner(null::uuid,target_principal);
 a:=atum_private.bot_api_app(target_app_id);
 select * into app from atum.apps where id=target_app_id for share;
 if app.active_version_id is distinct from expected_app_version_id or endpoint.app_version_id is distinct from expected_app_version_id
   or app.status<>'active' or app.launch_policy='disabled' or not endpoint.enabled
   or a.transport_mode<>'bot_api' or a.access_revoked_at is not null
   or not exists(select 1 from atum.app_launch_eligible_apps where app_id=target_app_id and not cohort_gated)
   then raise exception 'app_launch_app_unavailable' using errcode='42501'; end if;
 if not (target_route_id=any(endpoint.session_route_ids)) then raise exception 'app_launch_route_unknown' using errcode='22023'; end if;
 if not atum_private.app_launch_origin_valid(target_issuer) or not atum_private.app_launch_origin_valid(target_audience)
   or candidate_code_hash is null or candidate_code_hash !~ '^[a-f0-9]{64}$'
   or target_desktop_generation is null or target_desktop_generation<0 then raise exception 'app_launch_invalid_request'; end if;
 -- The audience is the approved version's web origin, never caller-selected.
 if target_audience is distinct from endpoint.approved_audience then
   raise exception 'app_launch_invalid_request'; end if;
 ref:=atum_private.bot_api_person_ref(target_principal);
 if ref is null then raise exception 'bot_api_person_unrecorded' using errcode='55000'; end if;
 -- 0630: current consent to the bot (catalog, membership, disclosure version) before any write.
 consent:=atum_private.bot_panel_consent_state(a.bot_id,target_principal,issued);
 if consent='unavailable' then raise exception 'app_launch_app_unavailable' using errcode='42501'; end if;
 if consent<>'current' then raise exception 'app_launch_not_linked' using errcode='42501'; end if;
 perform atum.matrix_bot_panel_status(target_principal,target_app_id);
 select * into b from atum_private.bot_panel_bindings where app_id=target_app_id and principal=target_principal for update;
 if b.linked=false then raise exception 'app_launch_not_linked' using errcode='42501'; end if;
 u:=atum.bot_api_pairwise_id(target_app_id,'person',ref);
 subject:=jsonb_build_object('kind','bot_api','bot_id',a.bot_id,'user_id',u,'binding_revision',b.revision);
 select key_id into key from atum.app_launch_signing_keys where state='signing' for share;
 if key is null then raise exception 'app_launch_signing_key_unavailable'; end if;
 expires:=issued+interval '60 seconds';
 canonical:=jsonb_build_object('profile','atum.app-launch/2','issuer',target_issuer,'audience',target_audience,
   'purpose','app_launch','operation','session.create','app_id',target_app_id,'app_version_id',expected_app_version_id,
   'protocol_version',0,'key_id',key,'issued_at',to_char(issued at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
   'expires_at',to_char(expires at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
   'launch',jsonb_build_object('launch_id',launch,'route_id',target_route_id),'subject',subject,'surface','panel',
   'embed',case when endpoint.embed_host then jsonb_build_object('profile','atum.panel/1','chrome','host') else null end)::text;
 insert into atum.app_launch_codes(id,app_id,app_version_id,principal,link_state,route_id,code_hash,desktop_generation,
   signing_key_id,payload_utf8,issued_at,expires_at,bot_subject)
 values(launch,target_app_id,expected_app_version_id,target_principal,'shadow',target_route_id,candidate_code_hash,
   target_desktop_generation,key,canonical,issued,expires,subject);
 perform atum_private.record_app_launch_event(launch,target_app_id,expected_app_version_id,target_route_id,key,'issued',null);
 return jsonb_build_object('launch_id',launch,'path',endpoint.path,'expires_at',to_char(expires at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'));
end $$;

-- 0400 body; the only change is the final consent clause, evaluated at the launch's issue time.
-- atum.bot_panel_redeem (redemption, replay included) and atum.bot_panel_authorize (activation) call it.
create or replace function atum.bot_panel_launch_authorized(p_app uuid,p_launch uuid) returns boolean
language plpgsql security definer set search_path='' as $$
declare c atum.app_launch_codes; b atum_private.bot_panel_bindings; a atum_private.bot_api_apps;
begin
 a:=atum_private.bot_api_app(p_app);
 select * into c from atum.app_launch_codes where id=p_launch and app_id=p_app;
 perform 1 from atum.app_launch_endpoints where app_id=p_app for share;
 if c.id is null or c.bot_subject is null or c.expires_at<=clock_timestamp() then return false; end if;
 select * into b from atum_private.bot_panel_bindings where app_id=p_app and principal=c.principal for share;
 return b.revision::text=c.bot_subject->>'binding_revision' and b.linked is distinct from false
   and a.access_revoked_at is null and a.transport_mode='bot_api'
   and exists(select 1 from atum.app_launch_eligible_apps where app_id=p_app and not cohort_gated)
   and exists(select 1 from atum.principals p join atum.principal_identities i on i.principal=p.id where p.id=c.principal and p.kind='human' and p.state='active')
   and exists(select 1 from atum.apps where id=p_app and status='active' and launch_policy<>'disabled' and active_version_id=c.app_version_id)
   and exists(select 1 from atum.app_launch_endpoints where app_id=p_app and enabled and app_version_id=c.app_version_id
     and launch_profile='atum.app-launch/2' and approved_audience=c.payload_utf8::jsonb->>'audience' and c.route_id=any(session_route_ids))
   and atum_private.bot_panel_consent_state(a.bot_id,c.principal,c.issued_at)='current';
end $$;

-- create or replace keeps the existing ACLs; restate them so the grant surface is explicit.
revoke all on function atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text) from public,anon,authenticated;
grant execute on function atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text) to service_role;
revoke all on function atum.bot_panel_launch_authorized(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.bot_panel_launch_authorized(uuid,uuid) to service_role;
commit;
