-- 0411: the Bot API panel launch names the person exactly as Moon's chat does.
--
-- Defect (owner, 2026-11-06): the Moon side panel said "not linked" while the owner chatted with Moon normally.
-- The chat path admits a message with `sender_principal_ref` = the sender's Matrix user ID (`@minh:atumplatform.com`),
-- so Moon's chat identity is `bot_api_pairwise_id(app,'person','@minh:atumplatform.com')`. 0400/0403 built the panel
-- subject from `principal::text`, a different pairwise ref, so the panel launch carried a second, unrelated numeric
-- user ID that no app can have bound. Moon therefore answered `not_linked` on every panel launch, and a link made in chat
-- could never complete a panel attempt either (the completion receipt names the chat ID).
--
-- Fix: one person-ref function, atum_private.bot_api_person_ref(principal), resolves through the 0177 record
-- (atum_private.human_matrix_users, the only Matrix-ID-to-person resolver) and is used by the panel status and issue
-- functions. A person WITHOUT a recorded Matrix ID has no chat-equivalent reference, so the panel refuses
-- (`bot_api_person_unrecorded`, SQLSTATE 55000, a retryable dependency state the Shell answers as 503, never as an unlinked
-- refusal, since the missing 0177 record says nothing about the app link) rather than inventing a second identity from the principal
-- ID. Pending attempts are reused only for the current person id, and stale ones are retired by one scoped function
-- (also run once here). No app-specific code, no new table, no panel binding backfill: an existing chat link is the app's
-- own binding for the same numeric ID.
--
-- Rollback: supabase/rollbacks/0411_bot_panel_chat_identity.down.sql.
begin;

-- The exact reference the chat host sends as sender_principal_ref: the person's recorded Matrix user ID, or NULL when the
-- 0177 record does not exist yet. There is deliberately no fallback.
create function atum_private.bot_api_person_ref(p_principal uuid) returns text
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select u.matrix_user from atum_private.human_matrix_users u
    join atum.principal_identities i on i.principal=u.principal and i.issuer=u.issuer and i.subject=u.mas_user
    where u.principal=p_principal
$$;
revoke all on function atum_private.bot_api_person_ref(uuid) from public,anon,authenticated,service_role;

-- Retire pending (unreceipted, live) attempts whose stored user id is not the id of the person's current reference.
-- Reads the pairwise ledger only (never allocates), skips people with no reference, and touches no receipt, code,
-- redemption or binding. p_app / p_principal narrow the scope (status calls pass both; the migration passes none).
create function atum_private.bot_panel_retire_stale_attempts(p_app uuid default null,p_principal uuid default null) returns integer
language plpgsql security definer set search_path='' as $$
declare n integer;
begin
 update atum_private.bot_panel_attempts a set expires_at=clock_timestamp()
  where a.receipt is null and a.expires_at>clock_timestamp()
    and (p_app is null or a.app_id=p_app) and (p_principal is null or a.principal=p_principal)
    and atum_private.bot_api_person_ref(a.principal) is not null
    and not exists(select 1 from atum_private.bot_api_pairwise_ids x where x.app_id=a.app_id and x.kind='person'
      and x.principal_ref=atum_private.bot_api_person_ref(a.principal) and x.numeric_id=a.user_id);
 get diagnostics n=row_count;
 return n;
end $$;
revoke all on function atum_private.bot_panel_retire_stale_attempts(uuid,uuid) from public,anon,authenticated,service_role;

create or replace function atum.matrix_bot_panel_status(p_principal uuid,p_app uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare a atum_private.bot_api_apps; t atum_private.bot_panel_attempts; b atum_private.bot_panel_bindings; v uuid; u bigint; ref text;
begin
 perform atum_private.require_app_owner(null::uuid,p_principal);
 a:=atum_private.bot_api_app(p_app);
 if a.transport_mode<>'bot_api' or a.access_revoked_at is not null then raise exception 'bot_api_access_revoked'; end if;
 select active_version_id into v from atum.apps where id=p_app and status='active';
 if v is null then raise exception 'bot_api_unknown_app'; end if;
 ref:=atum_private.bot_api_person_ref(p_principal);
 if ref is null then raise exception 'bot_api_person_unrecorded' using errcode='55000'; end if;
 u:=atum.bot_api_pairwise_id(p_app,'person',ref);
 insert into atum_private.bot_panel_bindings(app_id,principal) values(p_app,p_principal) on conflict do nothing;
 select * into b from atum_private.bot_panel_bindings where app_id=p_app and principal=p_principal for update;
 perform atum_private.bot_panel_retire_stale_attempts(p_app,p_principal);
 select * into t from atum_private.bot_panel_attempts where app_id=p_app and principal=p_principal
   and app_version_id=v and user_id=u and receipt is null and expires_at>clock_timestamp() order by expires_at desc limit 1;
 if not found then
   insert into atum_private.bot_panel_attempts(app_id,principal,app_version_id,user_id,revision)
     values(p_app,p_principal,v,u,b.revision) returning * into t;
 end if;
 return jsonb_build_object('profile','atum.bot-panel-status/1','attempt_id',t.id,
   'state',coalesce(t.receipt->>'state','pending'),'binding_revision',b.revision);
end $$;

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

-- Attempts opened before this migration under a different id are retired; everything else (other apps, people with no
-- reference, attempts already on the right id, receipts, codes, redemptions) is untouched.
select atum_private.bot_panel_retire_stale_attempts();
commit;
