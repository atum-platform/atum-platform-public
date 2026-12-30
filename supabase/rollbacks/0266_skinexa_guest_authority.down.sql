-- Reverse 0266 only while its guest/v2 authority is pristine. Every replaced
-- function is restored from the exact predecessor object snapshotted by the
-- forward migration; no historical user, link, turn or launch row is deleted.
begin;
set local lock_timeout = '10s';

do $rollback$
declare
  skinexa constant uuid := '337ead93-5add-4977-b4c9-88a6cdc531bc';
  skinexa_principal constant uuid := '00000000-0000-4000-8000-00000000b004';
  applied boolean := to_regprocedure('atum.app_bot_status_pre_0266(uuid,text)') is not null;
  target record;
  reference record;
  actual text;
  referenced boolean;
  pristine boolean;
  signature text;
begin
  if not applied then
    if exists(select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace
        where p.proname like '%\_pre\_0266' escape '\' and n.nspname in ('atum','atum_private'))
      or exists(select 1 from information_schema.columns
        where table_schema='atum_private' and table_name='app_bots' and column_name='guest_enabled')
      or to_regprocedure('atum_private.app_bot_consent_microseconds(timestamptz)') is not null
      or exists(select 1 from atum.apps where id=skinexa)
      or exists(select 1 from atum.principals where id=skinexa_principal) then
      raise exception 'unsafe_0266_rollback: partial 0266 state';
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
        raise exception 'unsafe_0266_rollback: predecessor state changed % (%)',target.signature,coalesce(actual,'missing');
      end if;
    end loop;
    return;
  end if;

  for target in select * from (values
    ('atum_private.app_bot_turn_grant(atum_private.app_bot_turns,atum_private.app_bots)','69cc3707796b34537a2e94b757332eed'),
    ('atum_private.app_bot_turn_guard()','79531347b8b4e74e2b010b3aff6aa143'),
    ('atum.app_bot_host_bots(uuid,text)','9a1e890dd9eefcfc2c63f23c9f1421dc'),
    ('atum.app_bot_catalog(uuid)','65b7eac71a37ae1bfade831fc05c0655'),
    ('atum.app_bot_status(uuid,text)','f853f38b201968cb707108102ba14671'),
    ('atum.app_bot_consent(uuid,text,integer,text)','d6521915225d84d10ca3971759d81b79'),
    ('atum.app_bot_consent(uuid,text,integer,text,text)','e2712edce52b4c268be6a6b930c9476a'),
    ('atum.app_bot_provision(text,text,text,text)','0b85694b35fb661e3d0e7cbf7767ce36'),
    ('atum.app_bot_turn_begin(uuid,text,text,uuid,text,text,timestamptz,text,text,text,text,integer,text,text,text,bytea)','03f457c623958977a2feb18c777c9c4d'),
    ('atum.app_bot_turn_attempt_begin(uuid,text,text,uuid,uuid,text)','6242c5e97231969cf9fc9b913ccfc7b9'),
    ('atum.app_bot_turn_outcome(uuid,text,text,text)','3aa368d38e07de88b6b1f94b23534d32'),
    ('atum_private.member_disconnect_app_account_owned(uuid,uuid,uuid)','4934a349efb0d443e3736101d0a58cfe'),
    ('atum.member_disconnect_app_account(uuid,uuid)','2f7c2a972f02a669266cd886623d82f6'),
    ('atum.matrix_member_disconnect_app_account(uuid,uuid)','c8d2ae1e3dd763d24c81b75a8e10526d'),
    ('atum_private.issue_app_launch_code_owned(uuid,uuid,uuid,text,integer,text,text,text)','59c6ca49ea3608b1206a6bd1adf6bec7'),
    ('atum.issue_app_launch_code(uuid,uuid,text,integer,text,text,text)','181df69d863f44854de32b268f49cdc4'),
    ('atum.matrix_issue_app_launch_code(uuid,uuid,text,integer,text,text,text)','6bcbaa156fa392177704484cabd16c38'),
    ('atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text)','e0c1d1cfe292ce6a5a2a6ea8e7c4ba46'),
    ('atum_private.guard_connected_app_launch()','89d365d19ecce2dc8ba5a10df1d3ce0a'),
    ('atum.redeem_app_launch_code(uuid,text,uuid,text)','f7a4587f9f5349b0eb94b42fa8e67831'),
    ('atum.app_launch_session_authorized(uuid,uuid)','b90f1ab4f9018ddcc0a340d7eeb473b0'),
    ('atum_private.app_bot_consent_accept(uuid,text,integer,text,text)','52986e0abb74067b80148f6da2464733'),
    ('atum_private.app_bot_consent_microseconds(timestamptz)','9e32ccf66b2a6bc274a9b9bf39e9685a'),
    ('atum_private.app_bot_v2_conversation_id(bytea,text,uuid,uuid,uuid,timestamptz,integer)','e106aa18c03cad0d6c7417f4b75d07fe'),
    ('atum_private.app_bot_envelope_fingerprint_v2(uuid,uuid,text,uuid,text,integer,text,text,uuid)','b1ff40ac84b69f52c403798ae5ab11fe'),
    ('atum_private.app_bot_guest_authority_is_current(uuid,uuid,uuid,uuid,text,timestamptz)','685ddcb8998d1df2a763e62e68c49d92')
  ) expected(signature,digest) loop
    select md5(prosrc) into actual from pg_proc where oid=to_regprocedure(target.signature);
    if actual is distinct from target.digest then
      raise exception 'unsafe_0266_rollback: current body changed % (%)',target.signature,coalesce(actual,'missing');
    end if;
  end loop;

  for target in select * from (values
    ('atum_private.app_bot_turn_grant_pre_0266(atum_private.app_bot_turns,atum_private.app_bots)','147a16102dd806dc4b707aa8f003a277'),
    ('atum_private.app_bot_turn_guard_pre_0266()','a76dbcd85e5fbad5aeed292c802ff53f'),
    ('atum.app_bot_host_bots_pre_0266(uuid,text)','ae0b4a915a791bd0e23bbbb6a9bb4840'),
    ('atum.app_bot_catalog_pre_0266(uuid)','090fef5c95bdbf5e30c8b68064624897'),
    ('atum.app_bot_status_pre_0266(uuid,text)','1af7d552614e1cf2a998f46e0559e9df'),
    ('atum.app_bot_consent_pre_0266(uuid,text,integer,text)','7cf19846165ed98c475caed80cacef7f'),
    ('atum.app_bot_consent_pre_0266(uuid,text,integer,text,text)','0142999f64e95337c33ed3ed6f835e3b'),
    ('atum.app_bot_provision_pre_0266(text,text,text,text)','4b15127ace299e85238b1e216238f39a'),
    ('atum.app_bot_turn_begin_pre_0266(uuid,text,text,uuid,text,text,timestamptz,text,text,text,text,integer,text,text,text,bytea)','26f484732b7a47a63cc9e0755ccff95c'),
    ('atum.app_bot_turn_attempt_begin_pre_0266(uuid,text,text,uuid,uuid,text)','5ef401f99843e53403c187d659964d2e'),
    ('atum.app_bot_turn_outcome_pre_0266(uuid,text,text,text)','b91adb6e1463ec2720d83fd92b16e77e'),
    ('atum_private.member_disconnect_app_account_owned_pre_0266(uuid,uuid,uuid)','bc2e7d20c7a73ae8a525aa4f2ee2c3b4'),
    ('atum.member_disconnect_app_account_pre_0266(uuid,uuid)','7971eeab3b532db78a74d0ba37ac1507'),
    ('atum.matrix_member_disconnect_app_account_pre_0266(uuid,uuid)','c4531249e452455ffdfdbdce8877b9d8'),
    ('atum_private.issue_app_launch_code_owned_pre_0266(uuid,uuid,uuid,text,integer,text,text,text)','4d7841a0a7efc4c077cc306b4df71db1'),
    ('atum.issue_app_launch_code_pre_0266(uuid,uuid,text,integer,text,text,text)','c33a1dc7f69449df10392e555b75de39'),
    ('atum.matrix_issue_app_launch_code_pre_0266(uuid,uuid,text,integer,text,text,text)','ccb8bec16c7f30b66ed5d67ba04d4599'),
    ('atum.matrix_issue_app_launch_code_for_version_pre_0266(uuid,uuid,uuid,text,integer,text,text,text)','f462844e4511c8342b4ce70f53c64470'),
    ('atum_private.guard_connected_app_launch_pre_0266()','6d0f1aa1dc49ee3ab298f20f9bd8ed61'),
    ('atum.redeem_app_launch_code_pre_0266(uuid,text,uuid,text)','42b0c2b02b9d50376da2161df7d79e34'),
    ('atum.app_launch_session_authorized_pre_0266(uuid,uuid)','d001f118e094e9eccd516c0e9144eb8f')
  ) expected(signature,digest) loop
    select md5(prosrc) into actual from pg_proc where oid=to_regprocedure(target.signature);
    if actual is distinct from target.digest then
      raise exception 'unsafe_0266_rollback: predecessor alias changed % (%)',target.signature,coalesce(actual,'missing');
    end if;
  end loop;

  if (select md5(pg_get_constraintdef(oid)) from pg_constraint
      where conrelid='atum_private.app_bots'::regclass and conname='app_bots_direct_profile_check')
      is distinct from '43cbf973cefce6e18242080648082474'
    or (select md5(pg_get_constraintdef(oid)) from pg_constraint
      where conrelid='atum_private.app_bots'::regclass and conname='app_bots_guest_profile_check')
      is distinct from 'a12895a167d9a87708e8c7619becc2db'
    or (select md5(pg_get_constraintdef(oid)) from pg_constraint
      where conrelid='atum_private.app_bot_turns'::regclass and conname='app_bot_turns_profile_check')
      is distinct from 'e5258fce268d218fa51e8331df6299ec'
    or (select md5(pg_get_constraintdef(oid)) from pg_constraint
      where conrelid='atum_private.app_bot_turns'::regclass and conname='app_bot_turns_room_profile_check')
      is distinct from 'a64b3cd3d8cdfc88abb4f91be02cb35c'
    or (select md5(pg_get_constraintdef(oid)) from pg_constraint
      where conrelid='atum_private.app_bot_turns'::regclass and conname='app_bot_turns_v2_authority_check')
      is distinct from 'd4986dbd1f597f4515b804c3c6e73537'
    or (select md5(pg_get_constraintdef(oid)) from pg_constraint
      where conrelid='atum_private.app_bot_turns'::regclass and conname='app_bot_turns_outcome_code_check')
      is distinct from '96bfbb127126c4c0f480b73f568d9eed'
    or (select md5(pg_get_constraintdef(oid)) from pg_constraint
      where conrelid='atum.app_launch_codes'::regclass and conname='app_launch_codes_guest_consent_check')
      is distinct from '8956c00bc57f2d4adda161ac2edd4e8e' then
    raise exception 'unsafe_0266_rollback: 0266 constraints changed';
  end if;
  if not exists(select 1 from information_schema.columns where table_schema='atum_private' and table_name='app_bots' and column_name='guest_enabled')
    or not exists(select 1 from information_schema.columns where table_schema='atum_private' and table_name='app_bot_turns' and column_name='authority')
    or not exists(select 1 from information_schema.columns where table_schema='atum_private' and table_name='app_bot_turns' and column_name='guest_consent_at')
    or not exists(select 1 from information_schema.columns where table_schema='atum' and table_name='app_launch_codes' and column_name='guest_consent_at') then
    raise exception 'unsafe_0266_rollback: 0266 columns changed';
  end if;

  if exists(select 1 from atum_private.app_bot_turns
      where profile='atum.turn-memory/2' or authority is not null or guest_consent_at is not null)
    or exists(select 1 from atum.app_launch_codes where guest_consent_at is not null)
    or exists(select 1 from atum_private.app_bot_consents where app_id=skinexa)
    or exists(select 1 from atum.app_subjects where app_id=skinexa)
    or exists(select 1 from atum.app_installations where app_id=skinexa)
    or exists(select 1 from atum_private.app_bots where guest_enabled and app_id<>skinexa) then
    raise exception '0266 rollback refused: durable guest/v2 authority exists';
  end if;

  select count(*)=1 and bool_and(
    app.slug='skinexa' and app.display_name='Skinexa' and app.verification_tier='unverified'
    and app.status='disabled' and app.active_version_id is null and app.launch_policy='disabled'
    and not app.connection_required and app.room_context_profile is null and app.room_avatar=''
    and app.advisory_context_profile is null and app.created_at=app.updated_at and app.created_at=app.disabled_at
    and app.disabled_reason='operator_disabled'
  ) into pristine from atum.apps app where app.id=skinexa;
  if not coalesce(pristine,false) then raise exception '0266 rollback refused: candidate app is not pristine'; end if;
  select count(*)=1 and bool_and(kind='app' and state='active') into pristine
    from atum.principals where id=skinexa_principal;
  if not coalesce(pristine,false) then raise exception '0266 rollback refused: candidate principal is not pristine'; end if;
  select count(*)=1 and bool_and(
    slug='skinexa' and principal=skinexa_principal and handle='skinexa_bot' and display_name='Exa'
    and avatar_path='/specialists/skinexa-logo.svg'
    and avatar_sha256='f2faeee5d710a8708c39933c1b65749ee902a07c12de994e2e7fbf84b32709f6'
    and direct_profile='atum.turn-memory/2' and group_profile='atum.turn-room/1'
    and not groups_enabled and guest_enabled and not retrieval_enabled and disclosure_version=1
    and open_route='chat' and purchase_route='chat' and state='paused' and device_generation=1
    and issuer is null and mas_user is null and matrix_user is null
    and lease_holder is null and lease_expires_at is null and lease_fence=0
    and session_state='none' and session_id is null and session_expires_at is null
    and session_operation_id is null and session_begun_at is null and session_fence=0
    and cardinality(acceptance_principals)=0 and created_at=updated_at
  ) into pristine from atum_private.app_bots where app_id=skinexa;
  if not coalesce(pristine,false) then raise exception '0266 rollback refused: candidate bot is not pristine'; end if;
  select count(*)=1 and bool_and(generation=1 and device_id='ATUM_APP_BOT_SKINEXA_1'
      and ed25519 is null and curve25519 is null and published_at is null and retired_at is null)
    into pristine from atum_private.app_bot_devices where app_id=skinexa;
  if not coalesce(pristine,false) then raise exception '0266 rollback refused: candidate device is not pristine'; end if;

  for reference in
    select n.nspname schema_name,c.relname table_name,a.attname column_name
    from pg_constraint k join pg_class c on c.oid=k.conrelid join pg_namespace n on n.oid=c.relnamespace
    join lateral unnest(k.conkey) with ordinality key(attnum,position) on true
    join pg_attribute a on a.attrelid=c.oid and a.attnum=key.attnum
    where k.contype='f' and k.confrelid='atum.apps'::regclass and cardinality(k.conkey)=1
      and not (n.nspname='atum_private' and c.relname='app_bots')
  loop
    execute format('select exists(select 1 from %I.%I where %I=$1)',
      reference.schema_name,reference.table_name,reference.column_name) into referenced using skinexa;
    if referenced then
      raise exception '0266 rollback refused: candidate app referenced by %.%',reference.schema_name,reference.table_name;
    end if;
  end loop;
  for reference in
    select n.nspname schema_name,c.relname table_name,a.attname column_name
    from pg_constraint k join pg_class c on c.oid=k.conrelid join pg_namespace n on n.oid=c.relnamespace
    join lateral unnest(k.conkey) with ordinality key(attnum,position) on true
    join pg_attribute a on a.attrelid=c.oid and a.attnum=key.attnum
    where k.contype='f' and k.confrelid='atum.principals'::regclass and cardinality(k.conkey)=1
      and not (n.nspname='atum_private' and c.relname='app_bots')
  loop
    execute format('select exists(select 1 from %I.%I where %I=$1)',
      reference.schema_name,reference.table_name,reference.column_name) into referenced using skinexa_principal;
    if referenced then
      raise exception '0266 rollback refused: candidate principal referenced by %.%',reference.schema_name,reference.table_name;
    end if;
  end loop;

  delete from atum_private.app_bot_devices where app_id=skinexa;
  delete from atum_private.app_bots where app_id=skinexa;
  delete from atum.principals where id=skinexa_principal;
  delete from atum.apps where id=skinexa;

  execute 'drop trigger app_bot_turn_guard on atum_private.app_bot_turns';
  execute 'drop trigger app_launch_codes_connected_authority on atum.app_launch_codes';
  foreach signature in array array[
    'atum.app_bot_consent(uuid,text,integer,text)','atum.app_bot_consent(uuid,text,integer,text,text)',
    'atum.member_disconnect_app_account(uuid,uuid)','atum.matrix_member_disconnect_app_account(uuid,uuid)',
    'atum.issue_app_launch_code(uuid,uuid,text,integer,text,text,text)',
    'atum.matrix_issue_app_launch_code(uuid,uuid,text,integer,text,text,text)',
    'atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text)',
    'atum.redeem_app_launch_code(uuid,text,uuid,text)','atum.app_launch_session_authorized(uuid,uuid)',
    'atum.app_bot_host_bots(uuid,text)','atum.app_bot_catalog(uuid)','atum.app_bot_status(uuid,text)',
    'atum.app_bot_provision(text,text,text,text)',
    'atum.app_bot_turn_begin(uuid,text,text,uuid,text,text,timestamptz,text,text,text,text,integer,text,text,text,bytea)',
    'atum.app_bot_turn_attempt_begin(uuid,text,text,uuid,uuid,text)','atum.app_bot_turn_outcome(uuid,text,text,text)',
    'atum_private.app_bot_turn_grant(atum_private.app_bot_turns,atum_private.app_bots)',
    'atum_private.app_bot_turn_guard()','atum_private.app_bot_consent_accept(uuid,text,integer,text,text)',
    'atum_private.member_disconnect_app_account_owned(uuid,uuid,uuid)',
    'atum_private.issue_app_launch_code_owned(uuid,uuid,uuid,text,integer,text,text,text)',
    'atum_private.guard_connected_app_launch()',
    'atum_private.app_bot_consent_microseconds(timestamptz)',
    'atum_private.app_bot_v2_conversation_id(bytea,text,uuid,uuid,uuid,timestamptz,integer)',
    'atum_private.app_bot_envelope_fingerprint_v2(uuid,uuid,text,uuid,text,integer,text,text,uuid)',
    'atum_private.app_bot_guest_authority_is_current(uuid,uuid,uuid,uuid,text,timestamptz)'
  ] loop
    execute 'drop function '||signature;
  end loop;

  execute 'alter table atum.app_launch_codes drop constraint app_launch_codes_guest_consent_check, drop column guest_consent_at';
  execute 'alter table atum_private.app_bot_turns drop constraint app_bot_turns_v2_authority_check,
    drop constraint app_bot_turns_room_profile_check,drop constraint app_bot_turns_profile_check,
    drop constraint app_bot_turns_outcome_code_check';
  execute 'alter table atum_private.app_bot_turns
    add constraint app_bot_turns_profile_check check (profile in (''atum.turn-memory/1'',''atum.turn-room/1'')),
    add constraint app_bot_turns_outcome_code_check check (outcome_code is null or outcome_code in (
      ''reply'',''needs_setup'',''link_pending'',''sent_before_link'',''missed_while_offline'',''rate_limited'',
      ''groups_unavailable'',''app_unavailable'',''needs_intake'',''allowance_exhausted'',''busy'',
      ''superseded'',''outcome_unknown'',''app_timeout'',''conflict'',''unsupported_content'',
      ''message_too_long'',''cannot_read'',''notice_throttled'')),
    add constraint app_bot_turns_check2 check ((room_kind=''direct'')=(profile=''atum.turn-memory/1'')),
    drop column authority,drop column guest_consent_at';
  execute 'alter table atum_private.app_bots drop constraint app_bots_guest_profile_check,
    drop constraint app_bots_direct_profile_check,
    add constraint app_bots_direct_profile_check check (direct_profile=''atum.turn-memory/1''),
    drop column guest_enabled';

  execute 'alter function atum_private.app_bot_turn_grant_pre_0266(atum_private.app_bot_turns,atum_private.app_bots) rename to app_bot_turn_grant';
  execute 'alter function atum_private.app_bot_turn_guard_pre_0266() rename to app_bot_turn_guard';
  execute 'alter function atum.app_bot_host_bots_pre_0266(uuid,text) rename to app_bot_host_bots';
  execute 'alter function atum.app_bot_catalog_pre_0266(uuid) rename to app_bot_catalog';
  execute 'alter function atum.app_bot_status_pre_0266(uuid,text) rename to app_bot_status';
  execute 'alter function atum.app_bot_consent_pre_0266(uuid,text,integer,text) rename to app_bot_consent';
  execute 'alter function atum.app_bot_consent_pre_0266(uuid,text,integer,text,text) rename to app_bot_consent';
  execute 'alter function atum.app_bot_provision_pre_0266(text,text,text,text) rename to app_bot_provision';
  execute 'alter function atum.app_bot_turn_begin_pre_0266(uuid,text,text,uuid,text,text,timestamptz,text,text,text,text,integer,text,text,text,bytea) rename to app_bot_turn_begin';
  execute 'alter function atum.app_bot_turn_attempt_begin_pre_0266(uuid,text,text,uuid,uuid,text) rename to app_bot_turn_attempt_begin';
  execute 'alter function atum.app_bot_turn_outcome_pre_0266(uuid,text,text,text) rename to app_bot_turn_outcome';
  execute 'alter function atum_private.member_disconnect_app_account_owned_pre_0266(uuid,uuid,uuid) rename to member_disconnect_app_account_owned';
  execute 'alter function atum.member_disconnect_app_account_pre_0266(uuid,uuid) rename to member_disconnect_app_account';
  execute 'alter function atum.matrix_member_disconnect_app_account_pre_0266(uuid,uuid) rename to matrix_member_disconnect_app_account';
  execute 'alter function atum_private.issue_app_launch_code_owned_pre_0266(uuid,uuid,uuid,text,integer,text,text,text) rename to issue_app_launch_code_owned';
  execute 'alter function atum.issue_app_launch_code_pre_0266(uuid,uuid,text,integer,text,text,text) rename to issue_app_launch_code';
  execute 'alter function atum.matrix_issue_app_launch_code_pre_0266(uuid,uuid,text,integer,text,text,text) rename to matrix_issue_app_launch_code';
  execute 'alter function atum.matrix_issue_app_launch_code_for_version_pre_0266(uuid,uuid,uuid,text,integer,text,text,text) rename to matrix_issue_app_launch_code_for_version';
  execute 'alter function atum_private.guard_connected_app_launch_pre_0266() rename to guard_connected_app_launch';
  execute 'alter function atum.redeem_app_launch_code_pre_0266(uuid,text,uuid,text) rename to redeem_app_launch_code';
  execute 'alter function atum.app_launch_session_authorized_pre_0266(uuid,uuid) rename to app_launch_session_authorized';

  execute 'grant execute on function atum.app_bot_host_bots(uuid,text),atum.app_bot_catalog(uuid),
    atum.app_bot_status(uuid,text),atum.app_bot_consent(uuid,text,integer,text),
    atum.app_bot_consent(uuid,text,integer,text,text),atum.app_bot_provision(text,text,text,text),
    atum.app_bot_turn_begin(uuid,text,text,uuid,text,text,timestamptz,text,text,text,text,integer,text,text,text,bytea),
    atum.app_bot_turn_attempt_begin(uuid,text,text,uuid,uuid,text),atum.app_bot_turn_outcome(uuid,text,text,text),
    atum.member_disconnect_app_account(uuid,uuid),atum.matrix_member_disconnect_app_account(uuid,uuid),
    atum.issue_app_launch_code(uuid,uuid,text,integer,text,text,text),
    atum.matrix_issue_app_launch_code(uuid,uuid,text,integer,text,text,text),
    atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text),
    atum.redeem_app_launch_code(uuid,text,uuid,text),atum.app_launch_session_authorized(uuid,uuid) to service_role';
  execute 'create trigger app_bot_turn_guard before update on atum_private.app_bot_turns
    for each row execute function atum_private.app_bot_turn_guard()';
  execute 'create trigger app_launch_codes_connected_authority before insert on atum.app_launch_codes
    for each row execute function atum_private.guard_connected_app_launch()';

  if exists(select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace
      where p.proname like '%\_pre\_0266' escape '\' and n.nspname in ('atum','atum_private'))
    or exists(select 1 from information_schema.columns
      where table_schema='atum_private' and table_name='app_bots' and column_name='guest_enabled')
    or to_regprocedure('atum_private.app_bot_consent_microseconds(timestamptz)') is not null
    or exists(select 1 from atum.apps where id=skinexa)
    or exists(select 1 from atum.principals where id=skinexa_principal) then
    raise exception 'unsafe_0266_rollback: rollback residue remains';
  end if;
end
$rollback$;

commit;
