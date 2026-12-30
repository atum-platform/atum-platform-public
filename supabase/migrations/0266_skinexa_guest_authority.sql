-- Skinexa guest-first platform authority (Lane P).
--
-- This migration is allocated after the local 0250-0265 assembly train. It is
-- source-only here: no hosted database, Matrix identity, bot session, launch
-- endpoint, app version, credential or provider is activated by these bytes.
-- The Skinexa app stays disabled and its bot stays paused until the provider
-- proves an immutable version, conformance, receipts and canonical retrieval.
begin;

-- 0266 replaces a broad, security-sensitive surface assembled from 0185,
-- 0244 and 0258. Freeze every exact predecessor by name before changing the
-- schema. Rollback renames these objects back, so it never hand-copies an old
-- body or guesses its grants/search_path.
do $guard$
declare target record; actual text;
begin
  if exists(select 1 from information_schema.columns
      where table_schema='atum_private' and table_name='app_bots' and column_name='guest_enabled')
    or to_regprocedure('atum_private.app_bot_consent_microseconds(timestamptz)') is not null
    or exists(select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace
      where p.proname like '%\_pre\_0266' escape '\' and n.nspname in ('atum','atum_private')) then
    raise exception '0266 apply refused: already applied or partial 0266 state';
  end if;
  if exists(select 1 from atum.apps where id='337ead93-5add-4977-b4c9-88a6cdc531bc')
    or exists(select 1 from atum.principals where id='00000000-0000-4000-8000-00000000b004') then
    raise exception '0266 apply refused: candidate identity already exists';
  end if;
  for target in select * from (values
    ('atum_private.app_bot_turn_grant(atum_private.app_bot_turns,atum_private.app_bots)','147a16102dd806dc4b707aa8f003a277'),
    ('atum_private.app_bot_turn_guard()','a76dbcd85e5fbad5aeed292c802ff53f'),
    ('atum.app_bot_host_bots(uuid,text)','ae0b4a915a791bd0e23bbbb6a9bb4840'),
    ('atum.app_bot_catalog(uuid)','090fef5c95bdbf5e30c8b68064624897'),
    ('atum.app_bot_status(uuid,text)','1af7d552614e1cf2a998f46e0559e9df'),
    ('atum.app_bot_consent(uuid,text,integer,text)','7cf19846165ed98c475caed80cacef7f'),
    ('atum.app_bot_consent(uuid,text,integer,text,text)','0142999f64e95337c33ed3ed6f835e3b'),
    ('atum.app_bot_provision(text,text,text,text)','4b15127ace299e85238b1e216238f39a'),
    ('atum.app_bot_turn_begin(uuid,text,text,uuid,text,text,timestamptz,text,text,text,text,integer,text,text,text,bytea)','26f484732b7a47a63cc9e0755ccff95c'),
    ('atum.app_bot_turn_attempt_begin(uuid,text,text,uuid,uuid,text)','5ef401f99843e53403c187d659964d2e'),
    ('atum.app_bot_turn_outcome(uuid,text,text,text)','b91adb6e1463ec2720d83fd92b16e77e'),
    ('atum_private.member_disconnect_app_account_owned(uuid,uuid,uuid)','bc2e7d20c7a73ae8a525aa4f2ee2c3b4'),
    ('atum.member_disconnect_app_account(uuid,uuid)','7971eeab3b532db78a74d0ba37ac1507'),
    ('atum.matrix_member_disconnect_app_account(uuid,uuid)','c4531249e452455ffdfdbdce8877b9d8'),
    ('atum_private.issue_app_launch_code_owned(uuid,uuid,uuid,text,integer,text,text,text)','4d7841a0a7efc4c077cc306b4df71db1'),
    ('atum.issue_app_launch_code(uuid,uuid,text,integer,text,text,text)','c33a1dc7f69449df10392e555b75de39'),
    ('atum.matrix_issue_app_launch_code(uuid,uuid,text,integer,text,text,text)','ccb8bec16c7f30b66ed5d67ba04d4599'),
    ('atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text)','f462844e4511c8342b4ce70f53c64470'),
    ('atum_private.guard_connected_app_launch()','6d0f1aa1dc49ee3ab298f20f9bd8ed61'),
    ('atum.redeem_app_launch_code(uuid,text,uuid,text)','42b0c2b02b9d50376da2161df7d79e34'),
    ('atum.app_launch_session_authorized(uuid,uuid)','d001f118e094e9eccd516c0e9144eb8f')
  ) expected(signature,digest) loop
    select md5(prosrc) into actual from pg_proc where oid=to_regprocedure(target.signature);
    if actual is distinct from target.digest then
      raise exception '0266 apply refused: unexpected predecessor % (%)',target.signature,coalesce(actual,'missing');
    end if;
  end loop;
  if (select md5(pg_get_constraintdef(oid)) from pg_constraint
      where conrelid='atum_private.app_bots'::regclass and conname='app_bots_direct_profile_check')
      is distinct from '4ae84c5d892786d4a2fa7b4b6c8094cf'
    or (select md5(pg_get_constraintdef(oid)) from pg_constraint
      where conrelid='atum_private.app_bot_turns'::regclass and conname='app_bot_turns_profile_check')
      is distinct from 'ce24af718eeb297a2233bfb495dd5403'
    or (select md5(pg_get_constraintdef(oid)) from pg_constraint
      where conrelid='atum_private.app_bot_turns'::regclass and conname='app_bot_turns_outcome_code_check')
      is distinct from '4049617be3181257af55c60ba6e55221'
    or (select count(*) from pg_constraint where conrelid='atum_private.app_bot_turns'::regclass
      and contype='c' and md5(pg_get_constraintdef(oid))='0124bd38c3c2734c569441fc493e8ebd')<>1 then
    raise exception '0266 apply refused: predecessor constraints changed';
  end if;
end $guard$;

alter function atum_private.app_bot_turn_grant(atum_private.app_bot_turns,atum_private.app_bots)
  rename to app_bot_turn_grant_pre_0266;
alter function atum_private.app_bot_turn_guard() rename to app_bot_turn_guard_pre_0266;
alter function atum.app_bot_host_bots(uuid,text) rename to app_bot_host_bots_pre_0266;
alter function atum.app_bot_catalog(uuid) rename to app_bot_catalog_pre_0266;
alter function atum.app_bot_status(uuid,text) rename to app_bot_status_pre_0266;
alter function atum.app_bot_consent(uuid,text,integer,text) rename to app_bot_consent_pre_0266;
alter function atum.app_bot_consent(uuid,text,integer,text,text) rename to app_bot_consent_pre_0266;
alter function atum.app_bot_provision(text,text,text,text) rename to app_bot_provision_pre_0266;
alter function atum.app_bot_turn_begin(uuid,text,text,uuid,text,text,timestamptz,text,text,text,text,integer,text,text,text,bytea)
  rename to app_bot_turn_begin_pre_0266;
alter function atum.app_bot_turn_attempt_begin(uuid,text,text,uuid,uuid,text)
  rename to app_bot_turn_attempt_begin_pre_0266;
alter function atum.app_bot_turn_outcome(uuid,text,text,text) rename to app_bot_turn_outcome_pre_0266;
alter function atum_private.member_disconnect_app_account_owned(uuid,uuid,uuid)
  rename to member_disconnect_app_account_owned_pre_0266;
alter function atum.member_disconnect_app_account(uuid,uuid) rename to member_disconnect_app_account_pre_0266;
alter function atum.matrix_member_disconnect_app_account(uuid,uuid)
  rename to matrix_member_disconnect_app_account_pre_0266;
alter function atum_private.issue_app_launch_code_owned(uuid,uuid,uuid,text,integer,text,text,text)
  rename to issue_app_launch_code_owned_pre_0266;
alter function atum.issue_app_launch_code(uuid,uuid,text,integer,text,text,text)
  rename to issue_app_launch_code_pre_0266;
alter function atum.matrix_issue_app_launch_code(uuid,uuid,text,integer,text,text,text)
  rename to matrix_issue_app_launch_code_pre_0266;
alter function atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text)
  rename to matrix_issue_app_launch_code_for_version_pre_0266;
alter function atum_private.guard_connected_app_launch() rename to guard_connected_app_launch_pre_0266;
alter function atum.redeem_app_launch_code(uuid,text,uuid,text) rename to redeem_app_launch_code_pre_0266;
alter function atum.app_launch_session_authorized(uuid,uuid) rename to app_launch_session_authorized_pre_0266;

