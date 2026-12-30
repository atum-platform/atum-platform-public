-- App-bot authority.  The host authenticates with a digest stored here, but all
-- people, app-link and app-version authority is resolved from existing tables.
-- Readable Matrix content is deliberately absent from this schema.
begin;

create table atum_private.app_bot_hosts (
  id uuid primary key,
  created_at timestamptz not null default clock_timestamp()
);
create table atum_private.app_bot_host_credentials (
  host_id uuid not null references atum_private.app_bot_hosts(id) on delete cascade,
  digest text not null check (digest ~ '^[a-f0-9]{64}$'),
  created_at timestamptz not null default clock_timestamp(),
  retired_at timestamptz,
  primary key (host_id, digest)
);
create unique index app_bot_host_credentials_live_digest
  on atum_private.app_bot_host_credentials(digest) where retired_at is null;

create table atum_private.app_bots (
  app_id uuid primary key references atum.apps(id),
  slug text not null unique check (slug ~ '^[a-z][a-z0-9_-]{0,63}$'),
  principal uuid not null unique references atum.principals(id),
  issuer text, mas_user text, matrix_user text,
  handle text not null unique check (handle ~ '^[a-z][a-z0-9_]{1,63}_bot$'),
  display_name text not null, avatar_path text not null, avatar_sha256 text not null check (avatar_sha256 ~ '^[a-f0-9]{64}$'),
  direct_profile text not null check (direct_profile='atum.turn-memory/1'),
  group_profile text not null check (group_profile='atum.turn-room/1'),
  groups_enabled boolean not null default false,
  disclosure_version integer not null check (disclosure_version > 0),
  open_route text not null check (open_route in ('chat')),
  purchase_route text not null check (purchase_route in ('chat','top-up','purchase')),
  state text not null check (state in ('provisioning','paused','acceptance','active')),
  acceptance_principals uuid[] not null default '{}' check (cardinality(acceptance_principals) <= 5),
  retrieval_enabled boolean not null default false,
  device_generation integer not null default 1 check (device_generation > 0),
  session_id text, session_expires_at timestamptz,
  session_state text not null default 'none' check (session_state in ('none','live','reconciling')),
  session_operation_id uuid, session_begun_at timestamptz,
  session_fence bigint not null default 0,
  lease_holder uuid, lease_expires_at timestamptz, lease_fence bigint not null default 0,
  last_purged_at timestamptz,
  created_at timestamptz not null default clock_timestamp(), updated_at timestamptz not null default clock_timestamp(),
  check ((issuer is null and mas_user is null and matrix_user is null) or
    (issuer is not null and mas_user is not null and matrix_user is not null)),
  unique(issuer,mas_user), unique(matrix_user)
);
create table atum_private.app_bot_devices (
  app_id uuid not null references atum_private.app_bots(app_id) on delete cascade,
  generation integer not null check (generation > 0), device_id text not null,
  ed25519 text, curve25519 text, published_at timestamptz, retired_at timestamptz,
  primary key(app_id,generation), unique(app_id,device_id),
  check ((ed25519 is null and curve25519 is null and published_at is null) or
    (ed25519 ~ '^[A-Za-z0-9+/]{43}$' and curve25519 ~ '^[A-Za-z0-9+/]{43}$' and published_at is not null))
);
create table atum_private.app_bot_consents (
  principal uuid not null references atum.principals(id), app_id uuid not null references atum_private.app_bots(app_id),
  disclosure_version integer not null check (disclosure_version > 0), locale text not null check (locale ~ '^[A-Za-z0-9-]{2,32}$'),
  accepted_at timestamptz not null default clock_timestamp(), revoked_at timestamptz, accepted_via text not null check (accepted_via='desktop'),
  primary key(principal,app_id)
);
create table atum_private.app_bot_turns (
  id uuid primary key default gen_random_uuid(), app_id uuid not null references atum_private.app_bots(app_id),
  room_id text not null, event_id text not null, request_hash text not null check (request_hash ~ '^[a-f0-9]{64}$'),
  event_at timestamptz not null, sender_matrix_user text not null, sender_device text not null,
  sender_principal uuid, payer_principal uuid,
  room_kind text not null check (room_kind in ('direct','group')), invocation_kind text not null check (invocation_kind in ('direct','mention','reply')),
  quote_source text check (quote_source in ('bot','explicit')), quote_event_id text,
  profile text not null check (profile in ('atum.turn-memory/1','atum.turn-room/1')),
  app_version_id uuid references atum.app_versions(id), pairwise_subject_id uuid references atum.app_subjects(id),
  pairwise_subject_token text check (pairwise_subject_token is null or pairwise_subject_token ~ '^ps_[A-Za-z0-9_-]{8,128}$'),
  installation_id uuid references atum.app_installations(id), link_epoch integer,
  locale text, display_name text, conversation_id uuid, memory_context_id uuid,
  dispatch_deadline timestamptz, envelope_sha256 text check (envelope_sha256 is null or envelope_sha256 ~ '^[a-f0-9]{64}$'),
  state text not null default 'refused' check (state in ('refused','dispatching','answered','notice','failed','reconciling','published','undeliverable')),
  outcome_code text, reply_sha256 text check (reply_sha256 is null or reply_sha256 ~ '^[a-f0-9]{64}$'),
  reply_part_count integer check (reply_part_count is null or reply_part_count between 1 and 4), reply_part_sha256s text[],
  retrieval_count integer not null default 0 check (retrieval_count between 0 and 3), published_event_ids text[], published_at timestamptz,
  undeliverable_reason text check (undeliverable_reason is null or undeliverable_reason in ('not_in_room','forbidden','too_large','encryption_failed','sender_left','privacy_changed','readback_incomplete','generation_lost','replay_mismatch','replay_unavailable')),
  reconciliation_resolution text check (reconciliation_resolution in ('refunded','not_charged','charged_answer_lost','confirmed_answered')),
  reconciliation_resolved_at timestamptz,
  notice_locale text, first_attempt_at timestamptz, created_at timestamptz not null default clock_timestamp(), updated_at timestamptz not null default clock_timestamp(),
  unique(app_id,room_id,event_id), check (sender_principal is not null and payer_principal=sender_principal),
  check ((room_kind='direct') = (invocation_kind='direct')), check ((room_kind='direct') = (profile='atum.turn-memory/1')),
  check ((quote_source is null) = (quote_event_id is null)),
  check ((reconciliation_resolution is null) = (reconciliation_resolved_at is null)),
  check ((reply_part_count is null and reply_part_sha256s is null) or cardinality(reply_part_sha256s)=reply_part_count),
  check ((published_event_ids is null) or (reply_part_count is not null and cardinality(published_event_ids)=reply_part_count)),
  check (outcome_code is null or outcome_code in ('reply','needs_setup','link_pending','sent_before_link','missed_while_offline','rate_limited','groups_unavailable','app_unavailable','needs_intake','allowance_exhausted','busy','superseded','outcome_unknown','app_timeout','conflict','unsupported_content','message_too_long','cannot_read','notice_throttled'))
);
create index app_bot_turns_unpublished_idx on atum_private.app_bot_turns(app_id,created_at,id)
  where reply_sha256 is not null and published_at is null and undeliverable_reason is null;
create table atum_private.app_bot_turn_attempts (
  turn_id uuid not null references atum_private.app_bot_turns(id) on delete cascade,
  kind text not null check (kind in ('execution','retrieval')), attempt integer not null check (attempt between 1 and 3),
  started_at timestamptz not null default clock_timestamp(), deadline timestamptz not null,
  finished_at timestamptz, outcome text check (outcome in ('result','refused_before_execution','unknown')), result_class text,
  primary key(turn_id,kind,attempt), check ((finished_at is null) = (outcome is null))
);

