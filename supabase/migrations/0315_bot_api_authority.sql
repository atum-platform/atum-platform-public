-- 0315: Atum Bot API v1.1 database authority.
-- Contract mirror: spec/bot-api/v1/README.md and @atum/protocol 0.7.46.
-- Depends only on production-proven 0012 apps, 0132 principals, 0185 app_bots
-- and pgcrypto; it has no dependency on the production-held migrations.
begin;
set local lock_timeout='5s';

do $$ begin
  if to_regclass('atum.apps') is null or to_regclass('atum.principals') is null
    or to_regclass('atum_private.app_bots') is null
    or to_regprocedure('extensions.gen_random_bytes(integer)') is null
    or to_regprocedure('extensions.digest(bytea,text)') is null then
    raise exception '0315 refused: production Bot API predecessors are absent';
  end if;
end $$;

create table atum_private.bot_api_apps(
  app_id uuid primary key references atum.apps(id) on delete restrict,
  bot_id uuid not null unique references atum_private.app_bots(app_id) on delete restrict,
  transport_mode text not null default 'legacy_turn' check(transport_mode in('legacy_turn','bot_api')),
  config_epoch bigint not null default 1 check(config_epoch>0),
  next_update_id bigint not null default 1 check(next_update_id between 1 and 9007199254740991),
  access_epoch bigint not null default 1 check(access_epoch>0),access_revoked_at timestamptz,
  updated_at timestamptz not null default clock_timestamp()
);
create table atum_private.bot_api_tokens(
  app_id uuid not null references atum_private.bot_api_apps(app_id) on delete cascade,
  key_id text not null check(key_id~'^[A-Za-z0-9]{12}$'),digest text not null check(digest~'^[a-f0-9]{64}$'),
  prefix text not null check(prefix=('atum_'||key_id)),created_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz,revoke_after timestamptz,revoked_at timestamptz,last_used_at timestamptz,
  primary key(app_id,key_id),unique(digest),check(expires_at is null or expires_at>created_at),check(revoke_after is null or revoke_after>=created_at)
);
create index bot_api_tokens_live on atum_private.bot_api_tokens(key_id) where revoked_at is null;
create table atum_private.bot_api_pairwise_ids(
  app_id uuid not null references atum_private.bot_api_apps(app_id) on delete cascade,
  kind text not null check(kind in('person','bot','group')),principal_ref text not null check(octet_length(principal_ref) between 1 and 1024),
  numeric_id bigint not null check(numeric_id<>0 and abs(numeric_id)<=4503599627370495),created_at timestamptz not null default clock_timestamp(),
  primary key(app_id,kind,principal_ref),check((kind='group')=(numeric_id<0))
);
create unique index bot_api_pairwise_magnitude on atum_private.bot_api_pairwise_ids(app_id,abs(numeric_id));
create table atum_private.bot_api_chat_sequences(
  app_id uuid not null references atum_private.bot_api_apps(app_id) on delete cascade,
  chat_id bigint not null check(chat_id<>0 and abs(chat_id)<=4503599627370495),
  next_message_id bigint not null default 1 check(next_message_id between 1 and 9007199254740991),primary key(app_id,chat_id)
);
create table atum_private.bot_api_webhooks(
  app_id uuid primary key references atum_private.bot_api_apps(app_id) on delete cascade,
  url text,secret_token text,allowed_updates text[] not null default array['message'],
  max_connections integer not null default 8 check(max_connections between 1 and 8),
  paused_at timestamptz,pause_reason text,last_error_at timestamptz,last_error text,last_2xx_at timestamptz,
  updated_at timestamptz not null default clock_timestamp(),check((url is null)=(secret_token is null)),
  check(secret_token is null or (secret_token~'^[A-Za-z0-9_-]+$' and char_length(secret_token) between 1 and 256)),
  check(url is null or url~'^https://[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?(?:/[^#]*)?$'),check(allowed_updates=array['message']::text[])
);
create table atum_private.bot_api_admissions(
  id uuid primary key default gen_random_uuid(),app_id uuid not null references atum_private.bot_api_apps(app_id),
  source_transport text not null check(source_transport='client_sync'),room_ref text not null,event_ref text not null,
  source_kind text not null check(source_kind in('message','start')),mode text not null check(mode in('legacy_turn','bot_api')),
  admitted_room_ref text not null,chat_id bigint,update_id bigint,public_update jsonb,access_epoch bigint not null,
  admitted_at timestamptz not null default clock_timestamp(),unique(app_id,room_ref,event_ref,source_kind),unique(app_id,update_id),
  check((mode='bot_api')=(update_id is not null)),check(update_id is null or update_id between 1 and 9007199254740991),
  check((mode='legacy_turn' and chat_id is null and public_update is null) or (mode='bot_api' and chat_id<>0 and jsonb_typeof(public_update)='object'))
);
create table atum_private.bot_api_outbound(
  id uuid primary key default gen_random_uuid(),app_id uuid not null references atum_private.bot_api_apps(app_id),bot_id uuid not null,
  chat_id bigint not null,message_id bigint,room_ref text not null,method text not null check(method in('sendMessage','sendPhoto','sendChatAction')),
  request jsonb not null check(jsonb_typeof(request)='object'),message jsonb,request_sha256 text not null check(request_sha256~'^[a-f0-9]{64}$'),
  idempotency_key text check(idempotency_key~'^[A-Za-z0-9:_-]{1,128}$'),matrix_txn_id text not null check(matrix_txn_id~'^atum-bot-[A-Za-z0-9_-]{16,192}$'),
  device_generation integer not null check(device_generation>0),state text not null default 'reserved' check(state in('reserved','leased','confirmed','unknown','failed','access_revoked')),
  attempt integer not null default 0 check(attempt between 0 and 8),next_attempt_at timestamptz not null default clock_timestamp(),
  lease_owner text,lease_fence bigint not null default 0,lease_expires_at timestamptz,matrix_event_ref text,
  created_at timestamptz not null default clock_timestamp(),updated_at timestamptz not null default clock_timestamp(),
  unique(app_id,chat_id,message_id),unique(app_id,matrix_txn_id),unique(app_id,idempotency_key),check(bot_id=app_id),
  check((method='sendChatAction')=(message is null)),check(message_id is null or message_id between 1 and 9007199254740991)
);
create index bot_api_outbound_claim on atum_private.bot_api_outbound(app_id,chat_id,created_at,id)
 where state in('reserved','leased','unknown');
create table atum_private.bot_api_media(
  id uuid primary key default gen_random_uuid(),app_id uuid not null references atum_private.bot_api_apps(app_id),
  chat_id bigint not null,file_id text not null,file_unique_id text not null,file_path text not null,object_ref text not null,
  sha256 text check(sha256 is null or sha256~'^[a-f0-9]{64}$'),mime text not null check(mime in('image/jpeg','image/png','image/webp')),
  byte_size integer not null check(byte_size between 1 and 10485760),width integer not null check(width between 1 and 65535),height integer not null check(height between 1 and 65535),
  access_epoch bigint not null,expires_at timestamptz not null,revoked_at timestamptz,created_at timestamptz not null default clock_timestamp(),
  unique(app_id,file_id),unique(app_id,file_unique_id),unique(file_path),check(file_id~'^file_[A-Za-z0-9_-]{16,192}$'),
  check(file_unique_id~'^fu_[A-Za-z0-9_-]{16,192}$'),
  check(file_path~'^media/[A-Za-z0-9/_.-]+$' and char_length(file_path)-6 between 1 and 384),
  check(width::bigint*height::bigint<=40000000)
);
create table atum_private.bot_api_deliveries(
  delivery_id uuid primary key default gen_random_uuid(),admission_id uuid not null references atum_private.bot_api_admissions(id) on delete cascade,
  app_id uuid not null references atum_private.bot_api_apps(app_id),chat_id bigint not null,update_id bigint not null,config_epoch bigint not null,
  state text not null default 'pending' check(state in('pending','leased','accepted','retry','paused','dead_letter','terminal_not_received','quarantined','revoked')),
  attempt integer not null default 0 check(attempt>=0),failure_started_at timestamptz,next_attempt_at timestamptz not null default clock_timestamp(),
  lease_owner text,lease_fence bigint not null default 0,lease_expires_at timestamptz,exact_body text not null check(octet_length(exact_body)>=2),
  exact_body_sha256 text not null check(exact_body_sha256~'^[a-f0-9]{64}$'),terminal_reason text,terminal_at timestamptz,
  updated_at timestamptz not null default clock_timestamp(),unique(app_id,update_id)
);
create index bot_api_deliveries_claim on atum_private.bot_api_deliveries(app_id,next_attempt_at,update_id) where state in('pending','retry','leased');
create table atum_private.bot_api_rate_limits(
  app_id uuid not null references atum_private.bot_api_apps(app_id) on delete cascade,
  bucket text not null check(bucket in('token_api','webhook_config','chat_send_bot','chat_send_second','chat_send_minute','chat_action')),
  subject text not null check(octet_length(subject) between 1 and 255),tokens numeric not null check(tokens>=0),
  updated_at timestamptz not null default clock_timestamp(),primary key(app_id,bucket,subject)
);
create table atum_private.bot_api_failed_token_rate_limits(
  bucket text not null check(bucket in('failed_token_ip','failed_token_key')),
  subject text not null check(octet_length(subject) between 1 and 255),tokens numeric not null check(tokens>=0),
  updated_at timestamptz not null default clock_timestamp(),primary key(bucket,subject)
);
create table atum_private.bot_api_operator_audit(
  id bigint generated always as identity primary key,app_id uuid not null references atum_private.bot_api_apps(app_id) on delete cascade,
  action text not null check(action in('token_issue','token_rotate','token_revoke','endpoint_pause','endpoint_resume','delivery_drop','delivery_replay','drop_pending','access_revoke','mode_set')),
  delivery_id uuid,reason text,actor text not null default session_user,detail jsonb not null default '{}'::jsonb,created_at timestamptz not null default clock_timestamp()
);

