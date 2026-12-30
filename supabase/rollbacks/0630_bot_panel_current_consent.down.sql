-- Prepared rollback for 0630: restores the exact predecessor bodies of the two functions 0630
-- redefines and drops its private predicate, nothing else.
--   atum.matrix_issue_app_launch_code_for_version -> 0411 body (no consent check at issue)
--   atum.bot_panel_launch_authorized              -> 0400 body (no consent check at redemption/activation)
-- After this, a v2 signed panel is again issued and redeemed without current bot consent (the 0630
-- defect). No row is written by 0630, so there is no data to restore; launch codes issued under 0630
-- stay valid under the restored, looser rule. Refuses unless the live bodies are exactly 0630's.
begin;

do $$ begin
  if md5((select prosrc from pg_proc
      where oid='atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text)'::regprocedure))
      is distinct from '43e6924a7d58d49b2a21cc1370ae551a'
    or md5((select prosrc from pg_proc where oid='atum.bot_panel_launch_authorized(uuid,uuid)'::regprocedure))
      is distinct from '816e34b9c0bb6aabcc5cfb1c7e929f43'
    or to_regprocedure('atum_private.bot_panel_consent_state(uuid,uuid,timestamptz)') is null then
    raise exception '0630 rollback refused: live bodies are not 0630''s';
  end if;
end $$;

-- 0411 body, verbatim.
create or replace function atum.matrix_issue_app_launch_code_for_version(
 target_principal uuid,target_app_id uuid,expected_app_version_id uuid,target_route_id text,
 target_desktop_generation integer,candidate_code_hash text,target_issuer text,target_audience text
) returns jsonb language plpgsql security definer set search_path='' as $$
declare a atum_private.bot_api_apps; b atum_private.bot_panel_bindings; endpoint atum.app_launch_endpoints;
 app atum.apps; subject jsonb; key text; launch uuid:=gen_random_uuid(); issued timestamptz:=date_trunc('milliseconds',clock_timestamp());
 expires timestamptz; canonical text; u bigint; ref text;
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
 perform atum.matrix_bot_panel_status(target_principal,target_app_id);
 select * into b from atum_private.bot_panel_bindings where app_id=target_app_id and principal=target_principal for update;
 if b.linked=false then raise exception 'app_launch_not_linked' using errcode='42501'; end if;
 ref:=atum_private.bot_api_person_ref(target_principal);
 if ref is null then raise exception 'bot_api_person_unrecorded' using errcode='55000'; end if;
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

-- 0400 body, verbatim.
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
     and launch_profile='atum.app-launch/2' and approved_audience=c.payload_utf8::jsonb->>'audience' and c.route_id=any(session_route_ids));
end $$;

drop function atum_private.bot_panel_consent_state(uuid,uuid,timestamptz);
revoke all on function atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text) from public,anon,authenticated;
grant execute on function atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text) to service_role;
revoke all on function atum.bot_panel_launch_authorized(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.bot_panel_launch_authorized(uuid,uuid) to service_role;
commit;