create function atum_private.app_bot_utf16_units(p_text text) returns integer language plpgsql immutable strict
set search_path=pg_catalog,pg_temp as $$
declare i integer; units integer:=0;
begin
  for i in 1..char_length(p_text) loop
    units:=units+case when octet_length(convert_to(substr(p_text,i,1),'UTF8'))=4 then 2 else 1 end;
  end loop;
  return units;
end $$;
create function atum_private.app_bot_uuid8(p_key bytea, p_message text) returns uuid
language plpgsql immutable strict set search_path=pg_catalog,pg_temp as $$
declare digest bytea; hex text;
begin
  if octet_length(p_key) <> 32 then raise exception 'app_bot_invalid' using errcode='22023'; end if;
  digest := extensions.hmac(convert_to(p_message, 'UTF8'), p_key, 'sha256');
  digest := set_byte(digest, 6, (get_byte(digest, 6) & 15) | 128);
  digest := set_byte(digest, 8, (get_byte(digest, 8) & 63) | 128);
  hex := encode(substring(digest from 1 for 16), 'hex');
  return (substr(hex,1,8)||'-'||substr(hex,9,4)||'-'||substr(hex,13,4)||'-'||substr(hex,17,4)||'-'||substr(hex,21,12))::uuid;
end $$;
create function atum_private.app_bot_envelope_fingerprint(
  p_profile text, p_turn uuid, p_conversation uuid, p_subject text, p_installation uuid,
  p_epoch integer, p_locale text, p_display_name text, p_invocation_kind text, p_has_quote boolean,
  p_memory_context uuid
) returns text language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare payload jsonb;
begin
  if p_profile not in ('atum.turn-memory/1','atum.turn-room/1')
    or p_turn is null or p_conversation is null or p_subject !~ '^ps_[A-Za-z0-9_-]{8,128}$'
    or p_installation is null or p_epoch is null or p_epoch<1 or p_locale is null or p_display_name is null
    or p_invocation_kind is null then raise exception 'app_bot_invalid' using errcode='22023'; end if;
  if p_profile = 'atum.turn-memory/1' then
    if p_memory_context is null then raise exception 'app_bot_invalid' using errcode='22023'; end if;
    payload := jsonb_build_object('profile',p_profile,'turn_id',p_turn,'conversation_id',p_conversation,
      'subject',jsonb_build_object('subject_id',p_subject,'installation_id',p_installation,'locale',p_locale,'display_name',p_display_name),
      'message',jsonb_build_object('attachments','[]'::jsonb),
      'context',jsonb_build_object('channel','atum','client','desktop','capabilities',jsonb_build_object('version',1,'enabled','[]'::jsonb),
        'memory',jsonb_build_object('state','not_supplied','context_id',p_memory_context,'entries','[]'::jsonb),'handoff',null));
  elsif p_profile = 'atum.turn-room/1' then
    if p_memory_context is not null then raise exception 'app_bot_invalid' using errcode='22023'; end if;
    payload := jsonb_build_object('profile',p_profile,'turn_id',p_turn,'conversation_id',p_conversation,
      'subject',jsonb_build_object('subject_id',p_subject,'installation_id',p_installation,'link_epoch',p_epoch,'locale',p_locale,'display_name',p_display_name),
      'invocation',jsonb_build_object('kind',p_invocation_kind),'quote',case when p_has_quote then '{}'::jsonb else null end,
      'context',jsonb_build_object('channel','atum','client','desktop','room',jsonb_build_object('policy','addressed_only'),
        'capabilities',jsonb_build_object('version',1,'enabled','[]'::jsonb)));
  else
    raise exception 'app_bot_invalid' using errcode='22023';
  end if;
  return encode(sha256(convert_to(atum.action_canonical_json(payload),'UTF8')),'hex');
end $$;
create function atum_private.app_bot_host_check(p_host uuid,p_digest text,p_app uuid default null,p_instance uuid default null)
returns atum_private.app_bots language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots;
begin
  if p_host is null or p_digest !~ '^[a-f0-9]{64}$' or not exists(select 1 from atum_private.app_bot_host_credentials c where c.host_id=p_host and c.digest=p_digest and c.retired_at is null) then raise exception 'app_bot_unauthenticated' using errcode='42501'; end if;
  if p_app is null then return null; end if;
  select * into b from atum_private.app_bots where app_id=p_app for update;
  if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  if p_instance is not null and (b.lease_holder is distinct from p_instance or b.lease_expires_at <= clock_timestamp()) then raise exception 'lease_not_held' using errcode='PT409'; end if;
  return b;
end $$;
create function atum_private.app_bot_turn_grant(p_turn atum_private.app_bot_turns,p_bot atum_private.app_bots) returns jsonb
language sql immutable strict set search_path=pg_catalog,pg_temp as $$
  select case when p_turn.envelope_sha256 is null then null else jsonb_build_object(
    'app_id',p_turn.app_id,'turn_id',p_turn.id,'profile',p_turn.profile,'app_version_id',p_turn.app_version_id,
    'sender_principal',p_turn.sender_principal,'subject_id',p_turn.pairwise_subject_token,
    'installation_id',p_turn.installation_id,'link_epoch',p_turn.link_epoch,'locale',p_turn.locale,
    'display_name',p_turn.display_name,'room_kind',p_turn.room_kind,'invocation_kind',p_turn.invocation_kind,
    'quote_source',p_turn.quote_source,'quote_event_id',p_turn.quote_event_id,'request_hash',p_turn.request_hash,
    'conversation_id',p_turn.conversation_id,'memory_context_id',p_turn.memory_context_id,
    'dispatch_deadline',p_turn.dispatch_deadline,'envelope_sha256',p_turn.envelope_sha256,
    'retrieval_enabled',p_bot.retrieval_enabled
  ) end
$$;
create function atum_private.app_bot_turn_guard() returns trigger language plpgsql set search_path=pg_catalog,pg_temp as $$
begin
  if row(new.app_id,new.room_id,new.event_id,new.request_hash,new.event_at,new.sender_matrix_user,new.sender_device,new.sender_principal,new.payer_principal,new.room_kind,new.invocation_kind,new.quote_source,new.quote_event_id,new.profile,new.app_version_id,new.pairwise_subject_id,new.pairwise_subject_token,new.installation_id,new.link_epoch,new.locale,new.display_name,new.conversation_id,new.memory_context_id,new.dispatch_deadline,new.envelope_sha256)
     is distinct from row(old.app_id,old.room_id,old.event_id,old.request_hash,old.event_at,old.sender_matrix_user,old.sender_device,old.sender_principal,old.payer_principal,old.room_kind,old.invocation_kind,old.quote_source,old.quote_event_id,old.profile,old.app_version_id,old.pairwise_subject_id,old.pairwise_subject_token,old.installation_id,old.link_epoch,old.locale,old.display_name,old.conversation_id,old.memory_context_id,old.dispatch_deadline,old.envelope_sha256) then raise exception 'app_bot_turn_frozen' using errcode='23514'; end if;
  if old.outcome_code is not null and row(new.outcome_code,new.reply_sha256,new.reply_part_count,new.reply_part_sha256s,new.notice_locale) is distinct from row(old.outcome_code,old.reply_sha256,old.reply_part_count,old.reply_part_sha256s,old.notice_locale) then raise exception 'app_bot_outcome_immutable' using errcode='23514'; end if;
  new.updated_at:=clock_timestamp(); return new;
end $$;
create trigger app_bot_turn_guard before update on atum_private.app_bot_turns for each row execute function atum_private.app_bot_turn_guard();
create function atum_private.app_bot_attempt_guard() returns trigger language plpgsql set search_path=pg_catalog,pg_temp as $$
begin if old.outcome is not null and row(new.finished_at,new.outcome,new.result_class) is distinct from row(old.finished_at,old.outcome,old.result_class) then raise exception 'app_bot_attempt_immutable' using errcode='23514'; end if; return new; end $$;
create trigger app_bot_attempt_guard before update on atum_private.app_bot_turn_attempts for each row execute function atum_private.app_bot_attempt_guard();

