-- 0629: Matrix bot fleet, workstream A (plug-and-play slice 2).
-- Plan: docs/plans/plug-and-play-slice2-bot-fleet.md sections 4.3, 4.4, 4.9 and 4.11.
--
-- 1. Two declared policy columns on atum_private.app_bots. `group_member` replaces every
--    `slug === 'moon'` group test in the controller; `notice_code_set` selects the notice-code pair
--    (`generic` or the frozen v1 `v1_named` pair) instead of `slug === 'andy'`. Backfilled so each
--    existing bot behaves exactly as today: Moon is the only group member, Andy the only v1_named.
-- 2. Skinexa's seed display name "Exa" becomes "Skinexa" (production already holds "Skinexa").
-- 3. atum.app_bot_enroll: operator enrollment of a new bot (direct-only, generic codes).
-- 4. Three redefinitions, each its exact predecessor body plus one change, behind a predecessor-hash
--    check (the 0340 pattern):
--    - atum.app_bot_host_bots (0315): projects `group_member` and `notice_code_set`.
--    - atum.app_bot_catalog (0340): leaves out a bot whose Matrix identity is not bound yet, the rule
--      start-chat already applies (0287). Neither new field is public.
--    - atum.bot_api_ingress_admit (0315): refuses a bot that is neither active nor in acceptance
--      (`bot_disabled`) and, in acceptance, a sender outside the named cohort
--      (`bot_api_sender_not_admitted`), before any pairwise ID, update ID or admission row. An
--      existing admission is still returned as a duplicate in every state.
-- 5. One private eligibility predicate shared by admission and the host eligibility RPC.
--
-- Client trust: every new column, function and grant is server-owned; no anon/authenticated grant.
-- The Shell that maps both refusal names to 403 (stage S0) ships before this migration.
-- Rollback: supabase/rollbacks/0629_app_bot_fleet.down.sql restores the three predecessor bodies.
-- The two columns are additive and stay applied; re-running this file after that rollback re-applies
-- the three bodies (column adds are `if not exists`, new functions `create or replace`).
begin;

do $$ begin
  if to_regclass('atum_private.app_bots') is null or to_regclass('atum_private.bot_api_apps') is null
    or to_regclass('atum_private.human_matrix_users') is null
    or to_regprocedure('atum.app_bot_host_bots(uuid,text)') is null
    or to_regprocedure('atum.app_bot_catalog(uuid)') is null
    or to_regprocedure('atum.bot_api_ingress_admit(uuid,text,text,text,text,text,jsonb)') is null then
    raise exception '0629 refused: app-bot and Bot API predecessors are absent';
  end if;
  if md5((select prosrc from pg_proc where oid='atum.app_bot_host_bots(uuid,text)'::regprocedure))
      is distinct from '38a6bf1887468aef9969cdc7e3519c2a'
    or md5((select prosrc from pg_proc where oid='atum.app_bot_catalog(uuid)'::regprocedure))
      is distinct from '2d9472bf48fe8bb4636228cb61dd56bd'
    or md5((select prosrc from pg_proc where oid='atum.bot_api_ingress_admit(uuid,text,text,text,text,text,jsonb)'::regprocedure))
      is distinct from '646b681fe07286c2915dbf07987fbdc4' then
    raise exception '0629 refused: predecessor bodies changed';
  end if;
end $$;

alter table atum_private.app_bots
  add column if not exists group_member boolean not null default false,
  add column if not exists notice_code_set text not null default 'generic'
    constraint app_bots_notice_code_set_check check (notice_code_set in ('generic','v1_named'));

-- Seed data, like 0185 and 0266. Every other row, the dormant Bot API Canary included, keeps the
-- defaults (false, generic).
update atum_private.app_bots set group_member=true where slug='moon';
update atum_private.app_bots set notice_code_set='v1_named' where slug='andy';
update atum_private.app_bots set display_name='Skinexa' where slug='skinexa' and display_name='Exa';

-- Operator enrollment of a new bot for an existing atum.apps row. Slug and display name come from
-- that row; the operator supplies configuration only. Principal, identity, state, device generation
-- and both declared policy fields are server-owned: a new bot is always direct-only and `generic`.
create or replace function atum.app_bot_enroll(p_operator text,p_app uuid,p_avatar_path text,p_avatar_sha256 text,
  p_disclosure_version integer,p_purchase_route text,p_guest_enabled boolean) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare x atum.apps; b atum_private.app_bots; v_principal uuid;