revoke all on function
  atum_private.app_bot_turn_grant_pre_0266(atum_private.app_bot_turns,atum_private.app_bots),
  atum_private.app_bot_turn_guard_pre_0266(),
  atum.app_bot_host_bots_pre_0266(uuid,text),atum.app_bot_catalog_pre_0266(uuid),
  atum.app_bot_status_pre_0266(uuid,text),
  atum.app_bot_consent_pre_0266(uuid,text,integer,text),
  atum.app_bot_consent_pre_0266(uuid,text,integer,text,text),
  atum.app_bot_provision_pre_0266(text,text,text,text),
  atum.app_bot_turn_begin_pre_0266(uuid,text,text,uuid,text,text,timestamptz,text,text,text,text,integer,text,text,text,bytea),
  atum.app_bot_turn_attempt_begin_pre_0266(uuid,text,text,uuid,uuid,text),
  atum.app_bot_turn_outcome_pre_0266(uuid,text,text,text),
  atum_private.member_disconnect_app_account_owned_pre_0266(uuid,uuid,uuid),
  atum.member_disconnect_app_account_pre_0266(uuid,uuid),
  atum.matrix_member_disconnect_app_account_pre_0266(uuid,uuid),
  atum_private.issue_app_launch_code_owned_pre_0266(uuid,uuid,uuid,text,integer,text,text,text),
  atum.issue_app_launch_code_pre_0266(uuid,uuid,text,integer,text,text,text),
  atum.matrix_issue_app_launch_code_pre_0266(uuid,uuid,text,integer,text,text,text),
  atum.matrix_issue_app_launch_code_for_version_pre_0266(uuid,uuid,uuid,text,integer,text,text,text),
  atum_private.guard_connected_app_launch_pre_0266(),
  atum.redeem_app_launch_code_pre_0266(uuid,text,uuid,text),
  atum.app_launch_session_authorized_pre_0266(uuid,uuid)
  from public,anon,authenticated,service_role;

alter table atum_private.app_bots
  add column guest_enabled boolean not null default false;
alter table atum_private.app_bots drop constraint app_bots_direct_profile_check;
alter table atum_private.app_bots
  add constraint app_bots_direct_profile_check
    check (direct_profile in ('atum.turn-memory/1','atum.turn-memory/2')),
  add constraint app_bots_guest_profile_check
    check (guest_enabled = (direct_profile='atum.turn-memory/2'));

alter table atum_private.app_bot_turns
  add column authority text,
  add column guest_consent_at timestamptz;
alter table atum_private.app_bot_turns drop constraint app_bot_turns_profile_check;
alter table atum_private.app_bot_turns
  add constraint app_bot_turns_profile_check
    check (profile in ('atum.turn-memory/1','atum.turn-memory/2','atum.turn-room/1'));

-- The original direct/profile invariant was an unnamed table CHECK. Locate it
-- by its two columns and refuse an ambiguous schema rather than guessing a name.
do $$
declare target_name text; target_count integer;
begin
  select min(conname),count(*) into target_name,target_count
  from pg_constraint
  where conrelid='atum_private.app_bot_turns'::regclass and contype='c'
    and pg_get_constraintdef(oid) like '%room_kind%'
    and pg_get_constraintdef(oid) like '%profile%';
  if target_count<>1 then raise exception '0266 apply refused: direct/profile constraint changed'; end if;
  execute format('alter table atum_private.app_bot_turns drop constraint %I',target_name);
end $$;
alter table atum_private.app_bot_turns
  add constraint app_bot_turns_room_profile_check check (
    (room_kind='direct') = (profile in ('atum.turn-memory/1','atum.turn-memory/2'))
  ),
  add constraint app_bot_turns_v2_authority_check check (
    (profile<>'atum.turn-memory/2' and authority is null and guest_consent_at is null)
    or (profile='atum.turn-memory/2' and (
      (authority='guest' and link_epoch is null and guest_consent_at is not null)
      or (authority='linked' and link_epoch>=1 and guest_consent_at is null)
    ))
  );
alter table atum_private.app_bot_turns drop constraint app_bot_turns_outcome_code_check;
alter table atum_private.app_bot_turns
  add constraint app_bot_turns_outcome_code_check check (outcome_code is null or outcome_code in (
    'reply','needs_setup','link_pending','sent_before_link','missed_while_offline','rate_limited',
    'groups_unavailable','app_unavailable','needs_intake','allowance_exhausted','guest_limit_reached',
    'quota_unavailable','busy','superseded','outcome_unknown','app_timeout','conflict',
    'unsupported_content','message_too_long','cannot_read','notice_throttled'
  ));

alter table atum.app_launch_codes
  add column guest_consent_at timestamptz,
  add constraint app_launch_codes_guest_consent_check
    check (guest_consent_at is null or link_state='shadow');