-- Bot principals are app principals.  MAS identities are installed later, by an operator.
insert into atum.principals(id,kind) values ('00000000-0000-4000-8000-00000000b002','app'),('00000000-0000-4000-8000-00000000b003','app') on conflict(id) do nothing;
insert into atum_private.app_bots(app_id,slug,principal,handle,display_name,avatar_path,avatar_sha256,direct_profile,group_profile,groups_enabled,disclosure_version,open_route,purchase_route,state)
values ('00000000-0000-4000-8000-000000000002','moon','00000000-0000-4000-8000-00000000b002','moon_bot','Moon','/specialists/moon-bot.png','ec698df89207992344382758c00f119ec7f4b35945ebb1b46c58311ee4af90e0','atum.turn-memory/1','atum.turn-room/1',true,1,'chat','chat','provisioning'),
 ('00000000-0000-4000-8000-000000000003','andy','00000000-0000-4000-8000-00000000b003','andy_bot','Andy','/specialists/andy-bot.png','f90550a45b41bcb71116f585627f7dfcf48f7bb799a0f1cb5bb6ff60e4a0cc6c','atum.turn-memory/1','atum.turn-room/1',false,1,'chat','chat','provisioning')
on conflict(app_id) do nothing;
insert into atum_private.app_bot_devices(app_id,generation,device_id) values
 ('00000000-0000-4000-8000-000000000002',1,'ATUM_APP_BOT_MOON_1'),('00000000-0000-4000-8000-000000000003',1,'ATUM_APP_BOT_ANDY_1') on conflict do nothing;

create function atum.app_bot_host_bots(p_host uuid,p_digest text) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.app_bot_host_check(p_host,p_digest);
  return jsonb_build_object('profile','atum.app-bots-host/1','bots',(
    select coalesce(jsonb_agg(jsonb_build_object(
      'slug',b.slug,'app_id',b.app_id,'user_id',b.matrix_user,'handle',b.handle,'display_name',b.display_name,
      'avatar',jsonb_build_object('url',b.avatar_path,'sha256',b.avatar_sha256),'device_id',d.device_id,
      'device_generation',b.device_generation,'device_published',d.published_at is not null,'state',b.state,
      'groups_enabled',b.groups_enabled,'retrieval_enabled',b.retrieval_enabled,'issuer',b.issuer,'mas_user',b.mas_user,
      'session_state',b.session_state,'session_id',b.session_id,'session_expires_at',b.session_expires_at,
      'session_operation_id',b.session_operation_id,'session_begun_at',b.session_begun_at,'session_fence',b.session_fence,
      'devices',(select coalesce(jsonb_agg(jsonb_build_object('generation',old.generation,'device_id',old.device_id,
        'ed25519',old.ed25519,'curve25519',old.curve25519,'published_at',old.published_at,'retired_at',old.retired_at)
        order by old.generation),'[]'::jsonb) from atum_private.app_bot_devices old where old.app_id=b.app_id and old.published_at is not null)
    ) order by b.slug),'[]'::jsonb)
    from atum_private.app_bots b join atum_private.app_bot_devices d on d.app_id=b.app_id and d.generation=b.device_generation
  ));
end $$;
create function atum.app_bot_lease(p_host uuid,p_digest text,p_slug text,p_instance uuid,p_operation text) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; now_at timestamptz:=clock_timestamp();
begin perform atum_private.app_bot_host_check(p_host,p_digest); select * into b from atum_private.app_bots where slug=p_slug for update; if not found or p_instance is null or p_operation not in ('acquire','renew','release') then raise exception 'app_bot_invalid' using errcode='22023'; end if;
 if p_operation='acquire' then if b.lease_holder is not null and b.lease_holder<>p_instance and b.lease_expires_at>now_at then raise exception 'lease_held_elsewhere' using errcode='PT409'; end if; update atum_private.app_bots set lease_holder=p_instance,lease_expires_at=now_at+interval '90 seconds',lease_fence=lease_fence+1 where app_id=b.app_id;
 elsif p_operation='renew' then if b.lease_holder<>p_instance or b.lease_expires_at<=now_at then raise exception 'lease_not_held' using errcode='PT409'; end if; update atum_private.app_bots set lease_expires_at=now_at+interval '90 seconds' where app_id=b.app_id;
 else if b.lease_holder<>p_instance then raise exception 'lease_not_held' using errcode='PT409'; end if; update atum_private.app_bots set lease_expires_at=now_at where app_id=b.app_id; end if;
 select * into b from atum_private.app_bots where app_id=b.app_id; return jsonb_build_object('holder',b.lease_holder,'expires_at',floor(extract(epoch from b.lease_expires_at)*1000)::bigint); end $$;
create function atum.app_bot_session_binding(p_host uuid,p_digest text,p_slug text,p_instance uuid) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots;
begin
  select * into b from atum_private.app_bots where slug=p_slug;
  if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  perform atum_private.app_bot_host_check(p_host,p_digest,b.app_id,p_instance);
  if b.issuer is null or b.mas_user is null or b.matrix_user is null then raise exception 'bot_not_provisioned' using errcode='PT503'; end if;
  return jsonb_build_object('issuer',b.issuer,'mas_user',b.mas_user,'user_id',b.matrix_user,
    'device_id','ATUM_APP_BOT_'||upper(b.slug)||'_'||b.device_generation,'device_generation',b.device_generation,
    'session_state',b.session_state,'session_id',b.session_id,'session_expires_at',b.session_expires_at,
    'session_operation_id',b.session_operation_id,'session_begun_at',b.session_begun_at,
    'lease_expires_at',floor(extract(epoch from b.lease_expires_at)*1000)::bigint);
end $$;
create function atum.app_bot_session_begin(p_host uuid,p_digest text,p_slug text,p_instance uuid,p_operation text,p_generation integer) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; op uuid:=gen_random_uuid();
begin
  select * into b from atum_private.app_bots where slug=p_slug for update;
  if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  perform atum_private.app_bot_host_check(p_host,p_digest,b.app_id,p_instance);
  if b.issuer is null or b.mas_user is null or b.matrix_user is null then raise exception 'bot_not_provisioned' using errcode='PT503'; end if;
  if p_operation not in ('create','rotate') or p_generation<>b.device_generation then raise exception 'device_generation_changed' using errcode='PT412'; end if;
  if b.session_state='reconciling' then raise exception 'session_reconciling' using errcode='PT503'; end if;
  if b.session_operation_id is not null then raise exception 'session_pending' using errcode='PT409'; end if;
  update atum_private.app_bots set session_operation_id=op,session_begun_at=clock_timestamp(),session_state='reconciling',session_fence=session_fence+1 where app_id=b.app_id;
  return jsonb_build_object('operation_id',op,'operation',p_operation,'user_id',b.matrix_user,
    'device_id','ATUM_APP_BOT_'||upper(b.slug)||'_'||b.device_generation,'device_generation',b.device_generation,
    'session_id',b.session_id,'issuer',b.issuer,'mas_user',b.mas_user);
