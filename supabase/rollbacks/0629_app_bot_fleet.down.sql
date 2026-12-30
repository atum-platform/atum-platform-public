-- Prepared rollback for 0629 (plan section 8, stage S1): restores the exact predecessor bodies of
-- the three functions 0629 redefines, and nothing else.
--   atum.app_bot_host_bots      -> 0315 body (no group_member / notice_code_set keys)
--   atum.app_bot_catalog        -> 0340 body (unbound bots listed again, with a null user_id)
--   atum.bot_api_ingress_admit  -> 0315 body (no state or acceptance-cohort guard)
-- Kept on purpose: the two additive columns and their backfill (the plan keeps them applied in every
-- later rollback), atum.app_bot_enroll (operator-only), and the eligibility predicate with its host
-- RPC, so a deployed Shell eligibility route keeps answering from the same rule and media-rejection
-- notices stay gated. Never run this while a fleet image is serving: a fleet runtime refuses to
-- start without the projected keys (plan section 8, rollback order).
begin;

-- Refuse rather than clobber a successor.
do $$ begin
  if md5((select prosrc from pg_proc where oid='atum.app_bot_host_bots(uuid,text)'::regprocedure))
      is distinct from '55675cb57515cbd0f8c5251ed17e4a02'
    or md5((select prosrc from pg_proc where oid='atum.app_bot_catalog(uuid)'::regprocedure))
      is distinct from 'd111d12c560b22277ec6f92a92d46b79'
    or md5((select prosrc from pg_proc where oid='atum.bot_api_ingress_admit(uuid,text,text,text,text,text,jsonb)'::regprocedure))
      is distinct from '18ee6d991a16e8f5f8b9647c6131d708' then
    raise exception '0629 rollback refused: successor bodies changed';
  end if;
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
  left join atum_private.bot_api_apps api on api.app_id=b.app_id),'[]'::jsonb);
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

commit;