do $$ declare n text;begin foreach n in array array['bot_api_apps','bot_api_tokens','bot_api_pairwise_ids','bot_api_chat_sequences','bot_api_webhooks','bot_api_admissions','bot_api_outbound','bot_api_media','bot_api_deliveries','bot_api_rate_limits','bot_api_failed_token_rate_limits','bot_api_operator_audit'] loop
 execute format('alter table atum_private.%I enable row level security',n);
 execute format('revoke all on atum_private.%I from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress',n);
end loop;end $$;

-- Extend the existing authenticated host catalog without creating a second
-- discovery path. Unregistered apps remain legacy/null until token issuance
-- creates their Bot API authority row.
create or replace function atum.app_bot_host_bots(p_host uuid,p_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.app_bot_host_check(p_host,p_digest);
  return jsonb_build_object('profile','atum.app-bots-host/1','bots',(
    select coalesce(jsonb_agg(jsonb_build_object(
      'slug',b.slug,'app_id',b.app_id,'user_id',b.matrix_user,'handle',b.handle,'display_name',b.display_name,
      'avatar',jsonb_build_object('url',b.avatar_path,'sha256',b.avatar_sha256),'device_id',d.device_id,
      'device_generation',b.device_generation,'device_published',d.published_at is not null,'state',b.state,
      'groups_enabled',b.groups_enabled,'retrieval_enabled',b.retrieval_enabled,
      'guest_enabled',b.guest_enabled,'direct_profile',b.direct_profile,
      'transport_mode',api.transport_mode,'bot_id',api.bot_id,
      'issuer',b.issuer,'mas_user',b.mas_user,'session_state',b.session_state,'session_id',b.session_id,
      'session_expires_at',b.session_expires_at,'session_operation_id',b.session_operation_id,
      'session_begun_at',b.session_begun_at,'session_fence',b.session_fence,
      'devices',(select coalesce(jsonb_agg(jsonb_build_object('generation',old.generation,'device_id',old.device_id,
        'ed25519',old.ed25519,'curve25519',old.curve25519,'published_at',old.published_at,'retired_at',old.retired_at)
        order by old.generation),'[]'::jsonb) from atum_private.app_bot_devices old
        where old.app_id=b.app_id and old.published_at is not null)
    ) order by b.slug),'[]'::jsonb)
    from atum_private.app_bots b join atum_private.app_bot_devices d
      on d.app_id=b.app_id and d.generation=b.device_generation
    left join atum_private.bot_api_apps api on api.app_id=b.app_id
  ));
end $$;

create function atum_private.bot_api_app(p_app uuid) returns atum_private.bot_api_apps
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare a atum_private.bot_api_apps;begin
 select * into a from atum_private.bot_api_apps where app_id=p_app for update;if not found then raise exception 'bot_api_unknown_app' using errcode='22023';end if;return a;end $$;
create function atum_private.bot_api_audit(p_app uuid,p_action text,p_delivery uuid default null,p_reason text default null,p_detail jsonb default '{}'::jsonb) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ begin
 insert into atum_private.bot_api_operator_audit(app_id,action,delivery_id,reason,detail) values(p_app,p_action,p_delivery,p_reason,coalesce(p_detail,'{}'::jsonb));end $$;
create function atum_private.bot_api_random_text(p_bytes integer) returns text
language sql volatile security definer set search_path=pg_catalog,pg_temp as $$select translate(rtrim(encode(extensions.gen_random_bytes(p_bytes),'base64'),'='),'+/','-_')$$;
create function atum_private.bot_api_constant_time_equal(p_left bytea,p_right bytea) returns boolean
language plpgsql immutable security definer set search_path=pg_catalog,pg_temp as $$ declare v_diff integer:=0;i integer;begin
 if octet_length(p_left)<>octet_length(p_right) then return false;end if;
 for i in 0..octet_length(p_left)-1 loop v_diff:=v_diff|(get_byte(p_left,i)#get_byte(p_right,i));end loop;
 return v_diff=0;end $$;
create function atum_private.bot_api_next_message_id(p_app uuid,p_chat_id bigint) returns bigint
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare v bigint;begin
 if p_chat_id is null or p_chat_id=0 or abs(p_chat_id)>4503599627370495 then raise exception 'bot_api_invalid' using errcode='22023';end if;
 insert into atum_private.bot_api_chat_sequences(app_id,chat_id) values(p_app,p_chat_id) on conflict do nothing;
 select next_message_id into v from atum_private.bot_api_chat_sequences where app_id=p_app and chat_id=p_chat_id for update;
 if v>9007199254740991 then raise exception 'bot_api_id_exhausted' using errcode='22023';end if;
 update atum_private.bot_api_chat_sequences set next_message_id=v+1 where app_id=p_app and chat_id=p_chat_id;return v;end $$;

create function atum.bot_api_app_register(p_app uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare a atum_private.bot_api_apps;begin
 if not exists(select 1 from atum.apps x join atum_private.app_bots b on b.app_id=x.id where x.id=p_app and x.status='active') then raise exception 'bot_api_unknown_app' using errcode='22023';end if;
 insert into atum_private.bot_api_apps(app_id,bot_id) values(p_app,p_app) on conflict(app_id) do nothing returning * into a;
 if not found then select * into a from atum_private.bot_api_apps where app_id=p_app;end if;
 return jsonb_build_object('app_id',a.app_id,'bot_id',a.bot_id,'mode',a.transport_mode);end $$;
create function atum.bot_api_operator_set_mode(p_app uuid,p_mode text,p_reason text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare a atum_private.bot_api_apps;old_mode text;begin
 a:=atum_private.bot_api_app(p_app);old_mode:=a.transport_mode;
 if p_mode not in('legacy_turn','bot_api') or coalesce(octet_length(p_reason),0) not between 1 and 256 then raise exception 'bot_api_invalid' using errcode='22023';end if;
 update atum_private.bot_api_apps set transport_mode=p_mode,updated_at=clock_timestamp() where app_id=p_app returning * into a;
 perform atum_private.bot_api_audit(p_app,'mode_set',null,p_reason,jsonb_build_object('from',old_mode,'to',p_mode));
 return jsonb_build_object('app_id',a.app_id,'bot_id',a.bot_id,'mode',a.transport_mode);end $$;
create function atum.bot_api_token_put(p_app uuid,p_key_id text,p_digest text,p_expires_at timestamptz default null,p_predecessor_key_id text default null,p_revoke_predecessor_at timestamptz default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare a atum_private.bot_api_apps;t atum_private.bot_api_tokens;v_action text;begin
 a:=atum_private.bot_api_app(p_app);
 if p_key_id!~'^[A-Za-z0-9]{12}$' or p_digest!~'^[a-f0-9]{64}$' or (p_expires_at is not null and p_expires_at<=clock_timestamp())
  or (p_predecessor_key_id is null and p_revoke_predecessor_at is not null)
  or (p_predecessor_key_id is not null and (p_predecessor_key_id!~'^[A-Za-z0-9]{12}$' or p_predecessor_key_id=p_key_id
    or (p_revoke_predecessor_at is not null and (p_revoke_predecessor_at<clock_timestamp() or p_revoke_predecessor_at>clock_timestamp()+interval '24 hours')))) then raise exception 'bot_api_invalid' using errcode='22023';end if;
 v_action:=case when p_predecessor_key_id is null then 'token_issue' else 'token_rotate' end;
 if p_predecessor_key_id is not null then
  update atum_private.bot_api_tokens set revoke_after=p_revoke_predecessor_at,
   revoked_at=case when p_revoke_predecessor_at is null then clock_timestamp() else revoked_at end
   where app_id=p_app and key_id=p_predecessor_key_id and revoked_at is null
    and (expires_at is null or expires_at>clock_timestamp()) and (revoke_after is null or revoke_after>clock_timestamp());
  if not found then raise exception 'bot_api_not_found' using errcode='22023';end if;
 end if;
 insert into atum_private.bot_api_tokens(app_id,key_id,digest,prefix,expires_at) values(p_app,p_key_id,p_digest,'atum_'||p_key_id,p_expires_at) returning * into t;
 perform atum_private.bot_api_audit(p_app,v_action,null,null,jsonb_strip_nulls(jsonb_build_object('key_id',p_key_id,'predecessor_key_id',p_predecessor_key_id,'revoke_predecessor_at',p_revoke_predecessor_at)));
 return jsonb_build_object('app_id',p_app,'bot_id',a.bot_id,'key_id',t.key_id,'sha256_digest',t.digest,'prefix',t.prefix,'created_at',t.created_at,'expires_at',t.expires_at,'revoked_at',t.revoked_at,'last_used_at',t.last_used_at);end $$;
create function atum.bot_api_token_authenticate(p_key_id text,p_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare t atum_private.bot_api_tokens;a atum_private.bot_api_apps;begin
 if p_key_id!~'^[A-Za-z0-9]{12}$' or p_digest!~'^[a-f0-9]{64}$' then raise exception 'bot_api_unauthorized' using errcode='42501';end if;
 select * into t from atum_private.bot_api_tokens where key_id=p_key_id for update;
 if not found or not atum_private.bot_api_constant_time_equal(decode(t.digest,'hex'),decode(p_digest,'hex')) or t.revoked_at is not null or (t.expires_at is not null and t.expires_at<=clock_timestamp())
  or (t.revoke_after is not null and t.revoke_after<=clock_timestamp()) then raise exception 'bot_api_unauthorized' using errcode='42501';end if;
 select * into a from atum_private.bot_api_apps where app_id=t.app_id;if a.access_revoked_at is not null then raise exception 'bot_api_unauthorized' using errcode='42501';end if;
 update atum_private.bot_api_tokens set last_used_at=clock_timestamp() where app_id=t.app_id and key_id=t.key_id;
 return jsonb_build_object('app_id',t.app_id,'bot_id',a.bot_id,'key_id',t.key_id,'access_epoch',a.access_epoch);end $$;
create function atum.bot_api_token_revoke(p_app uuid,p_key_id text) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare v boolean;begin
 perform atum_private.bot_api_app(p_app);update atum_private.bot_api_tokens set revoked_at=coalesce(revoked_at,clock_timestamp()) where app_id=p_app and key_id=p_key_id;
 v:=found;if v then perform atum_private.bot_api_audit(p_app,'token_revoke',null,null,jsonb_build_object('key_id',p_key_id));end if;return v;end $$;
create function atum.bot_api_pairwise_id(p_app uuid,p_kind text,p_principal_ref text) returns bigint
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare a atum_private.bot_api_apps;raw bytea;v bigint;i integer;begin
 if p_kind not in('person','bot','group') or octet_length(p_principal_ref) not between 1 and 1024 then raise exception 'bot_api_invalid' using errcode='22023';end if;
 a:=atum_private.bot_api_app(p_app);if p_kind='bot' and p_principal_ref<>('bot:'||a.bot_id::text) then raise exception 'bot_api_invalid' using errcode='22023';end if;
 select numeric_id into v from atum_private.bot_api_pairwise_ids where app_id=p_app and kind=p_kind and principal_ref=p_principal_ref;if found then return v;end if;
 for i in 1..64 loop raw:=extensions.gen_random_bytes(7);
  v:=((get_byte(raw,0)::bigint&15)<<48)|(get_byte(raw,1)::bigint<<40)|(get_byte(raw,2)::bigint<<32)|(get_byte(raw,3)::bigint<<24)|(get_byte(raw,4)::bigint<<16)|(get_byte(raw,5)::bigint<<8)|get_byte(raw,6)::bigint;
  if v=0 then continue;end if;if p_kind='group' then v:=-v;end if;
  begin insert into atum_private.bot_api_pairwise_ids(app_id,kind,principal_ref,numeric_id) values(p_app,p_kind,p_principal_ref,v);return v;
  exception when unique_violation then select numeric_id into v from atum_private.bot_api_pairwise_ids where app_id=p_app and kind=p_kind and principal_ref=p_principal_ref;if found then return v;end if;end;
 end loop;raise exception 'bot_api_id_exhausted' using errcode='22023';end $$;

create function atum.bot_api_ingress_admit(p_app uuid,p_source_transport text,p_room_ref text,p_event_ref text,p_source_kind text,p_admitted_room_ref text,p_draft jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.bot_api_apps;r atum_private.bot_api_admissions;u bigint;chat bigint;msg_id bigint;ts bigint;kind text;body text;display_name text;
 update_body jsonb;message_body jsonb;reply_message jsonb;photo jsonb;photo_item jsonb;public_photo jsonb:='[]'::jsonb;
 file_id text;file_unique_id text;file_path text;mime text;ext text;width integer;height integer;byte_size integer;object_ref text;sha text;
 pixels bigint;previous_pixels bigint:=0;i integer;j integer;
begin
 if p_source_transport<>'client_sync' or p_source_kind not in('message','start') or coalesce(octet_length(p_room_ref),0) not between 1 and 255
  or coalesce(octet_length(p_event_ref),0) not between 1 and 255 or coalesce(octet_length(p_admitted_room_ref),0) not between 1 and 255 then raise exception 'bot_api_invalid' using errcode='22023';end if;
 select * into r from atum_private.bot_api_admissions where app_id=p_app and room_ref=p_room_ref and event_ref=p_event_ref and source_kind=p_source_kind;
 if found then select * into a from atum_private.bot_api_apps where app_id=p_app;return jsonb_build_object('admission_id',r.id,'app_id',p_app,'bot_id',a.bot_id,'mode',r.mode,'update',r.public_update,'duplicate',true);end if;
 a:=atum_private.bot_api_app(p_app);if a.access_revoked_at is not null then raise exception 'bot_api_access_revoked' using errcode='42501';end if;
 select * into r from atum_private.bot_api_admissions where app_id=p_app and room_ref=p_room_ref and event_ref=p_event_ref and source_kind=p_source_kind;
 if found then return jsonb_build_object('admission_id',r.id,'app_id',p_app,'bot_id',a.bot_id,'mode',r.mode,'update',r.public_update,'duplicate',true);end if;
 if a.transport_mode='legacy_turn' then
  insert into atum_private.bot_api_admissions(app_id,source_transport,room_ref,event_ref,source_kind,mode,admitted_room_ref,access_epoch)
  values(p_app,p_source_transport,p_room_ref,p_event_ref,p_source_kind,a.transport_mode,p_admitted_room_ref,a.access_epoch) returning * into r;
  return jsonb_build_object('admission_id',r.id,'app_id',p_app,'bot_id',a.bot_id,'mode',r.mode,'update',null,'duplicate',false);
 end if;
 if jsonb_typeof(p_draft)<>'object' or coalesce(octet_length(p_draft->>'sender_principal_ref'),0) not between 1 and 1024
  or coalesce(p_draft->>'timestamp','')!~'^[0-9]{1,16}$' or (p_draft->>'timestamp')::numeric>9007199254740991
  or p_draft->>'kind' not in('text','photo','start') then raise exception 'bot_api_invalid' using errcode='22023';end if;
 if (p_source_kind='start')<>(p_draft->>'kind'='start') then raise exception 'bot_api_invalid' using errcode='22023';end if;
 if p_draft?'display_name' and jsonb_typeof(p_draft->'display_name')<>'string' then raise exception 'bot_api_invalid' using errcode='22023';end if;
 display_name:=btrim(regexp_replace(coalesce(p_draft->>'display_name',''),'[[:cntrl:]]','','g'));
 if char_length(display_name)>64 then raise exception 'bot_api_invalid' using errcode='22023';end if;
 display_name:=coalesce(nullif(display_name,''),'Atum user');
 ts:=(p_draft->>'timestamp')::bigint;kind:=p_draft->>'kind';chat:=atum.bot_api_pairwise_id(p_app,'person',p_draft->>'sender_principal_ref');
 msg_id:=atum_private.bot_api_next_message_id(p_app,chat);u:=a.next_update_id;
 if u>9007199254740991 then raise exception 'bot_api_id_exhausted' using errcode='22023';end if;
 update atum_private.bot_api_apps set next_update_id=u+1,updated_at=clock_timestamp() where app_id=p_app;
 message_body:=jsonb_build_object('message_id',msg_id,'date',ts,'chat',jsonb_build_object('id',chat,'type','private','first_name',display_name),'from',jsonb_build_object('id',chat,'is_bot',false,'first_name',display_name));
 if kind in('text','start') then
  body:=case when kind='start' then coalesce(nullif(p_draft->>'text',''),'/start') else p_draft->>'text' end;
  if coalesce(char_length(body),0) not between 1 and 4096 then raise exception 'bot_api_invalid' using errcode='22023';end if;
  message_body:=message_body||jsonb_build_object('text',body);
 else
  photo:=p_draft->'photo';
  if jsonb_typeof(photo)<>'array' or jsonb_array_length(photo) not between 1 and 4 then raise exception 'bot_api_invalid' using errcode='22023';end if;
  for j in 0..jsonb_array_length(photo)-1 loop
   photo_item:=photo->j;mime:=photo_item->>'mime';object_ref:=photo_item->>'object_ref';sha:=photo_item->>'sha256';
   if jsonb_typeof(photo_item)<>'object' or (photo_item-array['object_ref','sha256','mime','width','height','size'])<>'{}'::jsonb
    or mime not in('image/jpeg','image/png','image/webp') or object_ref!~('^bot-api-ingress/'||p_app::text||'/[A-Za-z0-9_.-]{16,192}$') or sha!~'^[a-f0-9]{64}$'
    or coalesce(photo_item->>'size','')!~'^[0-9]+$' or coalesce(photo_item->>'width','')!~'^[0-9]+$' or coalesce(photo_item->>'height','')!~'^[0-9]+$' then raise exception 'bot_api_invalid' using errcode='22023';end if;
   begin byte_size:=(photo_item->>'size')::integer;width:=(photo_item->>'width')::integer;height:=(photo_item->>'height')::integer;
   exception when numeric_value_out_of_range then raise exception 'bot_api_invalid' using errcode='22023';end;
   pixels:=width::bigint*height::bigint;
   if byte_size not between 1 and 10485760 or width not between 1 and 65535 or height not between 1 and 65535 or pixels>40000000 or pixels<previous_pixels then raise exception 'bot_api_invalid' using errcode='22023';end if;
   previous_pixels:=pixels;ext:=case mime when 'image/jpeg' then 'jpg' when 'image/png' then 'png' else 'webp' end;
   for i in 1..64 loop
    file_id:='file_'||atum_private.bot_api_random_text(18);file_unique_id:='fu_'||atum_private.bot_api_random_text(18);
    file_path:='media/'||p_app::text||'/'||chat::text||'/'||atum_private.bot_api_random_text(24)||'.'||ext;
    begin insert into atum_private.bot_api_media(app_id,chat_id,file_id,file_unique_id,file_path,object_ref,sha256,mime,byte_size,width,height,access_epoch,expires_at)
     values(p_app,chat,file_id,file_unique_id,file_path,object_ref,sha,mime,byte_size,width,height,a.access_epoch,clock_timestamp()+interval '24 hours');exit;
    exception when unique_violation then if i=64 then raise exception 'bot_api_id_exhausted' using errcode='22023';end if;end;
   end loop;
   public_photo:=public_photo||jsonb_build_array(jsonb_build_object('file_id',file_id,'file_unique_id',file_unique_id,'width',width,'height',height,'file_size',byte_size));
  end loop;
  message_body:=message_body||jsonb_build_object('photo',public_photo);
  if p_draft?'caption' then if coalesce(char_length(p_draft->>'caption'),0) not between 1 and 1024 then raise exception 'bot_api_invalid' using errcode='22023';end if;message_body:=message_body||jsonb_build_object('caption',p_draft->>'caption');end if;
 end if;
 if p_draft?'reply_source_event_ref' then
  select (x.public_update->'message')-'reply_to_message' into reply_message from atum_private.bot_api_admissions x
  where x.app_id=p_app and x.admitted_room_ref=p_admitted_room_ref and x.event_ref=p_draft->>'reply_source_event_ref' and x.chat_id=chat and x.public_update is not null order by x.admitted_at desc limit 1;
  if reply_message is not null then message_body:=message_body||jsonb_build_object('reply_to_message',reply_message);end if;
 end if;
 update_body:=jsonb_build_object('update_id',u,'message',message_body);body:=update_body::text;
 insert into atum_private.bot_api_admissions(app_id,source_transport,room_ref,event_ref,source_kind,mode,admitted_room_ref,chat_id,update_id,public_update,access_epoch)
 values(p_app,p_source_transport,p_room_ref,p_event_ref,p_source_kind,a.transport_mode,p_admitted_room_ref,chat,u,update_body,a.access_epoch) returning * into r;
 insert into atum_private.bot_api_deliveries(admission_id,app_id,chat_id,update_id,config_epoch,exact_body,exact_body_sha256)
 values(r.id,p_app,chat,u,a.config_epoch,body,encode(extensions.digest(convert_to(body,'UTF8'),'sha256'),'hex'));
 return jsonb_build_object('admission_id',r.id,'app_id',p_app,'bot_id',a.bot_id,'mode',r.mode,'update',r.public_update,'duplicate',false);end $$;

create function atum.bot_api_webhook_info(p_app uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare a atum_private.bot_api_apps;w atum_private.bot_api_webhooks;info jsonb;begin
 a:=atum_private.bot_api_app(p_app);select * into w from atum_private.bot_api_webhooks where app_id=p_app;
 info:=jsonb_build_object('url',coalesce(w.url,''),'has_custom_certificate',false,
  'pending_update_count',(select least(10000,count(*)) from atum_private.bot_api_deliveries where app_id=p_app and state in('pending','retry','leased','paused')),
  'allowed_updates',array['message']::text[],'max_connections',coalesce(w.max_connections,8));
 if w.last_error_at is not null then info:=info||jsonb_build_object('last_error_date',floor(extract(epoch from w.last_error_at))::bigint);end if;
 if w.last_error is not null then info:=info||jsonb_build_object('last_error_message',w.last_error);end if;
 return jsonb_build_object('config_epoch',a.config_epoch,'info',info);end $$;

create function atum.bot_api_webhook_set(p_app uuid,p_expected_epoch bigint,p_url text,p_secret_token text,p_allowed_updates text[],p_drop_pending boolean default false,p_max_connections integer default 8) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare a atum_private.bot_api_apps;dropped bigint:=0;resumed boolean:=false;new_epoch bigint;begin
 a:=atum_private.bot_api_app(p_app);if a.config_epoch<>p_expected_epoch then raise exception 'bot_api_stale_epoch' using errcode='PT409';end if;
 if (p_url is null)<>(p_secret_token is null) or p_allowed_updates is distinct from array['message']::text[] or p_max_connections is null
  or p_max_connections not between 1 and 8 or p_drop_pending is null then raise exception 'bot_api_invalid' using errcode='22023';end if;
 if p_url is not null and (p_url!~'^https://[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?(?:/[^#]*)?$'
   or p_secret_token!~'^[A-Za-z0-9_-]+$' or char_length(p_secret_token) not between 1 and 256) then raise exception 'bot_api_invalid' using errcode='22023';end if;
 resumed:=exists(select 1 from atum_private.bot_api_webhooks where app_id=p_app and paused_at is not null);new_epoch:=a.config_epoch+1;
 if p_drop_pending then
  update atum_private.bot_api_deliveries set state='dead_letter',terminal_reason='dropped_by_config',terminal_at=clock_timestamp(),lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp() where app_id=p_app and state in('pending','retry','leased','paused');get diagnostics dropped=row_count;
  if dropped>0 then perform atum_private.bot_api_audit(p_app,'drop_pending',null,'dropped_by_config',jsonb_build_object('count',dropped));end if;
 else update atum_private.bot_api_deliveries set state='retry',config_epoch=new_epoch,next_attempt_at=clock_timestamp(),failure_started_at=null,lease_owner=null,lease_expires_at=null,terminal_reason=null,terminal_at=null,updated_at=clock_timestamp() where app_id=p_app and state in('pending','retry','leased','paused');end if;
 insert into atum_private.bot_api_webhooks(app_id,url,secret_token,allowed_updates,max_connections,paused_at,pause_reason)
 values(p_app,p_url,p_secret_token,p_allowed_updates,p_max_connections,null,null)
 on conflict(app_id) do update set url=excluded.url,secret_token=excluded.secret_token,allowed_updates=excluded.allowed_updates,max_connections=excluded.max_connections,paused_at=null,pause_reason=null,updated_at=clock_timestamp();
 update atum_private.bot_api_apps set config_epoch=new_epoch,updated_at=clock_timestamp() where app_id=p_app;
 return jsonb_build_object('config_epoch',new_epoch,'dropped',dropped,'resumed',resumed);end $$;

create function atum.bot_api_webhook_claim(p_app uuid,p_lease_owner text,p_limit integer default 8) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare a atum_private.bot_api_apps;w atum_private.bot_api_webhooks;r atum_private.bot_api_deliveries;items jsonb:='[]';effective_limit integer;begin
 a:=atum_private.bot_api_app(p_app);if coalesce(octet_length(p_lease_owner),0) not between 1 and 128 or p_limit not between 1 and 8 then raise exception 'bot_api_invalid' using errcode='22023';end if;
 select * into w from atum_private.bot_api_webhooks where app_id=p_app;if not found or w.url is null or w.paused_at is not null then return items;end if;effective_limit:=least(p_limit,w.max_connections);
 update atum_private.bot_api_deliveries set state='retry',lease_owner=null,lease_expires_at=null,next_attempt_at=clock_timestamp(),updated_at=clock_timestamp() where app_id=p_app and state='leased' and lease_expires_at<=clock_timestamp();
 for r in select d.* from atum_private.bot_api_deliveries d where d.app_id=p_app and d.state in('pending','retry') and d.next_attempt_at<=clock_timestamp()
  and not exists(select 1 from atum_private.bot_api_deliveries h where h.app_id=d.app_id and h.chat_id=d.chat_id and h.update_id<d.update_id and h.state in('pending','retry','leased','paused'))
  order by d.update_id for update skip locked limit effective_limit loop
  update atum_private.bot_api_deliveries set state='leased',attempt=attempt+1,failure_started_at=coalesce(failure_started_at,clock_timestamp()),lease_owner=p_lease_owner,lease_fence=lease_fence+1,lease_expires_at=clock_timestamp()+interval '30 seconds',updated_at=clock_timestamp() where delivery_id=r.delivery_id returning * into r;
  items:=items||jsonb_build_array(jsonb_build_object('delivery_id',r.delivery_id,'app_id',r.app_id,'bot_id',a.bot_id,'chat_id',r.chat_id,'update_id',r.update_id,'config_epoch',r.config_epoch,'lease_owner',r.lease_owner,'lease_fence',r.lease_fence,'lease_expires_at',r.lease_expires_at,'attempt',r.attempt,'endpoint',w.url,'secret_token',w.secret_token,'exact_body',r.exact_body,'exact_body_sha256',r.exact_body_sha256));
 end loop;return items;end $$;

create function atum.bot_api_webhook_complete(p_app uuid,p_delivery uuid,p_lease_owner text,p_lease_fence bigint,p_config_epoch bigint,p_outcome text,p_retry_at timestamptz default null,p_reason text default null,p_http_status integer default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare d atum_private.bot_api_deliveries;effective text;elapsed interval;base_seconds numeric;cap_seconds numeric;next_at timestamptz;now_at timestamptz:=clock_timestamp();begin
 select * into d from atum_private.bot_api_deliveries where app_id=p_app and delivery_id=p_delivery for update;
 if not found or d.state<>'leased' or d.lease_owner<>p_lease_owner or d.lease_fence<>p_lease_fence or d.lease_expires_at<=now_at or d.config_epoch<>p_config_epoch then raise exception 'bot_api_lease_lost' using errcode='PT409';end if;
 if p_outcome not in('accepted','retry','paused','dead_letter','terminal_not_received','quarantined') or (p_http_status is not null and p_http_status not between 100 and 599) then raise exception 'bot_api_invalid' using errcode='22023';end if;
 elapsed:=now_at-d.failure_started_at;
 if p_outcome='quarantined' then effective:='quarantined';
 elsif p_outcome='accepted' then if p_http_status is not null and p_http_status not between 200 and 299 then raise exception 'bot_api_invalid' using errcode='22023';end if;effective:='accepted';
 elsif p_http_status between 200 and 299 then raise exception 'bot_api_invalid' using errcode='22023';
 elsif p_http_status in(401,403,404,405,410) or p_http_status between 300 and 399 then effective:='paused';
 elsif p_http_status in(400,413,415,422) and d.attempt>=5 and elapsed>=interval '10 minutes' then effective:='dead_letter';
 elsif elapsed>=interval '2 hours' then effective:='terminal_not_received';else effective:='retry';end if;
 if effective='retry' then
  base_seconds:=case when d.attempt<=1 then 1 when d.attempt=2 then 5 when d.attempt=3 then 30 when d.attempt=4 then 120 else 600 end;
  cap_seconds:=case when elapsed<interval '2 hours' then 600 else 1800 end;
  if p_retry_at is not null then next_at:=greatest(now_at,least(p_retry_at,now_at+make_interval(secs=>cap_seconds::double precision)));
  else next_at:=now_at+make_interval(secs=>least(cap_seconds,base_seconds*(0.8+random()*0.4))::double precision);end if;
 end if;
 update atum_private.bot_api_deliveries set state=effective,next_attempt_at=coalesce(next_at,next_attempt_at),terminal_reason=p_reason,
  terminal_at=case when effective in('accepted','dead_letter','terminal_not_received','quarantined') then now_at end,
  lease_owner=null,lease_expires_at=null,updated_at=now_at where delivery_id=p_delivery;
 if effective='accepted' then
  update atum_private.bot_api_webhooks set paused_at=null,pause_reason=null,last_error_at=null,last_error=null,last_2xx_at=now_at,updated_at=now_at where app_id=p_app;
  update atum_private.bot_api_deliveries set state='retry',next_attempt_at=now_at,failure_started_at=null,terminal_reason=null,terminal_at=null,updated_at=now_at where app_id=p_app and delivery_id<>p_delivery and state in('retry','paused');
 elsif effective='paused' then update atum_private.bot_api_webhooks set paused_at=coalesce(paused_at,now_at),pause_reason=coalesce(p_reason,'http_'||p_http_status::text),last_error_at=now_at,last_error=p_reason,updated_at=now_at where app_id=p_app;
 elsif p_reason is not null then update atum_private.bot_api_webhooks set last_error_at=now_at,last_error=p_reason,updated_at=now_at where app_id=p_app;end if;
 return jsonb_build_object('state',effective,'update_id',d.update_id);end $$;

create function atum.bot_api_chat_resolve(p_app uuid,p_chat_id bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare a atum_private.bot_api_apps;b atum_private.app_bots;d atum_private.app_bot_devices;room text;begin
 a:=atum_private.bot_api_app(p_app);if a.access_revoked_at is not null then raise exception 'bot_api_access_revoked' using errcode='42501';end if;
 if p_chat_id<=0 or p_chat_id>4503599627370495 or not exists(select 1 from atum_private.bot_api_pairwise_ids where app_id=p_app and kind='person' and numeric_id=p_chat_id) then raise exception 'bot_api_not_found' using errcode='22023';end if;
 select admitted_room_ref into room from atum_private.bot_api_admissions where app_id=p_app and chat_id=p_chat_id and mode='bot_api' order by admitted_at desc limit 1;
 if room is null then raise exception 'bot_api_not_found' using errcode='22023';end if;
 select * into b from atum_private.app_bots where app_id=p_app;
 select * into d from atum_private.app_bot_devices where app_id=p_app and generation=b.device_generation;
 if not found or d.published_at is null or d.retired_at is not null or b.state not in('active','acceptance') then raise exception 'bot_api_not_reservable' using errcode='PT503';end if;
 return jsonb_build_object('app_id',p_app,'bot_id',a.bot_id,'chat_id',p_chat_id,'room_ref',room,'device_generation',b.device_generation);end $$;

create function atum.bot_api_outbound_idempotency_lookup(p_app uuid,p_idempotency_key text,p_request_sha256 text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare r atum_private.bot_api_outbound;begin
 perform atum_private.bot_api_app(p_app);
 if p_idempotency_key!~'^[A-Za-z0-9:_-]{1,128}$' or p_request_sha256!~'^[a-f0-9]{64}$' then raise exception 'bot_api_invalid' using errcode='22023';end if;
 select * into r from atum_private.bot_api_outbound where app_id=p_app and idempotency_key=p_idempotency_key;
 if not found then return null;end if;
 if r.request_sha256<>p_request_sha256 then raise exception 'bot_api_idempotency_conflict' using errcode='PT409';end if;
 return jsonb_strip_nulls(jsonb_build_object('outbound_id',r.id,'bot_id',r.bot_id,'message',r.message,'state',r.state,'duplicate',true,'matrix_txn_id',r.matrix_txn_id));end $$;

create function atum.bot_api_outbound_reserve(p_app uuid,p_bot_id uuid,p_chat_id bigint,p_room_ref text,p_method text,p_request jsonb,p_request_sha256 text,p_idempotency_key text,p_device_generation integer) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.bot_api_apps;r atum_private.bot_api_outbound;m bigint;bot_public bigint;bot_name text;msg jsonb;
 photo jsonb;photo_item jsonb;public_photo jsonb:='[]'::jsonb;file_id text;file_unique_id text;file_path text;object_ref text;
 sha text;mime text;ext text;width integer;height integer;byte_size integer;pixels bigint;previous_pixels bigint:=0;i integer;j integer;
 duplicate boolean:=false;
begin
 a:=atum_private.bot_api_app(p_app);if a.access_revoked_at is not null then raise exception 'bot_api_access_revoked' using errcode='42501';end if;
 if p_bot_id<>a.bot_id or coalesce(octet_length(p_room_ref),0) not between 1 and 255 or p_method not in('sendMessage','sendPhoto','sendChatAction') or jsonb_typeof(p_request)<>'object'
  or p_request_sha256!~'^[a-f0-9]{64}$' or (p_idempotency_key is not null and p_idempotency_key!~'^[A-Za-z0-9:_-]{1,128}$') or p_device_generation<=0
  or p_chat_id=0 or abs(p_chat_id)>4503599627370495 then raise exception 'bot_api_invalid' using errcode='22023';end if;
 if p_idempotency_key is not null then select * into r from atum_private.bot_api_outbound where app_id=p_app and idempotency_key=p_idempotency_key;
  if found then if r.request_sha256<>p_request_sha256 then raise exception 'bot_api_idempotency_conflict' using errcode='PT409';end if;
   return jsonb_strip_nulls(jsonb_build_object('outbound_id',r.id,'bot_id',r.bot_id,'message',r.message,'state',r.state,'duplicate',true,'matrix_txn_id',r.matrix_txn_id));end if;end if;
 if p_method='sendChatAction' then
  if p_request->>'action'<>'typing' or (p_request-array['chat_id','action'])<>'{}'::jsonb then raise exception 'bot_api_invalid' using errcode='22023';end if;
  perform 1 from atum_private.bot_api_chat_sequences where app_id=p_app and chat_id=p_chat_id for update;
  update atum_private.bot_api_outbound set state='failed',lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp()
   where app_id=p_app and chat_id=p_chat_id and method='sendChatAction' and state in('reserved','leased','unknown')
    and created_at<=clock_timestamp()-interval '10 seconds';
  select * into r from atum_private.bot_api_outbound where app_id=p_app and chat_id=p_chat_id and method='sendChatAction'
   and state in('reserved','leased','unknown') and created_at>clock_timestamp()-interval '10 seconds' order by created_at,id limit 1;
  if found then return jsonb_strip_nulls(jsonb_build_object('outbound_id',r.id,'bot_id',r.bot_id,'message',r.message,'state',r.state,'duplicate',true,'matrix_txn_id',r.matrix_txn_id));end if;
 end if;
 if p_method<>'sendChatAction' then
  m:=atum_private.bot_api_next_message_id(p_app,p_chat_id);bot_public:=atum.bot_api_pairwise_id(p_app,'bot','bot:'||a.bot_id::text);
  select display_name into bot_name from atum_private.app_bots where app_id=p_app;
  msg:=jsonb_build_object('message_id',m,'date',floor(extract(epoch from clock_timestamp()))::bigint,
   'chat',jsonb_build_object('id',p_chat_id,'type','private','first_name','Atum user'),
   'from',jsonb_build_object('id',bot_public,'is_bot',true,'first_name',bot_name));
  if p_method='sendMessage' then
   if coalesce(char_length(p_request->>'text'),0) not between 1 and 4096 then raise exception 'bot_api_invalid' using errcode='22023';end if;msg:=msg||jsonb_build_object('text',p_request->>'text');
  else
   photo:=p_request->'photo_sizes';if jsonb_typeof(photo)<>'array' or jsonb_array_length(photo) not between 1 and 4 then raise exception 'bot_api_invalid' using errcode='22023';end if;
   for j in 0..jsonb_array_length(photo)-1 loop
    photo_item:=photo->j;object_ref:=photo_item->>'object_ref';sha:=photo_item->>'sha256';mime:=photo_item->>'mime';
    if jsonb_typeof(photo_item)<>'object' or (photo_item-array['object_ref','sha256','mime','width','height','size'])<>'{}'::jsonb
     or coalesce(octet_length(object_ref),0) not between 1 and 1024 or sha!~'^[a-f0-9]{64}$' or mime not in('image/jpeg','image/png','image/webp')
     or coalesce(photo_item->>'size','')!~'^[0-9]+$' or coalesce(photo_item->>'width','')!~'^[0-9]+$' or coalesce(photo_item->>'height','')!~'^[0-9]+$' then raise exception 'bot_api_invalid' using errcode='22023';end if;
    begin byte_size:=(photo_item->>'size')::integer;width:=(photo_item->>'width')::integer;height:=(photo_item->>'height')::integer;
    exception when numeric_value_out_of_range then raise exception 'bot_api_invalid' using errcode='22023';end;
    pixels:=width::bigint*height::bigint;
    if byte_size not between 1 and 10485760 or width not between 1 and 65535 or height not between 1 and 65535 or pixels>40000000 or pixels<previous_pixels then raise exception 'bot_api_invalid' using errcode='22023';end if;
    previous_pixels:=pixels;ext:=case mime when 'image/jpeg' then 'jpg' when 'image/png' then 'png' else 'webp' end;
    for i in 1..64 loop
     file_id:='file_'||atum_private.bot_api_random_text(18);file_unique_id:='fu_'||atum_private.bot_api_random_text(18);
     file_path:='media/'||p_app::text||'/'||p_chat_id::text||'/'||atum_private.bot_api_random_text(24)||'.'||ext;
     begin insert into atum_private.bot_api_media(app_id,chat_id,file_id,file_unique_id,file_path,object_ref,sha256,mime,byte_size,width,height,access_epoch,expires_at)
      values(p_app,p_chat_id,file_id,file_unique_id,file_path,object_ref,sha,mime,byte_size,width,height,a.access_epoch,clock_timestamp()+interval '1 hour');exit;
     exception when unique_violation then if i=64 then raise exception 'bot_api_id_exhausted' using errcode='22023';end if;end;
    end loop;
    public_photo:=public_photo||jsonb_build_array(jsonb_build_object('file_id',file_id,'file_unique_id',file_unique_id,'width',width,'height',height,'file_size',byte_size));
   end loop;
   msg:=msg||jsonb_build_object('photo',public_photo);if p_request?'caption' then if coalesce(char_length(p_request->>'caption'),0) not between 1 and 1024 then raise exception 'bot_api_invalid' using errcode='22023';end if;msg:=msg||jsonb_build_object('caption',p_request->>'caption');end if;
  end if;
 end if;
 insert into atum_private.bot_api_outbound(app_id,bot_id,chat_id,message_id,room_ref,method,request,message,request_sha256,idempotency_key,matrix_txn_id,device_generation)
 values(p_app,p_bot_id,p_chat_id,m,p_room_ref,p_method,p_request,msg,p_request_sha256,p_idempotency_key,'atum-bot-'||atum_private.bot_api_random_text(18),p_device_generation)
 on conflict(app_id,idempotency_key) do nothing returning * into r;
 if not found then select * into r from atum_private.bot_api_outbound where app_id=p_app and idempotency_key=p_idempotency_key;
  if r.request_sha256<>p_request_sha256 then raise exception 'bot_api_idempotency_conflict' using errcode='PT409';end if;duplicate:=true;end if;
 return jsonb_strip_nulls(jsonb_build_object('outbound_id',r.id,'bot_id',r.bot_id,'message',r.message,'state',r.state,'duplicate',duplicate,'matrix_txn_id',r.matrix_txn_id));end $$;

create function atum.bot_api_outbound_lease(p_app uuid,p_outbound uuid,p_owner text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare r atum_private.bot_api_outbound;begin
 if coalesce(octet_length(p_owner),0) not between 1 and 128 then raise exception 'bot_api_invalid' using errcode='22023';end if;
 select * into r from atum_private.bot_api_outbound where app_id=p_app and id=p_outbound for update;
 if not found or r.state not in('reserved','unknown') or r.next_attempt_at>clock_timestamp() or r.attempt>=8
  or (r.method='sendChatAction' and r.created_at<=clock_timestamp()-interval '10 seconds')
  or exists(select 1 from atum_private.bot_api_outbound h where h.app_id=r.app_id and h.chat_id=r.chat_id
   and h.method<>'sendChatAction' and h.state in('reserved','leased','unknown') and row(h.created_at,h.id)<row(r.created_at,r.id))
  then raise exception 'bot_api_not_reservable' using errcode='PT409';end if;
 update atum_private.bot_api_outbound set state='leased',attempt=attempt+1,lease_owner=p_owner,lease_fence=lease_fence+1,
  lease_expires_at=case when method='sendChatAction' then created_at+interval '10 seconds' else clock_timestamp()+interval '30 seconds' end,
  updated_at=clock_timestamp() where id=r.id returning * into r;
 return jsonb_strip_nulls(jsonb_build_object('outbound_id',r.id,'app_id',r.app_id,'bot_id',r.bot_id,'chat_id',r.chat_id,'admitted_room_ref',r.room_ref,'method',r.method,'request',r.request,'message',r.message,'matrix_transaction_id',r.matrix_txn_id,'device_generation',r.device_generation,'lease_owner',r.lease_owner,'lease_fence',r.lease_fence,'lease_expires_at',r.lease_expires_at));end $$;

create function atum.bot_api_outbound_claim(p_app uuid,p_owner text,p_limit integer default 25) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare r atum_private.bot_api_outbound;items jsonb:='[]'::jsonb;now_at timestamptz:=clock_timestamp();begin
 perform atum_private.bot_api_app(p_app);
 if coalesce(octet_length(p_owner),0) not between 1 and 128 or p_limit not between 1 and 100 then raise exception 'bot_api_invalid' using errcode='22023';end if;
 update atum_private.bot_api_outbound set state='failed',lease_owner=null,lease_expires_at=null,updated_at=now_at
  where app_id=p_app and method='sendChatAction' and state in('reserved','leased','unknown')
   and created_at<=now_at-interval '10 seconds';
 update atum_private.bot_api_outbound set state=case when method='sendChatAction' or attempt>=8 then 'failed' else 'unknown' end,
  next_attempt_at=case when attempt>=8 then next_attempt_at else now_at+case when attempt=1 then interval '1 second' when attempt=2 then interval '5 seconds'
   when attempt=3 then interval '30 seconds' when attempt=4 then interval '2 minutes' else interval '10 minutes' end end,
  lease_owner=null,lease_expires_at=null,updated_at=now_at
  where app_id=p_app and state='leased' and lease_expires_at<=now_at;
 for r in select d.* from atum_private.bot_api_outbound d where d.app_id=p_app and d.state in('reserved','unknown')
  and d.next_attempt_at<=now_at and d.attempt<8 and (d.method<>'sendChatAction' or d.created_at>now_at-interval '10 seconds')
  and not exists(select 1 from atum_private.bot_api_outbound h where h.app_id=d.app_id and h.chat_id=d.chat_id
   and h.method<>'sendChatAction' and h.state in('reserved','leased','unknown') and row(h.created_at,h.id)<row(d.created_at,d.id))
  order by d.created_at,d.id for update skip locked limit p_limit loop
  update atum_private.bot_api_outbound set state='leased',attempt=attempt+1,lease_owner=p_owner,lease_fence=lease_fence+1,
   lease_expires_at=case when method='sendChatAction' then created_at+interval '10 seconds' else now_at+interval '30 seconds' end,
   updated_at=now_at where id=r.id returning * into r;
  items:=items||jsonb_build_array(jsonb_strip_nulls(jsonb_build_object('outbound_id',r.id,'app_id',r.app_id,'bot_id',r.bot_id,'chat_id',r.chat_id,
   'admitted_room_ref',r.room_ref,'method',r.method,'request',r.request,'message',r.message,'matrix_transaction_id',r.matrix_txn_id,
   'device_generation',r.device_generation,'lease_owner',r.lease_owner,'lease_fence',r.lease_fence,'lease_expires_at',r.lease_expires_at)));
 end loop;return items;end $$;

create function atum.bot_api_outbound_publish(p_app uuid,p_bot_id uuid,p_outbound uuid,p_owner text,p_fence bigint,p_outcome text,p_matrix_event_ref text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare r atum_private.bot_api_outbound;effective text;next_at timestamptz;now_at timestamptz:=clock_timestamp();begin
 select * into r from atum_private.bot_api_outbound where app_id=p_app and bot_id=p_bot_id and id=p_outbound for update;
 if not found or r.state<>'leased' or r.lease_owner<>p_owner or r.lease_fence<>p_fence or r.lease_expires_at<=now_at then raise exception 'bot_api_lease_lost' using errcode='PT409';end if;
 if p_outcome not in('confirmed','unknown','failed','access_revoked') or (p_outcome='confirmed')<>(p_matrix_event_ref is not null) then raise exception 'bot_api_invalid' using errcode='22023';end if;
 effective:=case when r.method='sendChatAction' and p_outcome='unknown' then 'failed'
  when p_outcome='unknown' and r.attempt>=8 then 'failed' else p_outcome end;
 if effective='unknown' then next_at:=now_at+case when r.attempt=1 then interval '1 second' when r.attempt=2 then interval '5 seconds'
  when r.attempt=3 then interval '30 seconds' when r.attempt=4 then interval '2 minutes' else interval '10 minutes' end;end if;
 update atum_private.bot_api_outbound set state=effective,matrix_event_ref=p_matrix_event_ref,next_attempt_at=coalesce(next_at,next_attempt_at),
  lease_owner=null,lease_expires_at=null,updated_at=now_at where id=r.id;
 return jsonb_strip_nulls(jsonb_build_object('state',effective,'message_id',r.message_id));end $$;

create function atum.bot_api_media_fetch(p_app uuid,p_file_id text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare a atum_private.bot_api_apps;r atum_private.bot_api_media;v jsonb;begin
 select * into a from atum_private.bot_api_apps where app_id=p_app;select * into r from atum_private.bot_api_media where app_id=p_app and file_id=p_file_id;
 if not found or a.access_revoked_at is not null or r.revoked_at is not null or r.access_epoch<>a.access_epoch then raise exception 'bot_api_file_forbidden' using errcode='42501';end if;
 if r.expires_at<=clock_timestamp() then raise exception 'bot_api_file_expired' using errcode='22023';end if;
 v:=jsonb_build_object('app_id',r.app_id,'bot_id',a.bot_id,'chat_id',r.chat_id,'file_id',r.file_id,'file_unique_id',r.file_unique_id,'file_path',r.file_path,'file_size',r.byte_size,'object_ref',r.object_ref,'mime_type',r.mime,'expires_at',r.expires_at);
 if r.sha256 is not null then v:=v||jsonb_build_object('sha256',r.sha256);end if;return v;end $$;

create function atum.bot_api_media_resolve_path(p_file_path text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare a atum_private.bot_api_apps;r atum_private.bot_api_media;v jsonb;begin
 if p_file_path!~'^media/[A-Za-z0-9/_.-]+$' or char_length(p_file_path)-6 not between 1 and 384 then raise exception 'bot_api_file_forbidden' using errcode='42501';end if;
 select * into r from atum_private.bot_api_media where file_path=p_file_path;select * into a from atum_private.bot_api_apps where app_id=r.app_id;
 if not found or r.id is null or a.access_revoked_at is not null or r.revoked_at is not null or r.access_epoch<>a.access_epoch then raise exception 'bot_api_file_forbidden' using errcode='42501';end if;
 if r.expires_at<=clock_timestamp() then raise exception 'bot_api_file_expired' using errcode='22023';end if;
 v:=jsonb_build_object('app_id',r.app_id,'bot_id',a.bot_id,'chat_id',r.chat_id,'file_id',r.file_id,'file_unique_id',r.file_unique_id,'file_path',r.file_path,'file_size',r.byte_size,'object_ref',r.object_ref,'mime_type',r.mime,'expires_at',r.expires_at);
 if r.sha256 is not null then v:=v||jsonb_build_object('sha256',r.sha256);end if;return v;end $$;

create function atum.bot_api_ratelimit_check(p_app uuid,p_bucket text,p_subject text,p_cost integer default 1) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare capacity numeric;refill numeric;r atum_private.bot_api_rate_limits;bot_row atum_private.bot_api_rate_limits;
 second_row atum_private.bot_api_rate_limits;minute_row atum_private.bot_api_rate_limits;now_at timestamptz:=clock_timestamp();
 available numeric;bot_available numeric;second_available numeric;minute_available numeric;allowed boolean;retry integer:=0;remaining integer;
begin
 perform atum_private.bot_api_app(p_app);
 if p_bucket not in('token_api','chat_send','chat_action','webhook_config') or coalesce(octet_length(p_subject),0) not between 1 and 255 or p_cost<=0 then raise exception 'bot_api_invalid' using errcode='22023';end if;
 if p_bucket='chat_send' then
  if p_cost>1 then raise exception 'bot_api_invalid' using errcode='22023';end if;
  insert into atum_private.bot_api_rate_limits(app_id,bucket,subject,tokens,updated_at) values
   (p_app,'chat_send_bot','bot',30,now_at),(p_app,'chat_send_second',p_subject,1,now_at),(p_app,'chat_send_minute',p_subject,20,now_at) on conflict do nothing;
  select * into bot_row from atum_private.bot_api_rate_limits where app_id=p_app and bucket='chat_send_bot' and subject='bot' for update;
  select * into second_row from atum_private.bot_api_rate_limits where app_id=p_app and bucket='chat_send_second' and subject=p_subject for update;
  select * into minute_row from atum_private.bot_api_rate_limits where app_id=p_app and bucket='chat_send_minute' and subject=p_subject for update;
  bot_available:=least(30,bot_row.tokens+greatest(0,extract(epoch from now_at-bot_row.updated_at))*30);
  second_available:=least(1,second_row.tokens+greatest(0,extract(epoch from now_at-second_row.updated_at)));
  minute_available:=least(20,minute_row.tokens+greatest(0,extract(epoch from now_at-minute_row.updated_at))/3);
  allowed:=least(bot_available,second_available,minute_available)>=p_cost;
  if allowed then bot_available:=bot_available-p_cost;second_available:=second_available-p_cost;minute_available:=minute_available-p_cost;
  else retry:=greatest(ceil(greatest(0,p_cost-bot_available)/30),ceil(greatest(0,p_cost-second_available)),ceil(greatest(0,p_cost-minute_available)*3))::integer;end if;
  update atum_private.bot_api_rate_limits set tokens=bot_available,updated_at=now_at where app_id=p_app and bucket='chat_send_bot' and subject='bot';
  update atum_private.bot_api_rate_limits set tokens=second_available,updated_at=now_at where app_id=p_app and bucket='chat_send_second' and subject=p_subject;
  update atum_private.bot_api_rate_limits set tokens=minute_available,updated_at=now_at where app_id=p_app and bucket='chat_send_minute' and subject=p_subject;
  remaining:=floor(least(bot_available,second_available,minute_available))::integer;
 else
  select x.capacity,x.refill into capacity,refill from (values('token_api',60::numeric,60::numeric),('webhook_config',10::numeric,1::numeric/6),('chat_action',1::numeric,1::numeric/3)) x(bucket,capacity,refill) where x.bucket=p_bucket;
  if p_cost>capacity then raise exception 'bot_api_invalid' using errcode='22023';end if;
  insert into atum_private.bot_api_rate_limits(app_id,bucket,subject,tokens,updated_at) values(p_app,p_bucket,p_subject,capacity,now_at) on conflict do nothing;
  select * into r from atum_private.bot_api_rate_limits where app_id=p_app and bucket=p_bucket and subject=p_subject for update;
  available:=least(capacity,r.tokens+greatest(0,extract(epoch from now_at-r.updated_at))*refill);allowed:=available>=p_cost;
  if allowed then available:=available-p_cost;else retry:=ceil((p_cost-available)/refill)::integer;end if;
  update atum_private.bot_api_rate_limits set tokens=available,updated_at=now_at where app_id=p_app and bucket=p_bucket and subject=p_subject;remaining:=floor(available)::integer;
 end if;
 return jsonb_build_object('allowed',allowed,'retry_after',retry,'remaining',remaining);end $$;

create function atum.bot_api_failed_token_ratelimit_check(p_bucket text,p_subject text,p_cost integer default 1) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare capacity numeric;refill numeric;r atum_private.bot_api_failed_token_rate_limits;now_at timestamptz:=clock_timestamp();available numeric;allowed boolean;retry integer:=0;begin
 if p_bucket not in('failed_token_ip','failed_token_key') or coalesce(octet_length(p_subject),0) not between 1 and 255 or p_cost<=0 then raise exception 'bot_api_invalid' using errcode='22023';end if;
 select x.capacity,x.refill into capacity,refill from (values('failed_token_ip',20::numeric,1::numeric/60),('failed_token_key',10::numeric,1::numeric/60)) x(bucket,capacity,refill) where x.bucket=p_bucket;
 if p_cost>capacity then raise exception 'bot_api_invalid' using errcode='22023';end if;
 insert into atum_private.bot_api_failed_token_rate_limits(bucket,subject,tokens,updated_at) values(p_bucket,p_subject,capacity,now_at) on conflict do nothing;
 select * into r from atum_private.bot_api_failed_token_rate_limits where bucket=p_bucket and subject=p_subject for update;
 available:=least(capacity,r.tokens+greatest(0,extract(epoch from now_at-r.updated_at))*refill);allowed:=available>=p_cost;
 if allowed then available:=available-p_cost;else retry:=ceil((p_cost-available)/refill)::integer;end if;
 update atum_private.bot_api_failed_token_rate_limits set tokens=available,updated_at=now_at where bucket=p_bucket and subject=p_subject;
 return jsonb_build_object('allowed',allowed,'retry_after',retry,'remaining',floor(available)::integer);end $$;

create function atum.bot_api_operator_pause(p_app uuid,p_reason text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare a atum_private.bot_api_apps;begin
 a:=atum_private.bot_api_app(p_app);if coalesce(octet_length(p_reason),0) not between 1 and 256 then raise exception 'bot_api_invalid' using errcode='22023';end if;
 update atum_private.bot_api_apps set config_epoch=config_epoch+1,updated_at=clock_timestamp() where app_id=p_app returning * into a;
 update atum_private.bot_api_webhooks set paused_at=coalesce(paused_at,clock_timestamp()),pause_reason=p_reason,updated_at=clock_timestamp() where app_id=p_app;
 update atum_private.bot_api_deliveries set state='paused',config_epoch=a.config_epoch,lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp() where app_id=p_app and state in('pending','retry','leased','paused');
 perform atum_private.bot_api_audit(p_app,'endpoint_pause',null,p_reason);return jsonb_build_object('config_epoch',a.config_epoch,'state','paused');end $$;
create function atum.bot_api_operator_resume(p_app uuid,p_reason text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare a atum_private.bot_api_apps;begin
 a:=atum_private.bot_api_app(p_app);if coalesce(octet_length(p_reason),0) not between 1 and 256 then raise exception 'bot_api_invalid' using errcode='22023';end if;
 update atum_private.bot_api_apps set config_epoch=config_epoch+1,updated_at=clock_timestamp() where app_id=p_app returning * into a;
 update atum_private.bot_api_webhooks set paused_at=null,pause_reason=null,last_error_at=null,last_error=null,updated_at=clock_timestamp() where app_id=p_app;
 update atum_private.bot_api_deliveries set state='retry',config_epoch=a.config_epoch,next_attempt_at=clock_timestamp(),failure_started_at=null,lease_owner=null,lease_expires_at=null,terminal_reason=null,terminal_at=null,updated_at=clock_timestamp() where app_id=p_app and state in('pending','retry','leased','paused');
 perform atum_private.bot_api_audit(p_app,'endpoint_resume',null,p_reason);return jsonb_build_object('config_epoch',a.config_epoch,'state','active');end $$;
create function atum.bot_api_operator_drop(p_app uuid,p_delivery uuid,p_reason text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare d atum_private.bot_api_deliveries;begin
 perform atum_private.bot_api_app(p_app);if coalesce(octet_length(p_reason),0) not between 1 and 256 then raise exception 'bot_api_invalid' using errcode='22023';end if;
 select * into d from atum_private.bot_api_deliveries where app_id=p_app and delivery_id=p_delivery for update;if not found then raise exception 'bot_api_not_found' using errcode='22023';end if;
 update atum_private.bot_api_deliveries set state='dead_letter',terminal_reason=p_reason,terminal_at=clock_timestamp(),lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp() where delivery_id=p_delivery;
 update atum_private.bot_api_webhooks set paused_at=null,pause_reason=null,last_error_at=null,last_error=null,updated_at=clock_timestamp() where app_id=p_app;
 update atum_private.bot_api_deliveries set state='retry',next_attempt_at=clock_timestamp(),failure_started_at=null,terminal_reason=null,terminal_at=null,updated_at=clock_timestamp()
  where app_id=p_app and delivery_id<>p_delivery and state in('retry','paused');
 perform atum_private.bot_api_audit(p_app,'delivery_drop',p_delivery,p_reason);return jsonb_build_object('state','dead_letter','update_id',d.update_id);end $$;
create function atum.bot_api_operator_replay(p_app uuid,p_delivery uuid,p_reason text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare a atum_private.bot_api_apps;d atum_private.bot_api_deliveries;begin
 a:=atum_private.bot_api_app(p_app);if coalesce(octet_length(p_reason),0) not between 1 and 256 then raise exception 'bot_api_invalid' using errcode='22023';end if;
 select * into d from atum_private.bot_api_deliveries where app_id=p_app and delivery_id=p_delivery for update;if not found then raise exception 'bot_api_not_found' using errcode='22023';end if;
 if d.state not in('accepted','dead_letter','terminal_not_received','quarantined') then raise exception 'bot_api_not_reservable' using errcode='PT409';end if;
 update atum_private.bot_api_webhooks set paused_at=null,pause_reason=null,last_error_at=null,last_error=null,updated_at=clock_timestamp() where app_id=p_app;
 update atum_private.bot_api_deliveries set state='retry',failure_started_at=null,next_attempt_at=clock_timestamp(),terminal_reason=null,terminal_at=null,updated_at=clock_timestamp()
  where app_id=p_app and state in('retry','paused');
 update atum_private.bot_api_deliveries set state='retry',attempt=0,failure_started_at=null,next_attempt_at=clock_timestamp(),config_epoch=a.config_epoch,lease_owner=null,lease_expires_at=null,terminal_reason=null,terminal_at=null,updated_at=clock_timestamp() where delivery_id=p_delivery;
 perform atum_private.bot_api_audit(p_app,'delivery_replay',p_delivery,p_reason);return jsonb_build_object('state','retry','update_id',d.update_id);end $$;
create function atum.bot_api_health(p_app uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare a atum_private.bot_api_apps;w atum_private.bot_api_webhooks;begin
 a:=atum_private.bot_api_app(p_app);select * into w from atum_private.bot_api_webhooks where app_id=p_app;
 return jsonb_build_object('bot_id',a.bot_id,'pending_count',(select count(*) from atum_private.bot_api_deliveries where app_id=p_app and state in('pending','retry','leased','paused')),
  'oldest_pending_age_s',(select floor(extract(epoch from clock_timestamp()-min(x.admitted_at)))::bigint from atum_private.bot_api_admissions x join atum_private.bot_api_deliveries d on d.admission_id=x.id where d.app_id=p_app and d.state in('pending','retry','leased','paused')),
  'dead_letter_count',(select count(*) from atum_private.bot_api_deliveries where app_id=p_app and state='dead_letter'),'last_2xx_at',w.last_2xx_at,
  'endpoint_state',case when a.access_revoked_at is not null then 'revoked' when w.app_id is null or w.url is null then 'unset' when w.paused_at is not null then 'paused' else 'active' end);end $$;

create function atum.bot_api_access_revoke(p_app uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare a atum_private.bot_api_apps;begin
 a:=atum_private.bot_api_app(p_app);update atum_private.bot_api_apps set access_epoch=access_epoch+1,access_revoked_at=clock_timestamp(),updated_at=clock_timestamp() where app_id=p_app returning * into a;
 update atum_private.bot_api_tokens set revoked_at=coalesce(revoked_at,clock_timestamp()) where app_id=p_app;
 update atum_private.bot_api_deliveries set state='revoked',terminal_reason='access_revoked',terminal_at=clock_timestamp(),lease_owner=null,lease_expires_at=null where app_id=p_app and state in('pending','retry','leased','paused');
 update atum_private.bot_api_outbound set state='access_revoked',lease_owner=null,lease_expires_at=null where app_id=p_app and state in('reserved','leased','unknown');
 update atum_private.bot_api_media set revoked_at=coalesce(revoked_at,clock_timestamp()) where app_id=p_app and revoked_at is null;
 perform atum_private.bot_api_audit(p_app,'access_revoke');return jsonb_build_object('app_id',p_app,'access_epoch',a.access_epoch,'revoked',true);end $$;
create function atum.bot_api_prune(p_now timestamptz default clock_timestamp(),p_limit integer default 5000) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare updates bigint;terminal bigint;tokens bigint;failed_token_limits bigint;outbound bigint;media bigint;admissions bigint;begin
 if p_limit not between 1 and 10000 then raise exception 'bot_api_invalid' using errcode='22023';end if;
 with q as(select d.admission_id from atum_private.bot_api_deliveries d where d.terminal_at<p_now-interval '24 hours' order by d.terminal_at limit p_limit)
 update atum_private.bot_api_admissions a set public_update=null from q where a.id=q.admission_id;get diagnostics updates=row_count;
 with q as(select delivery_id from atum_private.bot_api_deliveries where terminal_at<p_now-interval '24 hours' order by terminal_at limit p_limit)
 delete from atum_private.bot_api_deliveries d using q where d.delivery_id=q.delivery_id;get diagnostics terminal=row_count;
 delete from atum_private.bot_api_tokens where coalesce(revoked_at,expires_at)<p_now-interval '30 days';get diagnostics tokens=row_count;
 with q as(select bucket,subject from atum_private.bot_api_failed_token_rate_limits where updated_at<p_now-interval '1 hour' order by updated_at limit p_limit)
 delete from atum_private.bot_api_failed_token_rate_limits r using q where r.bucket=q.bucket and r.subject=q.subject;get diagnostics failed_token_limits=row_count;
 delete from atum_private.bot_api_outbound where state in('confirmed','unknown','failed','access_revoked') and updated_at<p_now-interval '24 hours';get diagnostics outbound=row_count;
 delete from atum_private.bot_api_media where coalesce(revoked_at,expires_at)<p_now-interval '30 days';get diagnostics media=row_count;
 delete from atum_private.bot_api_admissions a where admitted_at<p_now-interval '30 days' and not exists(select 1 from atum_private.bot_api_deliveries d where d.admission_id=a.id);get diagnostics admissions=row_count;
 return jsonb_build_object('updates_cleared',updates,'terminal_deleted',terminal,'tokens_deleted',tokens,'failed_token_limits_deleted',failed_token_limits,'outbound_deleted',outbound,'media_deleted',media,'admissions_deleted',admissions);end $$;

do $$ declare f record;begin for f in select p.oid::regprocedure sig from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='atum' and p.proname like 'bot_api_%' loop
 execute format('revoke all on function %s from public,anon,authenticated,ledger_service,atum_drive_ingress',f.sig);execute format('grant execute on function %s to service_role',f.sig);end loop;end $$;
do $$ declare f record;begin for f in select p.oid::regprocedure sig from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='atum_private' and p.proname like 'bot_api_%' loop
 execute format('revoke all on function %s from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress',f.sig);end loop;end $$;
commit;