end $$;
create function atum.app_bot_session_finish(p_host uuid,p_digest text,p_slug text,p_instance uuid,p_operation uuid,p_session_id text,p_expires_at timestamptz) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; begin select * into b from atum_private.app_bots where slug=p_slug; perform atum_private.app_bot_host_check(p_host,p_digest,b.app_id,p_instance); if b.session_operation_id is distinct from p_operation or p_session_id is null or p_expires_at<=clock_timestamp() then raise exception 'session_fence_conflict' using errcode='PT409'; end if; update atum_private.app_bots set session_id=p_session_id,session_expires_at=p_expires_at,session_state='live',session_operation_id=null where app_id=b.app_id; return true; end $$;
create function atum.app_bot_session_abandon(p_host uuid,p_digest text,p_slug text,p_instance uuid,p_operation uuid) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare b atum_private.app_bots; begin select * into b from atum_private.app_bots where slug=p_slug; perform atum_private.app_bot_host_check(p_host,p_digest,b.app_id,p_instance); if b.session_operation_id is distinct from p_operation then raise exception 'session_fence_conflict' using errcode='PT409'; end if; update atum_private.app_bots set session_state='reconciling' where app_id=b.app_id; return jsonb_build_object('state','reconciling','operation_id',p_operation,'begun_at',b.session_begun_at); end $$;
create function atum.app_bot_session_reconcile(p_host uuid,p_digest text,p_slug text,p_instance uuid,p_absent boolean) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare b atum_private.app_bots; begin select * into b from atum_private.app_bots where slug=p_slug; perform atum_private.app_bot_host_check(p_host,p_digest,b.app_id,p_instance); if b.session_state<>'reconciling' then return b.session_state='live'; end if; if not p_absent and b.session_begun_at+interval '3660 seconds'>clock_timestamp() then raise exception 'session_reconciling' using errcode='PT503'; end if; update atum_private.app_bots set session_state='none',session_operation_id=null,session_begun_at=null,session_id=null,session_expires_at=null where app_id=b.app_id; return true; end $$;
create function atum.app_bot_device_publish(p_host uuid,p_digest text,p_slug text,p_instance uuid,p_generation integer,p_device_id text,p_ed25519 text,p_curve25519 text) returns timestamptz language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare b atum_private.app_bots; d atum_private.app_bot_devices; begin select * into b from atum_private.app_bots where slug=p_slug; if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if; perform atum_private.app_bot_host_check(p_host,p_digest,b.app_id,p_instance); select * into d from atum_private.app_bot_devices where app_id=b.app_id and generation=p_generation for update; if not found or p_generation<>b.device_generation or d.device_id<>p_device_id or p_device_id<>('ATUM_APP_BOT_'||upper(b.slug)||'_'||p_generation) then raise exception 'device_generation_changed' using errcode='PT412'; end if; if d.published_at is not null then if d.ed25519<>p_ed25519 or d.curve25519<>p_curve25519 then raise exception 'device_keys_conflict' using errcode='PT409'; end if; return d.published_at; end if; update atum_private.app_bot_devices set ed25519=p_ed25519,curve25519=p_curve25519,published_at=clock_timestamp() where app_id=b.app_id and generation=p_generation returning published_at into d.published_at; return d.published_at; end $$;

create function atum.app_bot_turn_begin(p_host uuid,p_digest text,p_slug text,p_instance uuid,p_room_id text,p_event_id text,p_event_at timestamptz,p_sender_matrix_user text,p_sender_device text,p_room_kind text,p_invocation_kind text,p_invocation_utf16 integer,p_quote_source text,p_quote_event_id text,p_request_hash text,p_conversation_key bytea) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; t atum_private.app_bot_turns; principal_id uuid; link jsonb;
  version_id uuid; subject_id uuid; subject_token text; install_id uuid; turn_id uuid:=gen_random_uuid(); conversation_id uuid;
  memory_id uuid; epoch integer; linked_at timestamptz; ready_at timestamptz; consent_locale text; display text; profile text;
  envelope text; verdict record; code text; now_at timestamptz:=clock_timestamp(); deadline timestamptz;
begin
  select * into b from atum_private.app_bots where slug=p_slug;
  if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  perform atum_private.app_bot_host_check(p_host,p_digest,b.app_id,p_instance);
  if p_conversation_key is null or octet_length(p_conversation_key) <> 32
    or p_room_id is null or p_event_id is null or p_event_at is null or p_sender_matrix_user is null or p_sender_device is null
    or p_room_kind not in ('direct','group') or p_invocation_kind not in ('direct','mention','reply')
    or (p_room_kind='direct')<>(p_invocation_kind='direct') or p_request_hash !~ '^[a-f0-9]{64}$'
    or (p_quote_source is null)<>(p_quote_event_id is null) or p_quote_source is not null and p_quote_source not in ('bot','explicit')
    or (p_room_kind='direct' and p_quote_source is not null)
    or p_invocation_utf16 is null or p_invocation_utf16<1 or p_invocation_utf16 > (case when p_room_kind='direct' then 20000 else 4000 end) then
    raise exception 'turn_invalid' using errcode='22023';
  end if;
  select * into t from atum_private.app_bot_turns where app_id=b.app_id and room_id=p_room_id and event_id=p_event_id for update;
  if found then
    if t.request_hash<>p_request_hash then raise exception 'turn_conflict' using errcode='PT409'; end if;
    return jsonb_build_object('turn_id',t.id,'state',t.state,'outcome',t.outcome_code,'replay',true,'reply_sha256',t.reply_sha256,'part_sha256s',t.reply_part_sha256s,
      'grant',case when t.envelope_sha256 is null then null else jsonb_build_object('app_id',t.app_id,'turn_id',t.id,'profile',t.profile,'app_version_id',t.app_version_id,'sender_principal',t.sender_principal,'subject_id',t.pairwise_subject_token,'installation_id',t.installation_id,'link_epoch',t.link_epoch,'locale',t.locale,'display_name',t.display_name,'room_kind',t.room_kind,'invocation_kind',t.invocation_kind,'quote_source',t.quote_source,'quote_event_id',t.quote_event_id,'request_hash',t.request_hash,'conversation_id',t.conversation_id,'memory_context_id',t.memory_context_id,'dispatch_deadline',t.dispatch_deadline,'envelope_sha256',t.envelope_sha256,'retrieval_enabled',b.retrieval_enabled) end);
  end if;
  if b.state not in ('active','acceptance') then raise exception 'bot_disabled' using errcode='42501'; end if;
  select h.principal into principal_id from atum_private.human_matrix_users h
    join atum.principals p on p.id=h.principal and p.kind='human' and p.state='active'
    where h.matrix_user=p_sender_matrix_user
      and not exists(select 1 from atum.matrix_agents a where a.principal=h.principal)
      and not exists(select 1 from atum_private.company_room_services s where s.principal=h.principal);
  if principal_id is null then return jsonb_build_object('state','silent','outcome','sender_not_person'); end if;
  if b.state='acceptance' and not principal_id=any(b.acceptance_principals) then return jsonb_build_object('state','silent','outcome','bot_starting'); end if;
  code:=case when p_event_at<now_at-interval '30 minutes' or p_event_at>now_at+interval '5 minutes' then 'missed_while_offline' end;
  if code is null then
    select * into verdict from atum.check_rate_limit('app-bot-sender:'||b.app_id||':'||principal_id,30,600);
    if not verdict.allowed then code:='rate_limited'; end if;
    select * into verdict from atum.check_rate_limit('app-bot-room:'||b.app_id||':'||p_room_id,60,600);
    if not verdict.allowed then code:='rate_limited'; end if;
  end if;
  if code is null and p_room_kind='group' and not b.groups_enabled then code:='groups_unavailable'; end if;
  if code is null then
    select c.locale into consent_locale from atum_private.app_bot_consents c
      where c.principal=principal_id and c.app_id=b.app_id and c.disclosure_version=b.disclosure_version and c.revoked_at is null for share;
    if consent_locale is null then code:='needs_setup'; end if;
  end if;
  if code is null then
    link:=atum.matrix_app_connection_state(principal_id,b.app_id);
    if link->>'state' in ('never_linked','unlinked') then code:='needs_setup';
    elsif not coalesce((link->>'available')::boolean,false) then code:='app_unavailable';
    elsif link->>'readiness'<>'ready' then code:='link_pending';
    else
      install_id:=(link->>'installation_id')::uuid; epoch:=(link->>'link_epoch')::integer;
      select l.linked_at into linked_at from atum.app_account_links l
        where l.app_id=b.app_id and l.installation_id=install_id and l.authority_state='active' for share;
      select e.delivered_at into ready_at from atum.app_claim_lifecycle_outbox e
        where e.app_id=b.app_id and e.installation_id=install_id and e.link_epoch=epoch
          and e.event_type='claim.redeemed' and e.wire_profile='atum.app-lifecycle/2' and e.delivered_at is not null
        order by e.delivered_at desc limit 1;
      if linked_at is null or ready_at is null then code:='app_unavailable';
      elsif ready_at>p_event_at then code:='sent_before_link';
      else
        select s.id,s.subject_token into subject_id,subject_token from atum.app_installations i join atum.app_subjects s on s.id=i.subject_id
          where i.id=install_id and i.app_id=b.app_id and i.status='active' and i.link_epoch=epoch
            and s.status='active' and s.subject_token=link->>'pairwise_subject';
        select active_version_id into version_id from atum.apps where id=b.app_id;
        if subject_id is null or version_id is null then code:='app_unavailable'; end if;
      end if;
    end if;
  end if;
  profile:=case when p_room_kind='direct' then b.direct_profile else b.group_profile end;
  display:=case when consent_locale='vi' then 'Người dùng Atum' else 'Atum user' end;
  deadline:=now_at+case when p_room_kind='direct' then interval '285 seconds' else interval '110 seconds' end;
  if code is null then
    conversation_id:=case when p_room_kind='group' then turn_id else atum_private.app_bot_uuid8(p_conversation_key,'atum.app-bot.dm/1'||E'\n'||b.app_id::text||E'\n'||principal_id::text) end;
    memory_id:=case when p_room_kind='direct' then atum_private.app_bot_uuid8(p_conversation_key,'atum.app-bot.memory/1'||E'\n'||turn_id::text) else null end;
    envelope:=atum_private.app_bot_envelope_fingerprint(profile,turn_id,conversation_id,subject_token,install_id,epoch,consent_locale,display,p_invocation_kind,p_quote_source is not null,memory_id);
  end if;
  insert into atum_private.app_bot_turns(id,app_id,room_id,event_id,request_hash,event_at,sender_matrix_user,sender_device,sender_principal,payer_principal,room_kind,invocation_kind,quote_source,quote_event_id,profile,app_version_id,pairwise_subject_id,pairwise_subject_token,installation_id,link_epoch,locale,display_name,conversation_id,memory_context_id,dispatch_deadline,envelope_sha256,state,outcome_code,notice_locale)
  values(turn_id,b.app_id,p_room_id,p_event_id,p_request_hash,p_event_at,p_sender_matrix_user,p_sender_device,principal_id,principal_id,p_room_kind,p_invocation_kind,p_quote_source,p_quote_event_id,profile,version_id,subject_id,subject_token,install_id,epoch,consent_locale,case when code is null then display else null end,conversation_id,memory_id,deadline,envelope,case when code is null then 'dispatching' else 'refused' end,code,case when code is null then null else consent_locale end) returning * into t;
  return jsonb_build_object('turn_id',t.id,'state',t.state,'outcome',t.outcome_code,'replay',false,'reply_sha256',t.reply_sha256,'part_sha256s',t.reply_part_sha256s,
    'grant',case when code is null then jsonb_build_object('app_id',t.app_id,'turn_id',t.id,'profile',t.profile,'app_version_id',t.app_version_id,'sender_principal',t.sender_principal,'subject_id',t.pairwise_subject_token,'installation_id',t.installation_id,'link_epoch',t.link_epoch,'locale',t.locale,'display_name',t.display_name,'room_kind',t.room_kind,'invocation_kind',t.invocation_kind,'quote_source',t.quote_source,'quote_event_id',t.quote_event_id,'request_hash',t.request_hash,'conversation_id',t.conversation_id,'memory_context_id',t.memory_context_id,'dispatch_deadline',t.dispatch_deadline,'envelope_sha256',t.envelope_sha256,'retrieval_enabled',b.retrieval_enabled) else null end);