create function atum_private.app_bot_consent_microseconds(p_at timestamptz)
returns text language sql immutable strict set search_path=pg_catalog,pg_temp as $$
  select to_char(p_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
$$;

create function atum_private.app_bot_v2_conversation_id(
  p_key bytea,p_authority text,p_app uuid,p_principal uuid,p_installation uuid,
  p_guest_consent_at timestamptz,p_link_epoch integer
) returns uuid language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare message text;
begin
  if octet_length(p_key)<>32 or p_app is null or p_principal is null or p_installation is null then
    raise exception 'app_bot_invalid' using errcode='22023';
  end if;
  if p_authority='guest' and p_guest_consent_at is not null and p_link_epoch is null then
    message:='atum.app-bot.dm-guest/2'||E'\n'||p_app::text||E'\n'||p_principal::text||E'\n'
      ||p_installation::text||E'\n'||atum_private.app_bot_consent_microseconds(p_guest_consent_at);
  elsif p_authority='linked' and p_guest_consent_at is null and p_link_epoch>=1 then
    message:='atum.app-bot.dm-linked/2'||E'\n'||p_app::text||E'\n'||p_principal::text||E'\n'
      ||p_installation::text||E'\n'||p_link_epoch::text;
  else
    raise exception 'app_bot_invalid' using errcode='22023';
  end if;
  return atum_private.app_bot_uuid8(p_key,message);
end $$;

create function atum_private.app_bot_envelope_fingerprint_v2(
  p_turn uuid,p_conversation uuid,p_subject text,p_installation uuid,p_authority text,
  p_epoch integer,p_locale text,p_display_name text,p_memory_context uuid
) returns text language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare subject jsonb; payload jsonb;
begin
  if p_turn is null or p_conversation is null or p_subject !~ '^ps_[A-Za-z0-9_-]{8,128}$'
    or p_installation is null or p_locale is null or p_display_name is null or p_memory_context is null
    or not ((p_authority='guest' and p_epoch is null) or (p_authority='linked' and p_epoch>=1)) then
    raise exception 'app_bot_invalid' using errcode='22023';
  end if;
  subject:=jsonb_build_object('subject_id',p_subject,'installation_id',p_installation,
    'authority',p_authority,'locale',p_locale,'display_name',p_display_name)
    || case when p_authority='linked' then jsonb_build_object('link_epoch',p_epoch) else '{}'::jsonb end;
  payload:=jsonb_build_object(
    'profile','atum.turn-memory/2','turn_id',p_turn,'conversation_id',p_conversation,'subject',subject,
    'message',jsonb_build_object('attachments','[]'::jsonb),
    'context',jsonb_build_object('channel','atum','client','desktop',
      'capabilities',jsonb_build_object('version',1,'enabled','[]'::jsonb),
      'memory',jsonb_build_object('state','not_supplied','context_id',p_memory_context,'entries','[]'::jsonb),
      'handoff',null));
  return encode(sha256(convert_to(atum.action_canonical_json(payload),'UTF8')),'hex');
end $$;

create function atum_private.app_bot_guest_authority_is_current(
  p_principal uuid,p_app uuid,p_app_version uuid,p_installation uuid,p_subject text,
  p_guest_consent_at timestamptz
) returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; c atum_private.app_bot_consents; link jsonb;
begin
  if p_principal is null or p_app is null or p_app_version is null or p_installation is null
    or p_subject is null or p_guest_consent_at is null then return false; end if;
  select bot.* into b
  from atum_private.app_bots bot
  join atum.apps app on app.id=bot.app_id and app.status='active' and app.active_version_id=p_app_version
  join atum.app_versions version on version.id=p_app_version and version.app_id=app.id
    and version.status='approved' and version.conformance_status='passed'
  where bot.app_id=p_app and bot.guest_enabled and bot.direct_profile='atum.turn-memory/2'
    and (bot.state='active' or bot.state='acceptance' and p_principal=any(bot.acceptance_principals))
  for share of bot,app,version;
  if not found then return false; end if;
  select consent.* into c from atum_private.app_bot_consents consent
  where consent.principal=p_principal and consent.app_id=p_app
    and consent.disclosure_version=b.disclosure_version and consent.revoked_at is null
    and consent.accepted_at=p_guest_consent_at
  for share;
  if not found then return false; end if;
  link:=atum.matrix_app_connection_state(p_principal,p_app);
  if link->>'state' not in ('never_linked','unlinked') then return false; end if;
  perform 1 from atum.app_installations installation
  join atum.app_subjects subject on subject.id=installation.subject_id
  where installation.id=p_installation and installation.app_id=p_app and installation.principal=p_principal
    and installation.status='active' and subject.app_id=p_app and subject.principal=p_principal
    and subject.status='active' and subject.is_primary and subject.subject_token=p_subject
  for share of installation,subject;
  return found;
end $$;

create or replace function atum_private.app_bot_turn_grant(
  p_turn atum_private.app_bot_turns,p_bot atum_private.app_bots
) returns jsonb language sql immutable strict set search_path=pg_catalog,pg_temp as $$
  select case when p_turn.envelope_sha256 is null then null else jsonb_build_object(
    'app_id',p_turn.app_id,'turn_id',p_turn.id,'profile',p_turn.profile,'app_version_id',p_turn.app_version_id,
    'sender_principal',p_turn.sender_principal,'subject_id',p_turn.pairwise_subject_token,
    'installation_id',p_turn.installation_id,'authority',p_turn.authority,
    'guest_consent_at',p_turn.guest_consent_at,'link_epoch',p_turn.link_epoch,'locale',p_turn.locale,
    'display_name',p_turn.display_name,'room_kind',p_turn.room_kind,'invocation_kind',p_turn.invocation_kind,
    'quote_source',p_turn.quote_source,'quote_event_id',p_turn.quote_event_id,'request_hash',p_turn.request_hash,
    'conversation_id',p_turn.conversation_id,'memory_context_id',p_turn.memory_context_id,
    'dispatch_deadline',p_turn.dispatch_deadline,'envelope_sha256',p_turn.envelope_sha256,
    'retrieval_enabled',p_bot.retrieval_enabled
  ) end
$$;

create or replace function atum_private.app_bot_turn_guard()
returns trigger language plpgsql set search_path=pg_catalog,pg_temp as $$
begin
  if row(new.app_id,new.room_id,new.event_id,new.request_hash,new.event_at,new.sender_matrix_user,new.sender_device,
      new.sender_principal,new.payer_principal,new.room_kind,new.invocation_kind,new.quote_source,new.quote_event_id,
      new.profile,new.app_version_id,new.pairwise_subject_id,new.pairwise_subject_token,new.installation_id,
      new.authority,new.guest_consent_at,new.link_epoch,new.locale,new.display_name,new.conversation_id,
      new.memory_context_id,new.dispatch_deadline,new.envelope_sha256)
    is distinct from row(old.app_id,old.room_id,old.event_id,old.request_hash,old.event_at,old.sender_matrix_user,old.sender_device,
      old.sender_principal,old.payer_principal,old.room_kind,old.invocation_kind,old.quote_source,old.quote_event_id,
      old.profile,old.app_version_id,old.pairwise_subject_id,old.pairwise_subject_token,old.installation_id,
      old.authority,old.guest_consent_at,old.link_epoch,old.locale,old.display_name,old.conversation_id,
      old.memory_context_id,old.dispatch_deadline,old.envelope_sha256) then
    raise exception 'app_bot_turn_frozen' using errcode='23514';
  end if;
  if old.outcome_code is not null and row(new.outcome_code,new.reply_sha256,new.reply_part_count,new.reply_part_sha256s,new.notice_locale)
    is distinct from row(old.outcome_code,old.reply_sha256,old.reply_part_count,old.reply_part_sha256s,old.notice_locale) then
    raise exception 'app_bot_outcome_immutable' using errcode='23514';
  end if;
  new.updated_at:=clock_timestamp(); return new;
end $$;
drop trigger app_bot_turn_guard on atum_private.app_bot_turns;
create trigger app_bot_turn_guard before update on atum_private.app_bot_turns
  for each row execute function atum_private.app_bot_turn_guard();

-- Candidate registry only. No version, endpoint, launch eligibility, credential,
-- host identity or published Matrix device is fabricated here.
insert into atum.apps(id,slug,display_name,verification_tier,status)
values('337ead93-5add-4977-b4c9-88a6cdc531bc','skinexa','Skinexa','unverified','disabled');
insert into atum.principals(id,kind) values('00000000-0000-4000-8000-00000000b004','app');
insert into atum_private.app_bots(
  app_id,slug,principal,handle,display_name,avatar_path,avatar_sha256,direct_profile,group_profile,
  groups_enabled,guest_enabled,disclosure_version,open_route,purchase_route,state
) values(
  '337ead93-5add-4977-b4c9-88a6cdc531bc','skinexa','00000000-0000-4000-8000-00000000b004',
  'skinexa_bot','Exa','/specialists/skinexa-logo.svg',
  'f2faeee5d710a8708c39933c1b65749ee902a07c12de994e2e7fbf84b32709f6',
  'atum.turn-memory/2','atum.turn-room/1',false,true,1,'chat','chat','paused'
);
insert into atum_private.app_bot_devices(app_id,generation,device_id)
values('337ead93-5add-4977-b4c9-88a6cdc531bc',1,'ATUM_APP_BOT_SKINEXA_1');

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
  ));
end $$;

create or replace function atum.app_bot_catalog(p_principal uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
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
    'groups',b.groups_enabled,'consent',case when c.principal is not null and c.revoked_at is null
      and c.disclosure_version=b.disclosure_version then 'accepted' else 'required' end,
    'disclosure_version',b.disclosure_version,'open_route_id',b.open_route,
    'open_shared_memory',(b.slug='moon'),'purchase_route_id',b.purchase_route,
    'guest_enabled',b.guest_enabled,'direct_profile',b.direct_profile
  ) order by b.slug)
  from atum_private.app_bots b
  join atum_private.app_bot_devices d on d.app_id=b.app_id and d.generation=b.device_generation
  left join atum_private.app_bot_consents c on c.app_id=b.app_id and c.principal=p_principal),'[]'::jsonb);
end $$;

