-- 0400: Bot API panel launch, using the existing launch code/signing/replay ledger.
begin;
alter table atum.app_launch_endpoints add column launch_profile text not null default 'atum.app-launch/1'
  check(launch_profile in ('atum.app-launch/1','atum.app-launch/2'));
alter table atum.app_launch_endpoints add column approved_audience text;
alter table atum.app_launch_endpoints add column embed_host boolean not null default false;
create table atum_private.bot_panel_bindings (
  app_id uuid not null references atum_private.bot_api_apps(app_id), principal uuid not null references atum.principals(id),
  revision bigint not null default 0 check(revision between 0 and 9007199254740991),
  linked boolean, primary key(app_id,principal)
);
create table atum_private.bot_panel_attempts (
  id uuid primary key default gen_random_uuid(), app_id uuid not null, principal uuid not null,
  app_version_id uuid not null, user_id bigint not null, revision bigint not null,
  expires_at timestamptz not null default clock_timestamp()+interval '10 minutes', receipt jsonb,
  foreign key(app_id,principal) references atum_private.bot_panel_bindings(app_id,principal)
);
alter table atum_private.bot_panel_bindings enable row level security;
alter table atum_private.bot_panel_attempts enable row level security;
revoke all on atum_private.bot_panel_bindings,atum_private.bot_panel_attempts from public,anon,authenticated,service_role;
alter table atum.app_launch_codes add column bot_subject jsonb;
alter table atum.app_launch_codes alter column installation_id drop not null;
alter table atum.app_launch_codes alter column pairwise_subject drop not null;
alter table atum.app_launch_codes add constraint bot_panel_subject_shape check (
  (bot_subject is null and installation_id is not null and pairwise_subject is not null)
  or (bot_subject is not null and principal is not null and installation_id is null and pairwise_subject is null
    and bot_subject->>'kind'='bot_api' and bot_subject->>'bot_id'=app_id::text));
-- Preserve the existing trigger body for legacy rows.
create or replace function atum_private.guard_connected_app_launch()
returns trigger language plpgsql security definer set search_path='' as $$
declare connection jsonb;
begin
  if new.bot_subject is not null then return new; end if;
  if new.principal is not null and new.link_state='shadow' and new.guest_consent_at is not null then
    if not atum_private.app_bot_guest_authority_is_current(new.principal,new.app_id,new.app_version_id,
      new.installation_id,new.pairwise_subject,new.guest_consent_at) then
      raise exception 'app_launch_not_linked' using errcode='42501';
    end if;
    return new;
  end if;
  connection:=atum_private.app_connection_state_owned(new.user_id,new.principal,new.app_id);
  if (new.principal is not null or exists(select 1 from atum.apps app
      where app.id=new.app_id and app.connection_required)) and (
    connection->>'state' is distinct from 'linked'
    or connection->>'readiness' is distinct from 'ready'
    or connection->>'available' is distinct from 'true'
    or connection->>'installation_id' is distinct from new.installation_id::text
    or connection->>'link_epoch' is distinct from new.link_epoch::text
  ) then raise exception 'app_launch_not_linked' using errcode='42501'; end if;
  return new;
end $$;