end $$;
create function atum.app_bot_turn_attempt_begin(p_host uuid,p_digest text,p_slug text,p_instance uuid,p_turn uuid,p_kind text) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; t atum_private.app_bot_turns; n integer; attempt_deadline timestamptz;
begin
  select * into b from atum_private.app_bots where slug=p_slug; if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  perform atum_private.app_bot_host_check(p_host,p_digest,b.app_id,p_instance);
  select * into t from atum_private.app_bot_turns where id=p_turn and app_id=b.app_id for update;
  if not found or p_kind not in ('execution','retrieval') then raise exception 'turn_not_attemptable' using errcode='PT409'; end if;
  -- An abandoned provider call at its frozen deadline is never replayed: close its
  -- attempt and make the reconciliation outcome durable before returning it.
  if exists(select 1 from atum_private.app_bot_turn_attempts a where a.turn_id=t.id and a.kind='execution' and a.finished_at is null and a.deadline<=clock_timestamp()) then
    update atum_private.app_bot_turn_attempts set finished_at=clock_timestamp(),outcome='unknown',result_class='app_timeout'
      where turn_id=t.id and kind='execution' and finished_at is null;
    update atum_private.app_bot_turns set state='reconciling',outcome_code='app_timeout' where id=t.id and outcome_code is null;
    return jsonb_build_object('attempt',null,'state','reconciling','outcome','app_timeout');
  end if;
  select * into t from atum_private.app_bot_turns where id=p_turn;
  if (p_kind='execution' and (t.state<>'dispatching' or t.outcome_code is not null or t.envelope_sha256 is null))
    or (p_kind='retrieval' and (not b.retrieval_enabled or t.state<>'answered' or t.outcome_code<>'reply' or t.reply_sha256 is null or t.published_at is not null or t.undeliverable_reason is not null)) then
    raise exception 'turn_not_attemptable' using errcode='PT409';
  end if;
  if exists(select 1 from atum_private.app_bot_turn_attempts a where a.turn_id=t.id and a.kind=p_kind and a.finished_at is null) then raise exception 'turn_in_progress' using errcode='PT409'; end if;
  if p_kind='execution' and t.dispatch_deadline<=clock_timestamp() then
    update atum_private.app_bot_turns set state='reconciling',outcome_code='app_timeout' where id=t.id and outcome_code is null;
    return jsonb_build_object('attempt',null,'state','reconciling','outcome','app_timeout');
  end if;
  select coalesce(max(attempt),0)+1 into n from atum_private.app_bot_turn_attempts where turn_id=t.id and kind=p_kind;
  if n>3 then raise exception 'attempt_limit' using errcode='PT409'; end if;
  attempt_deadline:=case when p_kind='execution' then t.dispatch_deadline else clock_timestamp()+interval '110 seconds' end;
  insert into atum_private.app_bot_turn_attempts(turn_id,kind,attempt,deadline) values(t.id,p_kind,n,attempt_deadline);
  if p_kind='execution' and t.first_attempt_at is null then update atum_private.app_bot_turns set first_attempt_at=clock_timestamp() where id=t.id; end if;
  if p_kind='retrieval' then update atum_private.app_bot_turns set retrieval_count=n where id=t.id; end if;
  return jsonb_build_object('attempt',n,'deadline',attempt_deadline);