create or replace function atum.app_bot_status(p_principal uuid,p_slug text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; bot jsonb; c atum_private.app_bot_consents; link jsonb;
  guest_state text; install_id uuid; subject_token text; version_id uuid;
begin
  select * into b from atum_private.app_bots where slug=p_slug;
  if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  if not exists(select 1 from atum.principals where id=p_principal and kind='human' and state='active') then
    raise exception 'matrix_denied' using errcode='42501';
  end if;
  select x into bot from jsonb_array_elements(atum.app_bot_catalog(p_principal)) x where x->>'slug'=p_slug;
  select * into c from atum_private.app_bot_consents where principal=p_principal and app_id=b.app_id;
  link:=atum.matrix_app_connection_state(p_principal,b.app_id);
  if not b.guest_enabled then
    guest_state:='unsupported';
  elsif bot->>'state'<>'active' and not (b.state='acceptance' and p_principal=any(b.acceptance_principals)) then
    guest_state:='unavailable';
  elsif link->>'state'='linked' then
    guest_state:=case when coalesce((link->>'available')::boolean,false) and link->>'readiness'='ready'
      then 'linked' else 'unavailable' end;
  elsif link->>'state' in ('never_linked','unlinked') then
    if c.principal is null or c.revoked_at is not null or c.disclosure_version<>b.disclosure_version then
      guest_state:='start_required';
    else
      select i.id,s.subject_token into install_id,subject_token
      from atum.app_installations i join atum.app_subjects s on s.id=i.subject_id
      where i.app_id=b.app_id and i.principal=p_principal and i.status='active'
        and s.app_id=b.app_id and s.principal=p_principal and s.status='active' and s.is_primary;
      select active_version_id into version_id from atum.apps where id=b.app_id;
      guest_state:=case
        when install_id is null or subject_token is null or version_id is null then 'unavailable'
        when atum_private.app_bot_guest_authority_is_current(
          p_principal,b.app_id,version_id,install_id,subject_token,c.accepted_at) then 'ready'
        else 'unavailable' end;
    end if;
  else
    guest_state:='unavailable';
  end if;
  return jsonb_build_object('profile','atum.app-bot-status/1','bot',bot,
    'consent',jsonb_build_object(
      'state',case when c.principal is null or c.disclosure_version<>b.disclosure_version then 'required'
        when c.revoked_at is not null then 'revoked' else 'accepted' end,
      'disclosure_version',b.disclosure_version,
      'locale',case when c.revoked_at is null and c.disclosure_version=b.disclosure_version then c.locale else null end,
      'accepted_at',case when c.disclosure_version=b.disclosure_version then c.accepted_at else null end),
    'link',jsonb_build_object('state',coalesce(link->>'state','never_linked'),
      'ready',coalesce(link->>'readiness'='ready',false),'available',coalesce((link->>'available')::boolean,false)),
    'guest',jsonb_build_object('enabled',b.guest_enabled,'state',guest_state),
    'room_id',(select r.room_id from atum_private.canonical_rooms r where r.owner=p_principal and r.app_id=b.app_id));
end $$;

create function atum_private.app_bot_consent_accept(
  p_principal uuid,p_slug text,p_version integer,p_locale text,p_accepted_via text
)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; c atum_private.app_bot_consents; prepared record; next_at timestamptz;
begin
  select * into b from atum_private.app_bots where slug=p_slug;
  if not found or p_locale !~ '^[A-Za-z0-9-]{2,32}$' or p_accepted_via not in ('desktop','ios') then
    raise exception 'app_bot_invalid' using errcode='22023';
  end if;
  if p_version<>b.disclosure_version then raise exception 'disclosure_version_stale' using errcode='PT409'; end if;
  if not exists(select 1 from atum.principals where id=p_principal and kind='human' and state='active') then
    raise exception 'matrix_denied' using errcode='42501';
  end if;
  if not b.guest_enabled then
    -- Preserve 0185's linked-only upsert semantics exactly.
    insert into atum_private.app_bot_consents(principal,app_id,disclosure_version,locale,accepted_via,revoked_at)
      values(p_principal,b.app_id,p_version,p_locale,p_accepted_via,null)
    on conflict(principal,app_id) do update set disclosure_version=excluded.disclosure_version,
      locale=excluded.locale,accepted_via=excluded.accepted_via,accepted_at=clock_timestamp(),revoked_at=null;
    return atum.app_bot_status(p_principal,p_slug);
  end if;
  perform pg_advisory_xact_lock(atum_private.app_owner_lock_key('identity',b.app_id,null::uuid,p_principal));
  select * into c from atum_private.app_bot_consents
    where principal=p_principal and app_id=b.app_id for update;
  if not found then
    insert into atum_private.app_bot_consents(principal,app_id,disclosure_version,locale,accepted_via)
      values(p_principal,b.app_id,p_version,p_locale,p_accepted_via);
  elsif c.revoked_at is null and c.disclosure_version=p_version then
    update atum_private.app_bot_consents set locale=p_locale,accepted_via=p_accepted_via
      where principal=p_principal and app_id=b.app_id;
  else
    next_at:=greatest(clock_timestamp(),c.accepted_at+interval '1 microsecond');
    update atum_private.app_bot_consents set disclosure_version=p_version,locale=p_locale,
      accepted_at=next_at,revoked_at=null,accepted_via=p_accepted_via
      where principal=p_principal and app_id=b.app_id;
  end if;
  select * into prepared from atum.matrix_app_installation(p_principal,b.app_id);
  if prepared.installation_id is null or prepared.installation_status<>'active' then
    raise exception 'matrix_denied' using errcode='42501';
  end if;
  return atum.app_bot_status(p_principal,p_slug);
end $$;
revoke all on function atum_private.app_bot_consent_accept(uuid,text,integer,text,text)
  from public,anon,authenticated,service_role;

create or replace function atum.app_bot_consent(p_principal uuid,p_slug text,p_version integer,p_locale text)
returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.app_bot_consent_accept(p_principal,p_slug,p_version,p_locale,'desktop');
$$;

-- 0258's transport-derived overload is a required predecessor. Both routes
-- share the same guest generation transaction; the exact 0258 overloads remain
-- snapshotted under app_bot_consent_pre_0266 for rollback.
create function atum.app_bot_consent(
  p_principal uuid,p_slug text,p_version integer,p_locale text,p_accepted_via text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_locale not in ('vi','en','ja','zh','zh-hant') or p_accepted_via not in ('desktop','ios') then
    raise exception 'app_bot_invalid' using errcode='22023';
  end if;
  return atum_private.app_bot_consent_accept(
    p_principal,p_slug,p_version,p_locale,p_accepted_via
  );
end $$;

create or replace function atum.app_bot_provision(p_operator text,p_slug text,p_issuer text,p_mas_user text)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots;
begin
  select * into b from atum_private.app_bots where slug=p_slug for update;
  if not found or p_operator is null or p_issuer is null or p_mas_user is null then
    raise exception 'app_bot_invalid' using errcode='22023';
  end if;
  if b.state not in ('provisioning','paused')
    or num_nonnulls(b.issuer,b.mas_user,b.matrix_user)<>0 then
    return b.issuer=p_issuer and b.mas_user=p_mas_user;
  end if;
  if exists(select 1 from atum.principal_identities where issuer=p_issuer and subject=p_mas_user) then
    raise exception 'app_bot_identity_conflict' using errcode='PT409';
  end if;
  insert into atum.principal_identities(issuer,subject,principal) values(p_issuer,p_mas_user,b.principal);
  update atum_private.app_bots set issuer=p_issuer,mas_user=p_mas_user,
    matrix_user='@app-'||p_slug||':atumplatform.com',state='paused' where app_id=b.app_id;
  return true;
end $$;

create or replace function atum.app_bot_turn_begin(
  p_host uuid,p_digest text,p_slug text,p_instance uuid,p_room_id text,p_event_id text,
  p_event_at timestamptz,p_sender_matrix_user text,p_sender_device text,p_room_kind text,
  p_invocation_kind text,p_invocation_utf16 integer,p_quote_source text,p_quote_event_id text,
  p_request_hash text,p_conversation_key bytea
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; t atum_private.app_bot_turns; principal_id uuid; link jsonb;
  version_id uuid; subject_id uuid; subject_token text; install_id uuid; turn_id uuid:=gen_random_uuid();
  conversation_id uuid; memory_id uuid; epoch integer; linked_at timestamptz; ready_at timestamptz;
  consent_locale text; consent_at timestamptz; display text; profile text; authority_value text;
  envelope text; verdict record; code text; now_at timestamptz:=clock_timestamp(); deadline timestamptz;
begin
  select * into b from atum_private.app_bots where slug=p_slug;
  if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  perform atum_private.app_bot_host_check(p_host,p_digest,b.app_id,p_instance);
  if p_conversation_key is null or octet_length(p_conversation_key)<>32
    or p_room_id is null or p_event_id is null or p_event_at is null or p_sender_matrix_user is null or p_sender_device is null
    or p_room_kind not in ('direct','group') or p_invocation_kind not in ('direct','mention','reply')
    or (p_room_kind='direct')<>(p_invocation_kind='direct') or p_request_hash !~ '^[a-f0-9]{64}$'
    or (p_quote_source is null)<>(p_quote_event_id is null)
    or p_quote_source is not null and p_quote_source not in ('bot','explicit')
    or (p_room_kind='direct' and p_quote_source is not null)
    or p_invocation_utf16 is null or p_invocation_utf16<1
    or p_invocation_utf16>(case when p_room_kind='direct' then 20000 else 4000 end) then
    raise exception 'turn_invalid' using errcode='22023';
  end if;
  select * into t from atum_private.app_bot_turns
    where app_id=b.app_id and room_id=p_room_id and event_id=p_event_id for update;
  if found then
    if t.request_hash<>p_request_hash then raise exception 'turn_conflict' using errcode='PT409'; end if;
    return jsonb_build_object('turn_id',t.id,'state',t.state,'outcome',t.outcome_code,'replay',true,
      'reply_sha256',t.reply_sha256,'part_sha256s',t.reply_part_sha256s,
      'grant',atum_private.app_bot_turn_grant(t,b));
  end if;
  if b.state not in ('active','acceptance') then raise exception 'bot_disabled' using errcode='42501'; end if;
  select h.principal into principal_id from atum_private.human_matrix_users h
    join atum.principals p on p.id=h.principal and p.kind='human' and p.state='active'
    where h.matrix_user=p_sender_matrix_user
      and not exists(select 1 from atum.matrix_agents a where a.principal=h.principal)
      and not exists(select 1 from atum_private.company_room_services s where s.principal=h.principal);
  if principal_id is null then return jsonb_build_object('state','silent','outcome','sender_not_person'); end if;
  if b.state='acceptance' and not principal_id=any(b.acceptance_principals) then
    return jsonb_build_object('state','silent','outcome','bot_starting');
  end if;
  code:=case when p_event_at<now_at-interval '30 minutes' or p_event_at>now_at+interval '5 minutes'
    then 'missed_while_offline' end;
  if code is null then
    select * into verdict from atum.check_rate_limit('app-bot-sender:'||b.app_id||':'||principal_id,30,600);
    if not verdict.allowed then code:='rate_limited'; end if;
    select * into verdict from atum.check_rate_limit('app-bot-room:'||b.app_id||':'||p_room_id,60,600);
    if not verdict.allowed then code:='rate_limited'; end if;
  end if;
  if code is null and p_room_kind='group' and not b.groups_enabled then code:='groups_unavailable'; end if;
  if code is null then
    select c.locale,c.accepted_at into consent_locale,consent_at from atum_private.app_bot_consents c
      where c.principal=principal_id and c.app_id=b.app_id
        and c.disclosure_version=b.disclosure_version and c.revoked_at is null for share;
    if consent_locale is null then code:='needs_setup'; end if;
  end if;
  profile:=case when p_room_kind='direct' then b.direct_profile else b.group_profile end;
  if code is null then
    link:=atum.matrix_app_connection_state(principal_id,b.app_id);
    if p_room_kind='direct' and profile='atum.turn-memory/2'
      and link->>'state' in ('never_linked','unlinked') then
      select i.id,s.id,s.subject_token into install_id,subject_id,subject_token
      from atum.app_installations i join atum.app_subjects s on s.id=i.subject_id
      where i.app_id=b.app_id and i.principal=principal_id and i.status='active'
        and s.app_id=b.app_id and s.principal=principal_id and s.status='active' and s.is_primary
      for share of i,s;
      select active_version_id into version_id from atum.apps where id=b.app_id;
      if install_id is null or version_id is null or not atum_private.app_bot_guest_authority_is_current(
        principal_id,b.app_id,version_id,install_id,subject_token,consent_at) then
        code:='needs_setup';
      else
        authority_value:='guest'; epoch:=null;
      end if;
    elsif link->>'state' in ('never_linked','unlinked') then
      code:='needs_setup';
    elsif not coalesce((link->>'available')::boolean,false) then
      code:='app_unavailable';
    elsif link->>'readiness'<>'ready' then
      code:='link_pending';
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
        select s.id,s.subject_token into subject_id,subject_token
        from atum.app_installations i join atum.app_subjects s on s.id=i.subject_id
        where i.id=install_id and i.app_id=b.app_id and i.status='active' and i.link_epoch=epoch
          and s.status='active' and s.subject_token=link->>'pairwise_subject';
        select active_version_id into version_id from atum.apps where id=b.app_id;
        if subject_id is null or version_id is null then code:='app_unavailable';
        elsif profile='atum.turn-memory/2' then authority_value:='linked'; end if;
      end if;
    end if;
  end if;
  display:=case when consent_locale='vi' then 'Người dùng Atum' else 'Atum user' end;
  deadline:=now_at+case when p_room_kind='direct' then interval '285 seconds' else interval '110 seconds' end;
  if code is null then
    conversation_id:=case
      when p_room_kind='group' then turn_id
      when profile='atum.turn-memory/2' then atum_private.app_bot_v2_conversation_id(
        p_conversation_key,authority_value,b.app_id,principal_id,install_id,
        case when authority_value='guest' then consent_at else null end,epoch)
      else atum_private.app_bot_uuid8(p_conversation_key,
        'atum.app-bot.dm/1'||E'\n'||b.app_id::text||E'\n'||principal_id::text) end;
    memory_id:=case when p_room_kind='direct' then atum_private.app_bot_uuid8(
      p_conversation_key,'atum.app-bot.memory/1'||E'\n'||turn_id::text) else null end;
    envelope:=case when profile='atum.turn-memory/2'
      then atum_private.app_bot_envelope_fingerprint_v2(turn_id,conversation_id,subject_token,
        install_id,authority_value,epoch,consent_locale,display,memory_id)
      else atum_private.app_bot_envelope_fingerprint(profile,turn_id,conversation_id,subject_token,
        install_id,epoch,consent_locale,display,p_invocation_kind,p_quote_source is not null,memory_id) end;
  end if;
  insert into atum_private.app_bot_turns(
    id,app_id,room_id,event_id,request_hash,event_at,sender_matrix_user,sender_device,sender_principal,
    payer_principal,room_kind,invocation_kind,quote_source,quote_event_id,profile,app_version_id,
    pairwise_subject_id,pairwise_subject_token,installation_id,authority,guest_consent_at,link_epoch,
    locale,display_name,conversation_id,memory_context_id,dispatch_deadline,envelope_sha256,state,outcome_code,notice_locale
  ) values(
    turn_id,b.app_id,p_room_id,p_event_id,p_request_hash,p_event_at,p_sender_matrix_user,p_sender_device,
    principal_id,principal_id,p_room_kind,p_invocation_kind,p_quote_source,p_quote_event_id,profile,version_id,
    subject_id,subject_token,install_id,authority_value,case when authority_value='guest' then consent_at else null end,
    epoch,consent_locale,case when code is null then display else null end,conversation_id,memory_id,deadline,envelope,
    case when code is null then 'dispatching' else 'refused' end,code,case when code is null then null else consent_locale end
  ) returning * into t;
  return jsonb_build_object('turn_id',t.id,'state',t.state,'outcome',t.outcome_code,'replay',false,
    'reply_sha256',t.reply_sha256,'part_sha256s',t.reply_part_sha256s,
    'grant',case when code is null then atum_private.app_bot_turn_grant(t,b) else null end);
end $$;

create or replace function atum.app_bot_turn_attempt_begin(
  p_host uuid,p_digest text,p_slug text,p_instance uuid,p_turn uuid,p_kind text
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; t atum_private.app_bot_turns; n integer; attempt_deadline timestamptz;
begin
  select * into b from atum_private.app_bots where slug=p_slug;
  if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  perform atum_private.app_bot_host_check(p_host,p_digest,b.app_id,p_instance);
  select * into t from atum_private.app_bot_turns where id=p_turn and app_id=b.app_id for update;
  if not found or p_kind not in ('execution','retrieval') then raise exception 'turn_not_attemptable' using errcode='PT409'; end if;
  if t.authority='guest' and not atum_private.app_bot_guest_authority_is_current(
    t.sender_principal,t.app_id,t.app_version_id,t.installation_id,t.pairwise_subject_token,t.guest_consent_at) then
    if not (t.state='answered' and t.outcome_code='reply') and t.outcome_code is null then
      update atum_private.app_bot_turns set state='refused',outcome_code='needs_setup',notice_locale=t.locale where id=t.id;
    end if;
    return jsonb_build_object('attempt',null,'state','refused','outcome','needs_setup');
  end if;
  if exists(select 1 from atum_private.app_bot_turn_attempts a
      where a.turn_id=t.id and a.kind='execution' and a.finished_at is null and a.deadline<=clock_timestamp()) then
    update atum_private.app_bot_turn_attempts set finished_at=clock_timestamp(),outcome='unknown',result_class='app_timeout'
      where turn_id=t.id and kind='execution' and finished_at is null;
    update atum_private.app_bot_turns set state='reconciling',outcome_code='app_timeout'
      where id=t.id and outcome_code is null;
    return jsonb_build_object('attempt',null,'state','reconciling','outcome','app_timeout');
  end if;
  select * into t from atum_private.app_bot_turns where id=p_turn;
  if (p_kind='execution' and (t.state<>'dispatching' or t.outcome_code is not null or t.envelope_sha256 is null))
    or (p_kind='retrieval' and (not b.retrieval_enabled or t.state<>'answered' or t.outcome_code<>'reply'
      or t.reply_sha256 is null or t.published_at is not null or t.undeliverable_reason is not null)) then
    raise exception 'turn_not_attemptable' using errcode='PT409';
  end if;
  if exists(select 1 from atum_private.app_bot_turn_attempts a
      where a.turn_id=t.id and a.kind=p_kind and a.finished_at is null) then
    raise exception 'turn_in_progress' using errcode='PT409';
  end if;
  if p_kind='execution' and t.dispatch_deadline<=clock_timestamp() then
    update atum_private.app_bot_turns set state='reconciling',outcome_code='app_timeout'
      where id=t.id and outcome_code is null;
    return jsonb_build_object('attempt',null,'state','reconciling','outcome','app_timeout');
  end if;
  select coalesce(max(attempt),0)+1 into n from atum_private.app_bot_turn_attempts where turn_id=t.id and kind=p_kind;
  if n>3 then raise exception 'attempt_limit' using errcode='PT409'; end if;
  attempt_deadline:=case when p_kind='execution' then t.dispatch_deadline else clock_timestamp()+interval '110 seconds' end;
  insert into atum_private.app_bot_turn_attempts(turn_id,kind,attempt,deadline) values(t.id,p_kind,n,attempt_deadline);
  if p_kind='execution' and t.first_attempt_at is null then
    update atum_private.app_bot_turns set first_attempt_at=clock_timestamp() where id=t.id;
  end if;
  if p_kind='retrieval' then update atum_private.app_bot_turns set retrieval_count=n where id=t.id; end if;
  return jsonb_build_object('attempt',n,'deadline',attempt_deadline);
end $$;

create or replace function atum.app_bot_turn_outcome(p_principal uuid,p_slug text,p_room text,p_event text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; t atum_private.app_bot_turns; state_value text; code text; action jsonb;
begin
  if not exists(select 1 from atum.principals p where p.id=p_principal and p.kind='human' and p.state='active') then
    raise exception 'matrix_denied' using errcode='42501';
  end if;
  select * into b from atum_private.app_bots where slug=p_slug;
  if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  select * into t from atum_private.app_bot_turns
    where app_id=b.app_id and room_id=p_room and event_id=p_event and sender_principal=p_principal;
  if not found then return jsonb_build_object('profile','atum.app-bot-outcome/1','state','none','code',null,'action',null,'locale','vi'); end if;
  state_value:=case when t.state='dispatching' then 'pending' when t.state in ('answered','published') then 'answered'
    when t.state='undeliverable' then 'undeliverable' else 'notice' end;
  code:=case when state_value='answered' then null when state_value='undeliverable' then 'undeliverable' else t.outcome_code end;
  action:=case
    when b.slug='skinexa' and code='guest_limit_reached' then jsonb_build_object('kind','connect_account','app',b.slug)
    when b.slug='skinexa' and code='quota_unavailable' then jsonb_build_object('kind','retry_later')
    when b.slug='skinexa' and code='busy' then jsonb_build_object('kind','wait')
    when b.slug='skinexa' and code='outcome_unknown' then jsonb_build_object('kind','acknowledge_unknown')
    when code='needs_setup' then jsonb_build_object('kind','open_setup','app',b.slug)
    when code='groups_unavailable' then jsonb_build_object('kind','open_bot_dm','app',b.slug)
    when code='needs_intake' or (code='app_timeout' and b.slug='moon') then
      jsonb_build_object('kind','open_app_route','app',b.slug,'route_id','chat')
    when code='allowance_exhausted' then jsonb_build_object('kind','open_app_route','app',b.slug,'route_id',b.purchase_route)
    else null end;
  return jsonb_build_object('profile','atum.app-bot-outcome/1','state',state_value,'code',code,
    'action',action,'locale',coalesce(t.locale,'vi'));
end $$;

-- A guest-enabled disconnect revokes chat authority under the same identity
-- lock before the canonical linked-account transition can return early.
create function atum_private.member_disconnect_app_account_owned(
  target_user_id uuid,target_principal uuid,target_app_id uuid
) returns jsonb language plpgsql security definer set search_path='' as $$
begin
  if num_nonnulls(target_user_id,target_principal)<>1 or target_app_id is null then
    return atum_private.member_disconnect_app_account_owned_pre_0266(target_user_id,target_principal,target_app_id);
  end if;
  if target_principal is not null then
    perform pg_advisory_xact_lock(atum_private.app_owner_lock_key(
      'identity',target_app_id,target_user_id,target_principal));
    perform 1 from atum.principals p join atum.principal_identities i on i.principal=p.id
      where p.id=target_principal and p.kind='human' for share of p,i;
    if not found then raise exception 'matrix_denied' using errcode='42501'; end if;
    update atum_private.app_bot_consents c set revoked_at=clock_timestamp()
    where c.principal=target_principal and c.app_id=target_app_id and c.revoked_at is null
      and exists(select 1 from atum_private.app_bots b where b.app_id=target_app_id and b.guest_enabled);
  end if;
  return atum_private.member_disconnect_app_account_owned_pre_0266(target_user_id,target_principal,target_app_id);
end $$;
revoke all on function atum_private.member_disconnect_app_account_owned(uuid,uuid,uuid)
  from public,anon,authenticated,service_role;
create or replace function atum.member_disconnect_app_account(target_user_id uuid,target_app_id uuid)
returns jsonb language sql security definer set search_path='' as $$
  select atum_private.member_disconnect_app_account_owned(target_user_id,null::uuid,target_app_id)
$$;
create or replace function atum.matrix_member_disconnect_app_account(target_principal uuid,target_app_id uuid)
returns jsonb language sql security definer set search_path='' as $$
  select atum_private.member_disconnect_app_account_owned(null::uuid,target_principal,target_app_id)
$$;
revoke all on function atum.member_disconnect_app_account(uuid,uuid),
  atum.matrix_member_disconnect_app_account(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.member_disconnect_app_account(uuid,uuid),
  atum.matrix_member_disconnect_app_account(uuid,uuid) to service_role;

-- Preserve the final 0135 issuer for every existing path. The replacement adds
-- only the Matrix-principal guest branch and never calls an identity resolver.
create function atum_private.issue_app_launch_code_owned(
  target_user_id uuid,target_principal uuid,target_app_id uuid,target_route_id text,
  target_desktop_generation integer,candidate_code_hash text,target_issuer text,target_audience text
) returns jsonb language plpgsql security definer set search_path='' as $$
declare app atum.apps%rowtype; declaration jsonb; link jsonb; eligibility atum.app_launch_eligible_apps%rowtype;
  signing_key text; launch_id uuid; issued timestamptz; expires timestamptz; canonical text;
  subject_token text; subject_installation uuid; consent_at timestamptz; bot atum_private.app_bots;
begin
  if target_principal is null then
    return atum_private.issue_app_launch_code_owned_pre_0266(target_user_id,target_principal,target_app_id,
      target_route_id,target_desktop_generation,candidate_code_hash,target_issuer,target_audience);
  end if;
  if target_user_id is not null or target_app_id is null or target_route_id is null
    or target_route_id !~ '^[a-z][a-z0-9_-]{0,63}$'
    or target_desktop_generation is null or target_desktop_generation not between 0 and 2147483647
    or candidate_code_hash is null or candidate_code_hash !~ '^[0-9a-f]{64}$'
    or not atum_private.app_launch_origin_valid(target_issuer)
    or not atum_private.app_launch_origin_valid(target_audience) then
    raise exception 'app_launch_invalid_request' using errcode='22023';
  end if;
  select * into bot from atum_private.app_bots where app_id=target_app_id;
  if not found or not bot.guest_enabled then
    return atum_private.issue_app_launch_code_owned_pre_0266(target_user_id,target_principal,target_app_id,
      target_route_id,target_desktop_generation,candidate_code_hash,target_issuer,target_audience);
  end if;
  perform atum_private.require_app_owner(null::uuid,target_principal);
  perform pg_advisory_xact_lock(atum_private.app_owner_lock_key(
    'identity',target_app_id,null::uuid,target_principal));
  link:=atum_private.app_link_state_owned(null::uuid,target_principal,target_app_id);
  if link->>'state' not in ('never_linked','unlinked') then
    return atum_private.issue_app_launch_code_owned_pre_0266(target_user_id,target_principal,target_app_id,
      target_route_id,target_desktop_generation,candidate_code_hash,target_issuer,target_audience);
  end if;
  select * into app from atum.apps where id=target_app_id for share;
  if app.id is null or app.status<>'active' or app.active_version_id is null
    or app.launch_policy='disabled' or app.launch_policy not in ('linked_only','active_member') then
    raise exception 'app_launch_app_unavailable' using errcode='55000';
  end if;
  select * into eligibility from atum.app_launch_eligible_apps where app_id=target_app_id for share;
  if eligibility.app_id is null then raise exception 'app_launch_app_unavailable' using errcode='55000'; end if;
  if eligibility.cohort_gated then raise exception 'app_launch_not_in_cohort' using errcode='42501'; end if;
  perform pg_advisory_xact_lock(atum_private.app_owner_lock_key(
    'launch',target_app_id,null::uuid,target_principal));
  declaration:=atum.app_launch_declaration(target_app_id);
  if declaration is null then raise exception 'app_launch_app_unavailable' using errcode='55000'; end if;
  if not (declaration->'session_route_ids') ? target_route_id then
    raise exception 'app_launch_route_unknown' using errcode='22023';
  end if;
  select key_id into signing_key from atum.app_launch_signing_keys where state='signing' for update;
  if signing_key is null then raise exception 'app_launch_signing_key_unavailable' using errcode='55000'; end if;
  select c.accepted_at into consent_at from atum_private.app_bot_consents c
    where c.principal=target_principal and c.app_id=target_app_id
      and c.disclosure_version=bot.disclosure_version and c.revoked_at is null for share;
  select i.id,s.subject_token into subject_installation,subject_token
  from atum.app_installations i join atum.app_subjects s on s.id=i.subject_id
  where i.app_id=target_app_id and i.principal=target_principal and i.status='active'
    and s.app_id=target_app_id and s.principal=target_principal and s.status='active' and s.is_primary
  for share of i,s;
  if not atum_private.app_bot_guest_authority_is_current(target_principal,target_app_id,
      (declaration->>'app_version_id')::uuid,subject_installation,subject_token,consent_at) then
    raise exception 'app_launch_not_linked' using errcode='42501';
  end if;
  launch_id:=gen_random_uuid();
  issued:=date_trunc('milliseconds',clock_timestamp()); expires:=issued+interval '60 seconds';
  canonical:=jsonb_build_object(
    'app_id',target_app_id,'app_version_id',(declaration->>'app_version_id')::uuid,
    'audience',target_audience,'expires_at',to_char(expires at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    'issued_at',to_char(issued at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    'issuer',target_issuer,'key_id',signing_key,
    'launch',jsonb_build_object('launch_id',launch_id,'route_id',target_route_id),
    'operation','session.create','profile','atum.app-launch/1','protocol_version',0,
    'purpose','app_launch','subject',jsonb_build_object('installation_id',subject_installation,
      'link_state','shadow','pairwise_subject',subject_token))::text;
  if octet_length(canonical) not between 1 and 4096 then
    raise exception 'app_launch_payload_too_large' using errcode='22023';
  end if;
  insert into atum.app_launch_codes(
    id,app_id,app_version_id,user_id,principal,installation_id,pairwise_subject,link_state,link_epoch,
    guest_consent_at,route_id,code_hash,desktop_generation,signing_key_id,payload_utf8,state,issued_at,expires_at
  ) values(
    launch_id,target_app_id,(declaration->>'app_version_id')::uuid,null,target_principal,
    subject_installation,subject_token,'shadow',null,consent_at,target_route_id,candidate_code_hash,
    target_desktop_generation,signing_key,canonical,'prepared',issued,expires);
  perform atum_private.record_app_launch_event(launch_id,target_app_id,
    (declaration->>'app_version_id')::uuid,target_route_id,signing_key,'issued',null);
  return jsonb_build_object('launch_id',launch_id,'path',declaration->>'path',
    'expires_at',to_char(expires at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'));
end $$;
revoke all on function atum_private.issue_app_launch_code_owned(uuid,uuid,uuid,text,integer,text,text,text)
  from public,anon,authenticated,service_role;

create or replace function atum.issue_app_launch_code(
  target_user_id uuid,target_app_id uuid,target_route_id text,target_desktop_generation integer,
  candidate_code_hash text,target_issuer text,target_audience text
) returns jsonb language sql security definer set search_path='' as $$
  select atum_private.issue_app_launch_code_owned(target_user_id,null::uuid,target_app_id,target_route_id,
    target_desktop_generation,candidate_code_hash,target_issuer,target_audience)
$$;
create or replace function atum.matrix_issue_app_launch_code(
  target_principal uuid,target_app_id uuid,target_route_id text,target_desktop_generation integer,
  candidate_code_hash text,target_issuer text,target_audience text
) returns jsonb language sql security definer set search_path='' as $$
  select atum_private.issue_app_launch_code_owned(null::uuid,target_principal,target_app_id,target_route_id,
    target_desktop_generation,candidate_code_hash,target_issuer,target_audience)
$$;
create or replace function atum.matrix_issue_app_launch_code_for_version(
  target_principal uuid,target_app_id uuid,expected_app_version_id uuid,target_route_id text,
  target_desktop_generation integer,candidate_code_hash text,target_issuer text,target_audience text
) returns jsonb language plpgsql security definer set search_path='' as $$
declare actual_version uuid;
begin
  if target_principal is null or target_app_id is null or expected_app_version_id is null then
    raise exception 'app_launch_invalid_request' using errcode='22023';
  end if;
  perform atum_private.require_app_owner(null::uuid,target_principal);
  perform pg_advisory_xact_lock(atum_private.app_owner_lock_key(
    'identity',target_app_id,null::uuid,target_principal));
  select active_version_id into actual_version from atum.apps where id=target_app_id for share;
  if actual_version is distinct from expected_app_version_id then
    raise exception 'matrix_app_version_changed' using errcode='42501';
  end if;
  return atum.matrix_issue_app_launch_code(target_principal,target_app_id,target_route_id,
    target_desktop_generation,candidate_code_hash,target_issuer,target_audience);
end $$;
revoke all on function atum.issue_app_launch_code(uuid,uuid,text,integer,text,text,text),
  atum.matrix_issue_app_launch_code(uuid,uuid,text,integer,text,text,text),
  atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text)
  from public,anon,authenticated;
grant execute on function atum.issue_app_launch_code(uuid,uuid,text,integer,text,text,text),
  atum.matrix_issue_app_launch_code(uuid,uuid,text,integer,text,text,text),
  atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text)
  to service_role;

create or replace function atum_private.guard_connected_app_launch()
returns trigger language plpgsql security definer set search_path='' as $$
declare connection jsonb;
begin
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
drop trigger app_launch_codes_connected_authority on atum.app_launch_codes;
create trigger app_launch_codes_connected_authority before insert on atum.app_launch_codes
  for each row execute function atum_private.guard_connected_app_launch();

-- Keep 0136's exact body for all existing codes and specialize only rows whose
-- frozen guest consent proves they were issued by the new branch.
create function atum.redeem_app_launch_code(
  target_app_id uuid,candidate_code_hash text,stable_idempotency_key uuid,canonical_request_digest text
) returns jsonb language plpgsql security definer set search_path='' as $$
declare code atum.app_launch_codes%rowtype; existing atum.app_launch_redemptions%rowtype;
  observed text; wire text; connection jsonb; app atum.apps%rowtype;
begin
  if target_app_id is null or candidate_code_hash is null or candidate_code_hash !~ '^[0-9a-f]{64}$'
    or stable_idempotency_key is null or canonical_request_digest is null
    or canonical_request_digest !~ '^[0-9a-f]{64}$' then
    raise exception 'app_launch_invalid_request' using errcode='22023';
  end if;
  select entry.* into code from atum.app_launch_codes entry
  where entry.app_id=target_app_id and (entry.code_hash=candidate_code_hash or entry.id in (
    select r.launch_id from atum.app_launch_redemptions r where r.app_id=target_app_id
      and r.idempotency_key=stable_idempotency_key and r.request_digest=canonical_request_digest));
  if code.id is null or code.guest_consent_at is null then
    return atum.redeem_app_launch_code_pre_0266(target_app_id,candidate_code_hash,
      stable_idempotency_key,canonical_request_digest);
  end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.launch-redeem-key:'||target_app_id::text||':'||stable_idempotency_key::text,0));
  perform pg_advisory_xact_lock(hashtextextended('atum.launch-redeem:'||candidate_code_hash,0));
  select entry.* into code from atum.app_launch_codes entry
  where entry.app_id=target_app_id and (entry.code_hash=candidate_code_hash or entry.id in (
    select r.launch_id from atum.app_launch_redemptions r where r.app_id=target_app_id
      and r.idempotency_key=stable_idempotency_key and r.request_digest=canonical_request_digest));
  if code.id is not null then
    if not pg_try_advisory_xact_lock_shared(atum_private.app_owner_lock_key(
      'identity',code.app_id,code.user_id,code.principal)) then
      return jsonb_build_object('outcome','unavailable');
    end if;
    begin perform 1 from atum.apps where id=code.app_id for share nowait;
    exception when lock_not_available then return jsonb_build_object('outcome','unavailable'); end;
    connection:=atum_private.app_connection_state_owned(code.user_id,code.principal,code.app_id);
    if connection->>'state'='unavailable' then return jsonb_build_object('outcome','unavailable'); end if;
    select * into app from atum.apps where id=code.app_id;
    if app.launch_policy='disabled'
      or not atum_private.app_bot_guest_authority_is_current(code.principal,code.app_id,
        code.app_version_id,code.installation_id,code.pairwise_subject,code.guest_consent_at)
      or atum.app_launch_declaration(code.app_id)->>'app_version_id' is distinct from code.app_version_id::text
      or not coalesce((atum.app_launch_declaration(code.app_id)->'session_route_ids') ? code.route_id,false)
      or not exists(select 1 from atum.app_launch_eligible_apps e where e.app_id=code.app_id and not e.cohort_gated) then
      return jsonb_build_object('outcome','invalid');
    end if;
  end if;
  select * into existing from atum.app_launch_redemptions
    where app_id=target_app_id and idempotency_key=stable_idempotency_key;
  if existing.launch_id is not null then
    if existing.request_digest=canonical_request_digest then
      perform atum_private.record_app_launch_event(existing.launch_id,target_app_id,null,null,null,'replayed',null);
      return jsonb_build_object('outcome','redeemed','replay',true,'wire',existing.response_wire_utf8::jsonb);
    end if;
    return jsonb_build_object('outcome','invalid');
  end if;
  select * into code from atum.app_launch_codes where code_hash=candidate_code_hash for update;
  if code.id is null or code.app_id<>target_app_id then return jsonb_build_object('outcome','invalid'); end if;
  observed:=atum_private.observe_app_launch_code_expiry(code.id);
  if observed='prepared' then raise exception 'app_launch_signature_pending' using errcode='55000'; end if;
  if observed<>'signed' then return jsonb_build_object('outcome','invalid'); end if;
  wire:=jsonb_build_object('profile','atum.app-launch/1','launch_id',code.id,'key_id',code.signing_key_id,
    'signature',code.signature,'payload_base64url',rtrim(translate(
      replace(encode(convert_to(code.payload_utf8,'UTF8'),'base64'),E'\n',''),'+/','-_'),'='))::text;
  update atum.app_launch_codes set state='redeemed',code_hash=null,redeemed_at=clock_timestamp() where id=code.id;
  insert into atum.app_launch_redemptions(launch_id,app_id,idempotency_key,request_digest,response_wire_utf8)
    values(code.id,target_app_id,stable_idempotency_key,canonical_request_digest,wire);
  perform atum_private.record_app_launch_event(code.id,code.app_id,code.app_version_id,code.route_id,
    code.signing_key_id,'redeemed',greatest(0,least(2147483647,
      (extract(epoch from clock_timestamp()-code.issued_at)*1000)::bigint))::integer);
  return jsonb_build_object('outcome','redeemed','replay',false,'wire',wire::jsonb);
end $$;
revoke all on function atum.redeem_app_launch_code(uuid,text,uuid,text) from public,anon,authenticated;
grant execute on function atum.redeem_app_launch_code(uuid,text,uuid,text) to service_role;

create function atum.app_launch_session_authorized(target_app_id uuid,target_launch_id uuid)
returns boolean language plpgsql security definer set search_path='' as $$
declare code atum.app_launch_codes%rowtype; app atum.apps%rowtype;
begin
  select * into code from atum.app_launch_codes where id=target_launch_id and app_id=target_app_id;
  if not found or code.guest_consent_at is null then
    return atum.app_launch_session_authorized_pre_0266(target_app_id,target_launch_id);
  end if;
  if code.state<>'redeemed' then return false; end if;
  select * into app from atum.apps where id=code.app_id;
  return app.launch_policy<>'disabled'
    and atum_private.app_bot_guest_authority_is_current(code.principal,code.app_id,code.app_version_id,
      code.installation_id,code.pairwise_subject,code.guest_consent_at)
    and exists(select 1 from atum.app_launch_eligible_apps e where e.app_id=app.id and not e.cohort_gated)
    and exists(select 1 from atum.app_launch_endpoints endpoint where endpoint.app_id=app.id
      and endpoint.app_version_id=code.app_version_id and endpoint.enabled
      and code.route_id=any(endpoint.session_route_ids));
end $$;
revoke all on function atum.app_launch_session_authorized(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.app_launch_session_authorized(uuid,uuid) to service_role;

-- Renaming the predecessors means every replacement above is a newly created
-- function and would otherwise inherit PostgreSQL's PUBLIC execute default.
-- Re-establish the exact predecessor boundary explicitly.
revoke all on function
  atum.app_bot_host_bots(uuid,text),atum.app_bot_catalog(uuid),atum.app_bot_status(uuid,text),
  atum.app_bot_consent(uuid,text,integer,text),atum.app_bot_consent(uuid,text,integer,text,text),
  atum.app_bot_provision(text,text,text,text),
  atum.app_bot_turn_begin(uuid,text,text,uuid,text,text,timestamptz,text,text,text,text,integer,text,text,text,bytea),
  atum.app_bot_turn_attempt_begin(uuid,text,text,uuid,uuid,text),atum.app_bot_turn_outcome(uuid,text,text,text),
  atum.member_disconnect_app_account(uuid,uuid),atum.matrix_member_disconnect_app_account(uuid,uuid),
  atum.issue_app_launch_code(uuid,uuid,text,integer,text,text,text),
  atum.matrix_issue_app_launch_code(uuid,uuid,text,integer,text,text,text),
  atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text),
  atum.redeem_app_launch_code(uuid,text,uuid,text),atum.app_launch_session_authorized(uuid,uuid)
  from public,anon,authenticated;
grant execute on function
  atum.app_bot_host_bots(uuid,text),atum.app_bot_catalog(uuid),atum.app_bot_status(uuid,text),
  atum.app_bot_consent(uuid,text,integer,text),atum.app_bot_consent(uuid,text,integer,text,text),
  atum.app_bot_provision(text,text,text,text),
  atum.app_bot_turn_begin(uuid,text,text,uuid,text,text,timestamptz,text,text,text,text,integer,text,text,text,bytea),
  atum.app_bot_turn_attempt_begin(uuid,text,text,uuid,uuid,text),atum.app_bot_turn_outcome(uuid,text,text,text),
  atum.member_disconnect_app_account(uuid,uuid),atum.matrix_member_disconnect_app_account(uuid,uuid),
  atum.issue_app_launch_code(uuid,uuid,text,integer,text,text,text),
  atum.matrix_issue_app_launch_code(uuid,uuid,text,integer,text,text,text),
  atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text),
  atum.redeem_app_launch_code(uuid,text,uuid,text),atum.app_launch_session_authorized(uuid,uuid)
  to service_role;

revoke all on function
  atum_private.app_bot_turn_grant(atum_private.app_bot_turns,atum_private.app_bots),
  atum_private.app_bot_turn_guard(),
  atum_private.app_bot_consent_accept(uuid,text,integer,text,text),
  atum_private.member_disconnect_app_account_owned(uuid,uuid,uuid),
  atum_private.issue_app_launch_code_owned(uuid,uuid,uuid,text,integer,text,text,text),
  atum_private.guard_connected_app_launch()
  from public,anon,authenticated,service_role;

revoke all on function atum_private.app_bot_consent_microseconds(timestamptz),
  atum_private.app_bot_v2_conversation_id(bytea,text,uuid,uuid,uuid,timestamptz,integer),
  atum_private.app_bot_envelope_fingerprint_v2(uuid,uuid,text,uuid,text,integer,text,text,uuid),
  atum_private.app_bot_guest_authority_is_current(uuid,uuid,uuid,uuid,text,timestamptz)
  from public,anon,authenticated,service_role;

commit;