create function atum.matrix_bot_panel_status(p_principal uuid,p_app uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare a atum_private.bot_api_apps; t atum_private.bot_panel_attempts; b atum_private.bot_panel_bindings; v uuid; u bigint;
begin
 perform atum_private.require_app_owner(null::uuid,p_principal);
 a:=atum_private.bot_api_app(p_app);
 if a.transport_mode<>'bot_api' or a.access_revoked_at is not null then raise exception 'bot_api_access_revoked'; end if;
 select active_version_id into v from atum.apps where id=p_app and status='active';
 if v is null then raise exception 'bot_api_unknown_app'; end if;
 u:=atum.bot_api_pairwise_id(p_app,'person',p_principal::text);
 insert into atum_private.bot_panel_bindings(app_id,principal) values(p_app,p_principal) on conflict do nothing;
 select * into b from atum_private.bot_panel_bindings where app_id=p_app and principal=p_principal for update;
 select * into t from atum_private.bot_panel_attempts where app_id=p_app and principal=p_principal
   and app_version_id=v and receipt is null and expires_at>clock_timestamp() order by expires_at desc limit 1;
 if not found then
   insert into atum_private.bot_panel_attempts(app_id,principal,app_version_id,user_id,revision)
     values(p_app,p_principal,v,u,b.revision) returning * into t;
 end if;
 return jsonb_build_object('profile','atum.bot-panel-status/1','attempt_id',t.id,
   'state',coalesce(t.receipt->>'state','pending'),'binding_revision',b.revision);
end $$;

create function atum.bot_panel_link_attempt(p_key text,p_digest text,p_user bigint) returns jsonb
language plpgsql security definer set search_path='' as $$
declare auth jsonb; t atum_private.bot_panel_attempts;
begin
 auth:=atum.bot_api_token_authenticate(p_key,p_digest);
 select * into t from atum_private.bot_panel_attempts where app_id=(auth->>'app_id')::uuid
   and user_id=p_user and receipt is null and expires_at>clock_timestamp() order by expires_at desc limit 1;
 if not found then return null; end if;
 return jsonb_build_object('attempt_id',t.id,'app_version_id',t.app_version_id,'user_id',t.user_id,'expected_revision',t.revision);
end $$;

create function atum.bot_panel_complete_link(p_key text,p_digest text,p_receipt jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare auth jsonb; t atum_private.bot_panel_attempts; b atum_private.bot_panel_bindings; result jsonb;
begin
 auth:=atum.bot_api_token_authenticate(p_key,p_digest);
 -- The app lock serializes issue, completion, unlink and redemption.
 perform atum_private.bot_api_app((auth->>'app_id')::uuid);
 select * into t from atum_private.bot_panel_attempts where id=(p_receipt->>'attempt_id')::uuid for update;
 if t.id is null or t.app_id::text<>auth->>'app_id' or t.expires_at<=clock_timestamp()
   or t.app_version_id::text is distinct from p_receipt->>'app_version_id'
   or t.user_id::text is distinct from p_receipt->>'user_id'
   or t.revision::text is distinct from p_receipt->>'expected_revision'
   or coalesce(p_receipt->>'state','') not in ('linked','unlinked')
   or p_receipt->>'profile' is distinct from 'atum.bot-link-completion/1'
   or not exists(select 1 from atum.apps where id=t.app_id and active_version_id=t.app_version_id and status='active')
   then raise exception 'bot_api_invalid' using errcode='22023'; end if;
 if t.receipt is not null then raise exception 'bot_api_idempotency_conflict' using errcode='22023'; end if;
 select * into b from atum_private.bot_panel_bindings where app_id=t.app_id and principal=t.principal for update;
 if b.revision<>t.revision then raise exception 'bot_api_stale_epoch' using errcode='22023'; end if;
 update atum_private.bot_panel_bindings set revision=revision+1,linked=(p_receipt->>'state'='linked')
   where app_id=t.app_id and principal=t.principal returning * into b;
 result:=p_receipt||jsonb_build_object('bot_id',auth->>'bot_id','binding_revision',b.revision);
 update atum_private.bot_panel_attempts set receipt=result where id=t.id;
 return result;
end $$;

-- Exact version and authenticated principal enter through the existing Matrix route.
alter function atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text)
 rename to matrix_issue_app_launch_code_for_version_pre_0400;
create function atum.matrix_issue_app_launch_code_for_version(
 target_principal uuid,target_app_id uuid,expected_app_version_id uuid,target_route_id text,
 target_desktop_generation integer,candidate_code_hash text,target_issuer text,target_audience text
) returns jsonb language plpgsql security definer set search_path='' as $$
declare a atum_private.bot_api_apps; b atum_private.bot_panel_bindings; endpoint atum.app_launch_endpoints;
 app atum.apps; subject jsonb; key text; launch uuid:=gen_random_uuid(); issued timestamptz:=date_trunc('milliseconds',clock_timestamp());
 expires timestamptz; canonical text; u bigint;
begin
 select * into endpoint from atum.app_launch_endpoints where app_id=target_app_id for share;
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
 u:=atum.bot_api_pairwise_id(target_app_id,'person',target_principal::text);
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
alter function atum.redeem_app_launch_code(uuid,text,uuid,text) rename to redeem_app_launch_code_pre_0400;
create function atum_private.redeem_bot_panel_code(
  target_app_id uuid,
  candidate_code_hash text,
  stable_idempotency_key uuid,
  canonical_request_digest text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  code atum.app_launch_codes%rowtype;
  existing atum.app_launch_redemptions%rowtype;
  observed text;
  wire text;
begin
  if target_app_id is null
     or candidate_code_hash is null or candidate_code_hash !~ '^[0-9a-f]{64}$'
     or stable_idempotency_key is null
     or canonical_request_digest is null or canonical_request_digest !~ '^[0-9a-f]{64}$' then
    raise exception 'app_launch_invalid_request' using errcode = '22023';
  end if;

  -- Fixed lock order: the idempotency tuple first, so two different codes
  -- presented under one key serialise into replay-or-invalid rather than a
  -- unique-constraint race; then the code itself, so one code has one winner.
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.launch-redeem-key:' || target_app_id::text || ':' || stable_idempotency_key::text, 0));
  perform pg_advisory_xact_lock(hashtextextended('atum.launch-redeem:' || candidate_code_hash, 0));

  -- Replay first: a redeemed row has no code hash any more, so the frozen
  -- redemption is the only way back to it.
  select redemption.* into existing
  from atum.app_launch_redemptions redemption
  where redemption.app_id = target_app_id
    and redemption.idempotency_key = stable_idempotency_key;
  if existing.launch_id is not null then
    if existing.request_digest = canonical_request_digest then
      perform atum_private.record_app_launch_event(
        existing.launch_id, target_app_id, null, null, null, 'replayed', null
      );
      return pg_catalog.jsonb_build_object('outcome', 'redeemed', 'replay', true, 'wire', existing.response_wire_utf8::jsonb);
    end if;
    -- Same idempotency key, different request: not a replay and never a
    -- second redemption. The app-facing error class matches an unknown code.
    return pg_catalog.jsonb_build_object('outcome', 'invalid');
  end if;

  -- From here `invalid` is returned rather than raised so that the expiry
  -- observation persists when a stale code is presented.
  select * into code from atum.app_launch_codes entry
  where entry.code_hash = candidate_code_hash for update;
  if code.id is null or code.app_id <> target_app_id then
    return pg_catalog.jsonb_build_object('outcome', 'invalid');
  end if;
  observed := atum_private.observe_app_launch_code_expiry(code.id);
  if observed = 'prepared' then
    raise exception 'app_launch_signature_pending' using errcode = '55000';
  end if;
  if observed <> 'signed' then
    return pg_catalog.jsonb_build_object('outcome', 'invalid');
  end if;

  wire := pg_catalog.jsonb_build_object(
    'profile', 'atum.app-launch/2',
    'launch_id', code.id,
    'key_id', code.signing_key_id,
    'signature', code.signature,
    'payload_base64url', rtrim(translate(
      replace(encode(convert_to(code.payload_utf8, 'UTF8'), 'base64'), E'\n', ''), '+/', '-_'), '=')
  )::text;

  update atum.app_launch_codes entry
  set state = 'redeemed', code_hash = null, redeemed_at = clock_timestamp()
  where entry.id = code.id;
  insert into atum.app_launch_redemptions (
    launch_id, app_id, idempotency_key, request_digest, response_wire_utf8
  ) values (
    code.id, target_app_id, stable_idempotency_key, canonical_request_digest, wire
  );
  perform atum_private.record_app_launch_event(
    code.id, code.app_id, code.app_version_id, code.route_id, code.signing_key_id, 'redeemed',
    greatest(0, least(2147483647,
      (extract(epoch from clock_timestamp() - code.issued_at) * 1000)::bigint))::integer
  );
  return pg_catalog.jsonb_build_object('outcome', 'redeemed', 'replay', false, 'wire', wire::jsonb);
end;
$$;


create function atum.bot_panel_launch_authorized(p_app uuid,p_launch uuid) returns boolean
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
create function atum.bot_panel_redeem(p_key text,p_digest text,p_hash text,p_idempotency uuid,p_request_digest text,
 p_version uuid,p_audience text,p_route text default null) returns jsonb
language plpgsql security definer set search_path='' as $$
declare auth jsonb; c atum.app_launch_codes;
begin
 auth:=atum.bot_api_token_authenticate(p_key,p_digest);
 perform atum_private.bot_api_app((auth->>'app_id')::uuid);
 select * into c from atum.app_launch_codes where app_id=(auth->>'app_id')::uuid and
   (code_hash=p_hash or id in (select launch_id from atum.app_launch_redemptions
     where app_id=(auth->>'app_id')::uuid and idempotency_key=p_idempotency and request_digest=p_request_digest));
 if c.id is null or c.app_version_id is distinct from p_version or (p_route is not null and c.route_id is distinct from p_route)
   or c.payload_utf8::jsonb->>'audience' is distinct from p_audience
   or not atum.bot_panel_launch_authorized(c.app_id,c.id) then return jsonb_build_object('outcome','invalid'); end if;
 return atum_private.redeem_bot_panel_code(c.app_id,p_hash,p_idempotency,p_request_digest);
end $$;
-- Legacy credentials must never redeem a Bot API code.
create function atum.redeem_app_launch_code(target_app_id uuid,candidate_code_hash text,stable_idempotency_key uuid,canonical_request_digest text)
returns jsonb language plpgsql security definer set search_path='' as $$
begin
 if exists(select 1 from atum.app_launch_codes where bot_subject is not null and
   (code_hash=candidate_code_hash or id in(select launch_id from atum.app_launch_redemptions where app_id=target_app_id and idempotency_key=stable_idempotency_key)))
 then return jsonb_build_object('outcome','invalid'); end if;
 return atum.redeem_app_launch_code_pre_0400(target_app_id,candidate_code_hash,stable_idempotency_key,canonical_request_digest);
end $$;
revoke all on function atum_private.redeem_bot_panel_code(uuid,text,uuid,text) from public,anon,authenticated,service_role;
revoke all on function atum.matrix_issue_app_launch_code_for_version_pre_0400(uuid,uuid,uuid,text,integer,text,text,text),
 atum.redeem_app_launch_code_pre_0400(uuid,text,uuid,text) from public,anon,authenticated,service_role;
revoke all on function atum.matrix_bot_panel_status(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.matrix_bot_panel_status(uuid,uuid) to service_role;
revoke all on function atum.bot_panel_link_attempt(text,text,bigint) from public,anon,authenticated;
grant execute on function atum.bot_panel_link_attempt(text,text,bigint) to service_role;
revoke all on function atum.bot_panel_complete_link(text,text,jsonb) from public,anon,authenticated;
grant execute on function atum.bot_panel_complete_link(text,text,jsonb) to service_role;
revoke all on function atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text) from public,anon,authenticated;
grant execute on function atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text) to service_role;
revoke all on function atum.bot_panel_launch_authorized(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.bot_panel_launch_authorized(uuid,uuid) to service_role;
revoke all on function atum.bot_panel_redeem(text,text,text,uuid,text,uuid,text,text) from public,anon,authenticated;
grant execute on function atum.bot_panel_redeem(text,text,text,uuid,text,uuid,text,text) to service_role;
revoke all on function atum.redeem_app_launch_code(uuid,text,uuid,text) from public,anon,authenticated;
grant execute on function atum.redeem_app_launch_code(uuid,text,uuid,text) to service_role;

create function atum.register_bot_panel_launch(p_app uuid,p_version uuid,p_path text,p_routes text[],p_audience text,p_embed boolean)
returns uuid language plpgsql security definer set search_path='' as $$
declare endpoint uuid;
begin
 if not atum_private.app_launch_origin_valid(p_audience) or p_embed is null then raise exception 'app_launch_invalid_request'; end if;
 endpoint:=atum.register_app_launch_endpoint(p_app,p_version,p_path,p_routes,atum.app_launch_declaration_digest(p_app,p_version,p_path,p_routes));
 update atum.app_launch_endpoints set launch_profile='atum.app-launch/2',approved_audience=p_audience,embed_host=p_embed where app_id=p_app;
 return endpoint;
end $$;
revoke all on function atum.register_bot_panel_launch(uuid,uuid,text,text[],text,boolean) from public,anon,authenticated;
grant execute on function atum.register_bot_panel_launch(uuid,uuid,text,text[],text,boolean) to service_role;
alter function atum.app_launch_declaration(uuid) rename to app_launch_declaration_pre_0400;
create function atum.app_launch_declaration(target_app_id uuid) returns jsonb
language sql security definer set search_path='' as $$
 select atum.app_launch_declaration_pre_0400(target_app_id) || jsonb_build_object('profile',e.launch_profile,
 'embed',case when e.embed_host then jsonb_build_object('profile','atum.panel/1','chrome','host') else null end)
 from atum.app_launch_endpoints e where e.app_id=target_app_id
$$;
revoke all on function atum.app_launch_declaration_pre_0400(uuid) from public,anon,authenticated,service_role;
revoke all on function atum.app_launch_declaration(uuid) from public,anon,authenticated;
grant execute on function atum.app_launch_declaration(uuid) to service_role;
create function atum.bot_panel_authorize(p_key text,p_digest text,p_launch uuid) returns boolean
language plpgsql security definer set search_path='' as $$
declare auth jsonb;
begin
 auth:=atum.bot_api_token_authenticate(p_key,p_digest);
 return exists(select 1 from atum.app_launch_codes where id=p_launch and state='redeemed')
   and atum.bot_panel_launch_authorized((auth->>'app_id')::uuid,p_launch);
end $$;
revoke all on function atum.bot_panel_authorize(text,text,uuid) from public,anon,authenticated;
grant execute on function atum.bot_panel_authorize(text,text,uuid) to service_role;
-- Status reads never create/rotate an attempt, and never accept a renderer subject.
create function atum.matrix_bot_panel_read_status(p_principal uuid,p_app uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare t atum_private.bot_panel_attempts; b atum_private.bot_panel_bindings;
begin
 perform atum_private.require_app_owner(null::uuid,p_principal);
 select * into t from atum_private.bot_panel_attempts where app_id=p_app and principal=p_principal order by expires_at desc limit 1;
 if t.id is null then return null; end if;
 select * into b from atum_private.bot_panel_bindings where app_id=p_app and principal=p_principal;
 return jsonb_build_object('profile','atum.bot-panel-status/1','attempt_id',t.id,
 'state',case when t.receipt is not null then t.receipt->>'state' when t.expires_at<=clock_timestamp() then 'expired' else 'pending' end,'binding_revision',b.revision);
end $$;
revoke all on function atum.matrix_bot_panel_read_status(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.matrix_bot_panel_read_status(uuid,uuid) to service_role;
commit;