end $$;
create function atum.app_bot_turn_attempt_finish(p_host uuid,p_digest text,p_slug text,p_instance uuid,p_turn uuid,p_kind text,p_attempt integer,p_outcome text,p_result_class text) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; t atum_private.app_bot_turns; a atum_private.app_bot_turn_attempts;
begin
  select * into b from atum_private.app_bots where slug=p_slug; if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  perform atum_private.app_bot_host_check(p_host,p_digest,b.app_id,p_instance);
  select * into t from atum_private.app_bot_turns where id=p_turn and app_id=b.app_id for update;
  select * into a from atum_private.app_bot_turn_attempts where turn_id=p_turn and kind=p_kind and attempt=p_attempt for update;
  if not found or a.outcome is not null or p_outcome not in ('result','refused_before_execution','unknown') then raise exception 'attempt_invalid' using errcode='22023'; end if;
  update atum_private.app_bot_turn_attempts set finished_at=clock_timestamp(),outcome=p_outcome,result_class=p_result_class where turn_id=p_turn and kind=p_kind and attempt=p_attempt;
  if p_outcome='unknown' then update atum_private.app_bot_turns set state='reconciling',outcome_code=case when p_result_class='app_timeout' then 'app_timeout' else 'outcome_unknown' end where id=p_turn and outcome_code is null; end if;
  return true;
end $$;
create function atum.app_bot_turn_finish(p_host uuid,p_digest text,p_slug text,p_instance uuid,p_turn uuid,p_outcome text,p_unknown boolean default false,p_reply_sha256 text default null,p_part_sha256s text[] default null) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; t atum_private.app_bot_turns; parts integer; result_state text;
begin
  select * into b from atum_private.app_bots where slug=p_slug; if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  perform atum_private.app_bot_host_check(p_host,p_digest,b.app_id,p_instance);
  select * into t from atum_private.app_bot_turns where id=p_turn and app_id=b.app_id for update;
  if not found then raise exception 'turn_unknown' using errcode='22023'; end if;
  if t.outcome_code is not null then return jsonb_build_object('state',t.state,'outcome',t.outcome_code,'replay',true); end if;
  if p_outcome is null then raise exception 'outcome_invalid' using errcode='22023'; end if;
  result_state:=case when p_unknown then 'reconciling' when p_outcome='reply' then 'answered' else 'notice' end;
  parts:=cardinality(p_part_sha256s);
  if (result_state='answered')<>(p_outcome='reply' and p_reply_sha256 ~ '^[a-f0-9]{64}$' and parts between 1 and 4
      and not exists(select 1 from unnest(p_part_sha256s) x where x !~ '^[a-f0-9]{64}$'))
    or (result_state<>'answered' and (p_reply_sha256 is not null or p_part_sha256s is not null))
    or (result_state='reconciling' and p_outcome not in ('outcome_unknown','app_timeout')) then raise exception 'outcome_invalid' using errcode='22023'; end if;
  update atum_private.app_bot_turns set state=result_state,outcome_code=p_outcome,reply_sha256=p_reply_sha256,reply_part_count=parts,reply_part_sha256s=p_part_sha256s,notice_locale=case when result_state='notice' then t.locale else null end where id=t.id;
  return jsonb_build_object('state',result_state,'outcome',p_outcome,'replay',false);
end $$;
create function atum.app_bot_turn_published(p_host uuid,p_digest text,p_slug text,p_instance uuid,p_turn uuid,p_event_ids text[] default null,p_undeliverable text default null) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; t atum_private.app_bot_turns;
begin
  select * into b from atum_private.app_bots where slug=p_slug; if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  perform atum_private.app_bot_host_check(p_host,p_digest,b.app_id,p_instance);
  select * into t from atum_private.app_bot_turns where id=p_turn and app_id=b.app_id for update;
  if not found or (p_event_ids is null)=(p_undeliverable is null) then raise exception 'publication_invalid' using errcode='22023'; end if;
  if t.published_at is not null then
    if p_event_ids is distinct from t.published_event_ids or p_undeliverable is not null then raise exception 'publication_conflict' using errcode='PT409'; end if;
    return jsonb_build_object('state','published','replay',true);
  end if;
  if t.undeliverable_reason is not null then
    if p_undeliverable is distinct from t.undeliverable_reason or p_event_ids is not null then raise exception 'publication_conflict' using errcode='PT409'; end if;
    return jsonb_build_object('state','undeliverable','replay',true);
  end if;
  if t.state<>'answered' or t.outcome_code<>'reply' then raise exception 'publication_invalid' using errcode='22023'; end if;
  if p_event_ids is not null and (cardinality(p_event_ids)<>t.reply_part_count or exists(select 1 from unnest(p_event_ids) x where x is null or x='')) then raise exception 'publication_parts_invalid' using errcode='22023'; end if;
  if p_undeliverable is not null and p_undeliverable not in ('not_in_room','forbidden','too_large','encryption_failed','sender_left','privacy_changed','readback_incomplete','generation_lost','replay_mismatch','replay_unavailable') then raise exception 'publication_invalid' using errcode='22023'; end if;
  update atum_private.app_bot_turns set state=case when p_event_ids is null then 'undeliverable' else 'published' end,published_event_ids=p_event_ids,published_at=case when p_event_ids is null then null else clock_timestamp() end,undeliverable_reason=p_undeliverable where id=t.id;
  return jsonb_build_object('state',case when p_event_ids is null then 'undeliverable' else 'published' end,'replay',false);
end $$;
create function atum.app_bot_turns_unpublished(
  p_host uuid,p_digest text,p_slug text,p_instance uuid,p_since timestamptz,
  p_after_created_at timestamptz default null,p_after_turn uuid default null,p_limit integer default 200
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots;
begin
  select * into b from atum_private.app_bots where slug=p_slug;
  if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  perform atum_private.app_bot_host_check(p_host,p_digest,b.app_id,p_instance);
  if p_since is null or (p_after_created_at is null)<>(p_after_turn is null) or p_limit is null or p_limit not between 1 and 200 then
    raise exception 'unpublished_cursor_invalid' using errcode='22023';
  end if;
  return (
    with rows as (
      select * from atum_private.app_bot_turns where app_id=b.app_id and created_at>=p_since
        and (p_after_created_at is null or (created_at,id)>(p_after_created_at,p_after_turn))
        and reply_sha256 is not null and published_at is null and undeliverable_reason is null
      order by created_at,id limit p_limit+1
    ), visible as (select * from rows order by created_at,id limit p_limit)
    select jsonb_build_object(
      'turns',(select coalesce(jsonb_agg(jsonb_build_object('turn_id',t.id,'room_id',t.room_id,'event_id',t.event_id,
        'room_kind',t.room_kind,'parts',t.reply_part_count,'reply_sha256',t.reply_sha256,
        'request_hash',t.request_hash,'source',jsonb_build_object('event_ts',floor(extract(epoch from t.event_at)*1000)::bigint,
          'sender',t.sender_matrix_user,'sender_device',t.sender_device,'invocation_kind',t.invocation_kind,
          'quote_source',t.quote_source,'quote_event_id',t.quote_event_id),
        'part_sha256',t.reply_part_sha256s,'admitted_at',t.created_at,
        'grant',atum_private.app_bot_turn_grant(t,b)) order by t.created_at,t.id),'[]'::jsonb) from visible t),
      'next_cursor',case when exists(select 1 from rows offset p_limit) then
        (select jsonb_build_object('admitted_at',t.created_at,'turn_id',t.id) from visible t order by t.created_at desc,t.id desc limit 1)
        else null end
    )
  );
end $$;
create function atum.app_bot_maintenance(p_host uuid,p_digest text,p_slug text,p_instance uuid) returns integer language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare b atum_private.app_bots;n integer;begin select * into b from atum_private.app_bots where slug=p_slug;perform atum_private.app_bot_host_check(p_host,p_digest,b.app_id,p_instance);n:=atum.app_bot_turns_purge('maintenance:'||p_host::text,clock_timestamp());update atum_private.app_bots set last_purged_at=clock_timestamp() where app_id=b.app_id;return n;end $$;

create function atum.app_bot_catalog(p_principal uuid) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if not exists(select 1 from atum.principals p where p.id=p_principal and p.kind='human' and p.state='active') then
    raise exception 'matrix_denied' using errcode='42501';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
    'v',1,'slug',b.slug,'user_id',b.matrix_user,'handle',b.handle,'display_name',b.display_name,
    'avatar',jsonb_build_object('url','https://api.atumplatform.com'||b.avatar_path,'sha256',b.avatar_sha256),
    'device_generation',b.device_generation,'device',case when d.published_at is null then null else
      jsonb_build_object('device_id',d.device_id,'ed25519',d.ed25519,'curve25519',d.curve25519) end,
    'state',case when b.state='paused' then 'paused'
      when b.state='acceptance' and not p_principal=any(b.acceptance_principals) then 'starting'
      when b.state='provisioning' or d.published_at is null then 'starting'
      when b.lease_expires_at is null or b.lease_expires_at<=clock_timestamp() or b.session_state='reconciling' then 'unavailable'
      else 'active' end,
    'groups',b.groups_enabled,
    'consent',case when c.principal is not null and c.revoked_at is null and c.disclosure_version=b.disclosure_version then 'accepted' else 'required' end,
    'disclosure_version',b.disclosure_version,'open_route_id',b.open_route,
    'open_shared_memory',(b.slug='moon'),'purchase_route_id',b.purchase_route
  ) order by b.slug)
  from atum_private.app_bots b
  join atum_private.app_bot_devices d on d.app_id=b.app_id and d.generation=b.device_generation
  left join atum_private.app_bot_consents c on c.app_id=b.app_id and c.principal=p_principal), '[]'::jsonb);