begin
  if p_operator is null or p_app is null or p_guest_enabled is null
    or p_avatar_path is null or p_avatar_path !~ '^/[A-Za-z0-9][A-Za-z0-9._/-]{0,254}$'
    or position('..' in p_avatar_path)>0 or position('//' in p_avatar_path)>0
    or p_avatar_sha256 is null or p_avatar_sha256 !~ '^[a-f0-9]{64}$'
    or p_disclosure_version is null or p_disclosure_version<1
    or p_purchase_route is null or p_purchase_route not in ('chat','top-up','purchase') then
    raise exception 'app_bot_invalid' using errcode='22023';
  end if;
  select * into x from atum.apps where id=p_app for update;
  if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  -- The bot handle is <slug>_bot (0185 handle check): two or more characters and no hyphen.
  if x.slug !~ '^[a-z][a-z0-9]{1,62}$' then raise exception 'app_bot_invalid' using errcode='22023'; end if;
  select * into b from atum_private.app_bots where app_id=p_app;
  if found then
    if b.slug<>x.slug or b.avatar_path<>p_avatar_path or b.avatar_sha256<>p_avatar_sha256
      or b.disclosure_version<>p_disclosure_version or b.purchase_route<>p_purchase_route
      or b.guest_enabled<>p_guest_enabled then
      raise exception 'app_bot_enroll_conflict' using errcode='PT409';
    end if;
  else
    if exists(select 1 from atum_private.app_bots where slug=x.slug or handle=x.slug||'_bot') then
      raise exception 'app_bot_enroll_conflict' using errcode='PT409';
    end if;
    v_principal:=gen_random_uuid();
    insert into atum.principals(id,kind) values(v_principal,'app');
    insert into atum_private.app_bots(app_id,slug,principal,handle,display_name,avatar_path,avatar_sha256,
      direct_profile,group_profile,groups_enabled,guest_enabled,disclosure_version,open_route,purchase_route,
      state,group_member,notice_code_set)
    values(x.id,x.slug,v_principal,x.slug||'_bot',x.display_name,p_avatar_path,p_avatar_sha256,
      case when p_guest_enabled then 'atum.turn-memory/2' else 'atum.turn-memory/1' end,'atum.turn-room/1',
      false,p_guest_enabled,p_disclosure_version,'chat',p_purchase_route,'provisioning',false,'generic')
    returning * into b;
    insert into atum_private.app_bot_devices(app_id,generation,device_id)
    values(b.app_id,1,'ATUM_APP_BOT_'||upper(b.slug)||'_1');
  end if;
  return jsonb_build_object('app_id',b.app_id,'slug',b.slug,'principal',b.principal,'handle',b.handle,
    'device_id','ATUM_APP_BOT_'||upper(b.slug)||'_1');
end $$;

-- The single sender-eligibility predicate for Bot API admission (section 4.11). Same mapping as
-- legacy turn-begin (0266): the sender's Matrix ID resolves through human_matrix_users to an active
-- human principal that is neither an agent nor a company-room service. An active bot admits every
-- sender; an acceptance bot admits only its named principals; any other state admits nobody.
create or replace function atum_private.bot_api_sender_eligible(p_bot uuid,p_sender_principal_ref text) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select coalesce((select case b.state
      when 'active' then true
      when 'acceptance' then exists(select 1 from atum_private.human_matrix_users h
        join atum.principals p on p.id=h.principal and p.kind='human' and p.state='active'
        where h.matrix_user=p_sender_principal_ref and h.principal=any(b.acceptance_principals)
          and not exists(select 1 from atum.matrix_agents m where m.principal=h.principal)
          and not exists(select 1 from atum_private.company_room_services s where s.principal=h.principal))
      else false end
    from atum_private.app_bots b where b.app_id=p_bot),false)
$$;

-- Read-only host RPC over the same predicate, reached only through the authenticated host route
-- (`POST /bots/<slug>/bot-api/ingress/eligibility`). The controller asks it before every
-- media-rejection notice and sends the notice only on an explicit true.
create or replace function atum.bot_api_sender_eligible(p_app uuid,p_sender_principal_ref text) returns boolean
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
begin
  if coalesce(octet_length(p_sender_principal_ref),0) not between 1 and 1024 then
    raise exception 'bot_api_invalid' using errcode='22023';
  end if;
  return coalesce((select atum_private.bot_api_sender_eligible(a.bot_id,p_sender_principal_ref)
    from atum_private.bot_api_apps a where a.app_id=p_app),false);
end $$;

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
      'group_member',b.group_member,'notice_code_set',b.notice_code_set,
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
    'guest_enabled',b.guest_enabled,'direct_profile',b.direct_profile,
    'transport_mode',coalesce(api.transport_mode,'legacy_turn')
  ) order by b.slug)
  from atum_private.app_bots b
  join atum_private.app_bot_devices d on d.app_id=b.app_id and d.generation=b.device_generation
  left join atum_private.app_bot_consents c on c.app_id=b.app_id and c.principal=p_principal
  left join atum_private.bot_api_apps api on api.app_id=b.app_id
  where b.matrix_user is not null),'[]'::jsonb);
end $$;

create or replace function atum.bot_api_ingress_admit(p_app uuid,p_source_transport text,p_room_ref text,p_event_ref text,p_source_kind text,p_admitted_room_ref text,p_draft jsonb) returns jsonb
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
 if not exists(select 1 from atum_private.app_bots b where b.app_id=a.bot_id and b.state in('active','acceptance')) then raise exception 'bot_disabled' using errcode='42501';end if;
 if not atum_private.bot_api_sender_eligible(a.bot_id,p_draft->>'sender_principal_ref') then raise exception 'bot_api_sender_not_admitted' using errcode='42501';end if;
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

revoke all on function atum_private.bot_api_sender_eligible(uuid,text)
  from public,anon,authenticated,service_role;
revoke all on function atum.app_bot_enroll(text,uuid,text,text,integer,text,boolean),
  atum.bot_api_sender_eligible(uuid,text),atum.app_bot_host_bots(uuid,text),atum.app_bot_catalog(uuid),
  atum.bot_api_ingress_admit(uuid,text,text,text,text,text,jsonb)
  from public,anon,authenticated;
grant execute on function atum.app_bot_enroll(text,uuid,text,text,integer,text,boolean),
  atum.bot_api_sender_eligible(uuid,text),atum.app_bot_host_bots(uuid,text),atum.app_bot_catalog(uuid),
  atum.bot_api_ingress_admit(uuid,text,text,text,text,text,jsonb)
  to service_role;

commit;