end $$;
create function atum.app_bot_status(p_principal uuid,p_slug text) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; bot jsonb; c atum_private.app_bot_consents; link jsonb;
begin
  select * into b from atum_private.app_bots where slug=p_slug;
  if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  if not exists(select 1 from atum.principals where id=p_principal and kind='human' and state='active') then raise exception 'matrix_denied' using errcode='42501'; end if;
  select x into bot from jsonb_array_elements(atum.app_bot_catalog(p_principal)) x where x->>'slug'=p_slug;
  select * into c from atum_private.app_bot_consents where principal=p_principal and app_id=b.app_id;
  link:=atum.matrix_app_connection_state(p_principal,b.app_id);
  return jsonb_build_object('profile','atum.app-bot-status/1','bot',bot,
    'consent',jsonb_build_object('state',case when c.principal is null then 'required' when c.revoked_at is not null then 'revoked' else 'accepted' end,
      'disclosure_version',b.disclosure_version,'locale',case when c.revoked_at is null then c.locale else null end,'accepted_at',c.accepted_at),
    'link',jsonb_build_object('state',coalesce(link->>'state','never_linked'),'ready',coalesce(link->>'readiness'='ready',false),'available',coalesce((link->>'available')::boolean,false)));
end $$;
create function atum.app_bot_consent(p_principal uuid,p_slug text,p_version integer,p_locale text) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare b atum_private.app_bots;begin select * into b from atum_private.app_bots where slug=p_slug;if not found or p_locale !~ '^[A-Za-z0-9-]{2,32}$' then raise exception 'app_bot_invalid' using errcode='22023';end if;if p_version<>b.disclosure_version then raise exception 'disclosure_version_stale' using errcode='PT409';end if;if not exists(select 1 from atum.principals where id=p_principal and kind='human' and state='active') then raise exception 'matrix_denied' using errcode='42501';end if;insert into atum_private.app_bot_consents(principal,app_id,disclosure_version,locale,accepted_via,revoked_at) values(p_principal,b.app_id,p_version,p_locale,'desktop',null) on conflict(principal,app_id) do update set disclosure_version=excluded.disclosure_version,locale=excluded.locale,accepted_at=clock_timestamp(),revoked_at=null;return atum.app_bot_status(p_principal,p_slug);end $$;
create function atum.app_bot_consent_revoke(p_principal uuid,p_slug text) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare b atum_private.app_bots;begin select * into b from atum_private.app_bots where slug=p_slug;if not found then raise exception 'app_bot_unknown' using errcode='22023';end if;update atum_private.app_bot_consents set revoked_at=clock_timestamp() where principal=p_principal and app_id=b.app_id and revoked_at is null;return found;end $$;
create function atum.app_bot_turn_outcome(p_principal uuid,p_slug text,p_room text,p_event text) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; t atum_private.app_bot_turns; state_value text; code text; action jsonb;
begin
  if not exists(select 1 from atum.principals p where p.id=p_principal and p.kind='human' and p.state='active') then raise exception 'matrix_denied' using errcode='42501'; end if;
  select * into b from atum_private.app_bots where slug=p_slug;
  if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  select * into t from atum_private.app_bot_turns where app_id=b.app_id and room_id=p_room and event_id=p_event and sender_principal=p_principal;
  if not found then return jsonb_build_object('profile','atum.app-bot-outcome/1','state','none','code',null,'action',null,'locale','vi'); end if;
  state_value:=case when t.state='dispatching' then 'pending' when t.state in ('answered','published') then 'answered' when t.state='undeliverable' then 'undeliverable' else 'notice' end;
  code:=case when state_value='answered' then null when state_value='undeliverable' then 'undeliverable' else t.outcome_code end;
  action:=case when code='needs_setup' then jsonb_build_object('kind','open_setup','app',b.slug)
    when code='groups_unavailable' then jsonb_build_object('kind','open_bot_dm','app',b.slug)
    when code='needs_intake' or (code='app_timeout' and b.slug='moon') then jsonb_build_object('kind','open_app_route','app',b.slug,'route_id','chat')
    when code='allowance_exhausted' then jsonb_build_object('kind','open_app_route','app',b.slug,'route_id',b.purchase_route)
    else null end;
  return jsonb_build_object('profile','atum.app-bot-outcome/1','state',state_value,'code',code,'action',action,'locale',coalesce(t.locale,'vi'));
end $$;

create function atum.app_bot_host_add(p_operator text,p_host uuid,p_digest text) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ begin if p_operator is null or length(p_operator)<3 or p_host is null or p_digest !~ '^[a-f0-9]{64}$' then raise exception 'app_bot_invalid' using errcode='22023';end if;insert into atum_private.app_bot_hosts(id) values(p_host) on conflict do nothing;insert into atum_private.app_bot_host_credentials(host_id,digest) values(p_host,p_digest) on conflict do nothing;if (select count(*) from atum_private.app_bot_host_credentials where host_id=p_host and retired_at is null)>2 then raise exception 'credential_limit' using errcode='PT409';end if;return true;end $$;
create function atum.app_bot_host_credential_retire(p_operator text,p_host uuid,p_digest text) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ begin update atum_private.app_bot_host_credentials set retired_at=clock_timestamp() where host_id=p_host and digest=p_digest and retired_at is null;if not found then raise exception 'credential_unknown' using errcode='22023';end if;return true;end $$;
create function atum.app_bot_provision(p_operator text,p_slug text,p_issuer text,p_mas_user text) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare b atum_private.app_bots;begin select * into b from atum_private.app_bots where slug=p_slug for update;if not found or p_operator is null or p_issuer is null or p_mas_user is null then raise exception 'app_bot_invalid' using errcode='22023';end if;if b.state<>'provisioning' then return b.issuer=p_issuer and b.mas_user=p_mas_user;end if;if exists(select 1 from atum.principal_identities where issuer=p_issuer and subject=p_mas_user) then raise exception 'app_bot_identity_conflict' using errcode='PT409';end if;insert into atum.principal_identities(issuer,subject,principal) values(p_issuer,p_mas_user,b.principal);update atum_private.app_bots set issuer=p_issuer,mas_user=p_mas_user,matrix_user='@app-'||p_slug||':atumplatform.com',state='paused' where app_id=b.app_id;return true;end $$;
create function atum.app_bot_set_state(p_operator text,p_slug text,p_state text) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ begin if p_operator is null or p_state not in ('paused','acceptance','active') then raise exception 'app_bot_invalid' using errcode='22023';end if;update atum_private.app_bots set state=p_state where slug=p_slug and state<>'provisioning';if not found then raise exception 'app_bot_invalid' using errcode='22023';end if;return true;end $$;
create function atum.app_bot_set_groups(p_operator text,p_slug text,p_enabled boolean) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ begin if p_operator is null then raise exception 'app_bot_invalid' using errcode='22023';end if;update atum_private.app_bots set groups_enabled=p_enabled where slug=p_slug;if not found then raise exception 'app_bot_unknown' using errcode='22023';end if;return true;end $$;
create function atum.app_bot_set_retrieval(p_operator text,p_slug text,p_enabled boolean) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ begin if p_operator is null then raise exception 'app_bot_invalid' using errcode='22023';end if;update atum_private.app_bots set retrieval_enabled=p_enabled where slug=p_slug;if not found then raise exception 'app_bot_unknown' using errcode='22023';end if;return true;end $$;
create function atum.app_bot_set_acceptance(p_operator text,p_slug text,p_principals uuid[]) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ begin if p_operator is null or cardinality(p_principals)>5 or exists(select 1 from unnest(p_principals) x left join atum.principals p on p.id=x and p.kind='human' and p.state='active' where p.id is null) then raise exception 'app_bot_invalid' using errcode='22023';end if;update atum_private.app_bots set acceptance_principals=coalesce(p_principals,'{}') where slug=p_slug;if not found then raise exception 'app_bot_unknown' using errcode='22023';end if;return true;end $$;
create function atum.app_bot_bump_generation(p_operator text,p_slug text) returns text language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare b atum_private.app_bots; old_session text;begin if p_operator is null then raise exception 'app_bot_invalid' using errcode='22023';end if;select * into b from atum_private.app_bots where slug=p_slug for update;if not found then raise exception 'app_bot_unknown' using errcode='22023';end if;old_session:=b.session_id;update atum_private.app_bot_devices set retired_at=clock_timestamp() where app_id=b.app_id and generation=b.device_generation and retired_at is null;update atum_private.app_bots set device_generation=device_generation+1,session_id=null,session_expires_at=null,session_state='none',session_operation_id=null where app_id=b.app_id;insert into atum_private.app_bot_devices(app_id,generation,device_id) values(b.app_id,b.device_generation+1,'ATUM_APP_BOT_'||upper(b.slug)||'_'||(b.device_generation+1));return old_session;end $$;
create function atum.app_bot_turns_unresolved() returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$ select coalesce(jsonb_agg(jsonb_build_object('turn_id',t.id,'slug',b.slug,'created_at',t.created_at,'outcome',t.outcome_code)),'[]'::jsonb) from atum_private.app_bot_turns t join atum_private.app_bots b on b.app_id=t.app_id where t.state='reconciling' and t.reconciliation_resolution is null $$;
create function atum.app_bot_turn_resolve(p_operator text,p_turn uuid,p_resolution text) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ begin if p_operator is null or p_resolution not in ('refunded','charged_answer_lost','confirmed_answered') then raise exception 'app_bot_invalid' using errcode='22023';end if;update atum_private.app_bot_turns set reconciliation_resolution=p_resolution,reconciliation_resolved_at=clock_timestamp(),updated_at=clock_timestamp() where id=p_turn and state='reconciling' and reconciliation_resolution is null;if not found then raise exception 'turn_not_reconciling' using errcode='PT409';end if;return true;end $$;
create function atum.app_bot_turns_purge(p_operator text,p_before timestamptz default clock_timestamp()) returns integer language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare n integer;begin if p_operator is null then raise exception 'app_bot_invalid' using errcode='22023';end if;delete from atum_private.app_bot_turns where coalesce(reconciliation_resolved_at,created_at)<p_before-interval '90 days' and (state<>'reconciling' or reconciliation_resolution is not null);get diagnostics n=row_count;delete from atum_private.app_bot_consents where revoked_at<p_before-interval '90 days';return n;end $$;

alter table atum_private.app_bot_hosts enable row level security; alter table atum_private.app_bot_host_credentials enable row level security; alter table atum_private.app_bots enable row level security; alter table atum_private.app_bot_devices enable row level security; alter table atum_private.app_bot_consents enable row level security; alter table atum_private.app_bot_turns enable row level security; alter table atum_private.app_bot_turn_attempts enable row level security;
revoke all on atum_private.app_bot_hosts,atum_private.app_bot_host_credentials,atum_private.app_bots,atum_private.app_bot_devices,atum_private.app_bot_consents,atum_private.app_bot_turns,atum_private.app_bot_turn_attempts from public,anon,authenticated,service_role;
revoke all on function atum_private.app_bot_utf16_units(text),atum_private.app_bot_uuid8(bytea,text),atum_private.app_bot_envelope_fingerprint(text,uuid,uuid,text,uuid,integer,text,text,text,boolean,uuid),atum_private.app_bot_host_check(uuid,text,uuid,uuid),atum_private.app_bot_turn_grant(atum_private.app_bot_turns,atum_private.app_bots),atum_private.app_bot_turn_guard(),atum_private.app_bot_attempt_guard() from public,anon,authenticated,service_role;
do $$ declare f regprocedure; begin
  for f in select p.oid::regprocedure from pg_proc p where p.pronamespace='atum'::regnamespace and p.proname like 'app_bot_%' loop
    execute format('revoke all on function %s from public,anon,authenticated', f);
  end loop;
end $$;
grant execute on function atum.app_bot_host_bots(uuid,text),atum.app_bot_lease(uuid,text,text,uuid,text),atum.app_bot_session_binding(uuid,text,text,uuid),atum.app_bot_session_begin(uuid,text,text,uuid,text,integer),atum.app_bot_session_finish(uuid,text,text,uuid,uuid,text,timestamptz),atum.app_bot_session_abandon(uuid,text,text,uuid,uuid),atum.app_bot_session_reconcile(uuid,text,text,uuid,boolean),atum.app_bot_device_publish(uuid,text,text,uuid,integer,text,text,text),atum.app_bot_turn_begin(uuid,text,text,uuid,text,text,timestamptz,text,text,text,text,integer,text,text,text,bytea),atum.app_bot_turn_attempt_begin(uuid,text,text,uuid,uuid,text),atum.app_bot_turn_attempt_finish(uuid,text,text,uuid,uuid,text,integer,text,text),atum.app_bot_turn_finish(uuid,text,text,uuid,uuid,text,boolean,text,text[]),atum.app_bot_turn_published(uuid,text,text,uuid,uuid,text[],text),atum.app_bot_turns_unpublished(uuid,text,text,uuid,timestamptz,timestamptz,uuid,integer),atum.app_bot_maintenance(uuid,text,text,uuid),atum.app_bot_catalog(uuid),atum.app_bot_status(uuid,text),atum.app_bot_consent(uuid,text,integer,text),atum.app_bot_consent_revoke(uuid,text),atum.app_bot_turn_outcome(uuid,text,text,text) to service_role;
grant execute on function atum.app_bot_host_add(text,uuid,text),atum.app_bot_host_credential_retire(text,uuid,text),atum.app_bot_provision(text,text,text,text),atum.app_bot_set_state(text,text,text),atum.app_bot_set_groups(text,text,boolean),atum.app_bot_set_retrieval(text,text,boolean),atum.app_bot_set_acceptance(text,text,uuid[]),atum.app_bot_bump_generation(text,text),atum.app_bot_turns_unresolved(),atum.app_bot_turn_resolve(text,uuid,text),atum.app_bot_turns_purge(text,timestamptz) to service_role;
commit;
