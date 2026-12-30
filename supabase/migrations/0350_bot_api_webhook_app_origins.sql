-- 0350: bind Bot API webhook configuration and host delivery to the active app-version origin.
--
-- App behavior stays data-driven: no app slug appears here. The active, approved, conformant remote
-- app version already declares its runtime_base_url; this migration projects that origin's exact
-- hostname into webhook leases and refuses new endpoint writes outside that set.
begin;
set local lock_timeout='5s';

do $$ begin
  if to_regclass('atum.app_versions') is null
    or to_regclass('atum_private.bot_api_apps') is null
    or to_regprocedure('atum.bot_api_webhook_set(uuid,bigint,text,text,text[],boolean,integer)') is null
    or to_regprocedure('atum.bot_api_webhook_claim(uuid,text,integer)') is null then
    raise exception '0350 refused: app catalog or Bot API predecessors are absent';
  end if;
end $$;

create function atum_private.bot_api_webhook_allowed_hosts(p_app uuid) returns text[]
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  with declared as (
    select lower(split_part(split_part(v.runtime_base_url,'://',2),'/',1)) as authority
    from atum.apps a
    join atum.app_versions v on v.id=a.active_version_id and v.app_id=a.id
    where a.id=p_app and a.status='active' and v.status='approved'
      and v.conformance_status='passed' and v.runtime_kind='remote'
      and v.runtime_base_url like 'https://%'
  ), normalized as (
    select case when authority~':443$' then left(authority,length(authority)-4) else authority end as hostname
    from declared where authority!~':[0-9]+$' or authority~':443$'
  )
  select coalesce(array_agg(distinct hostname order by hostname),'{}'::text[])
  from normalized
  where hostname~'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$'
    and octet_length(hostname)<=253
$$;

create or replace function atum.bot_api_webhook_set(p_app uuid,p_expected_epoch bigint,p_url text,p_secret_token text,p_allowed_updates text[],p_drop_pending boolean default false,p_max_connections integer default 8) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare a atum_private.bot_api_apps;dropped bigint:=0;resumed boolean:=false;new_epoch bigint;endpoint_host text;allowed_hosts text[];begin
 a:=atum_private.bot_api_app(p_app);if a.config_epoch<>p_expected_epoch then raise exception 'bot_api_stale_epoch' using errcode='PT409';end if;
 if (p_url is null)<>(p_secret_token is null) or p_allowed_updates is distinct from array['message']::text[] or p_max_connections is null
  or p_max_connections not between 1 and 8 or p_drop_pending is null then raise exception 'bot_api_invalid' using errcode='22023';end if;
 if p_url is not null then
  if p_url!~'^https://[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?(?:/[^#]*)?$'
    or p_secret_token!~'^[A-Za-z0-9_-]+$' or char_length(p_secret_token) not between 1 and 256 then raise exception 'bot_api_invalid' using errcode='22023';end if;
  endpoint_host:=lower(split_part(split_part(p_url,'://',2),'/',1));allowed_hosts:=atum_private.bot_api_webhook_allowed_hosts(p_app);
  if endpoint_host<>all(allowed_hosts) then raise exception 'bot_api_webhook_url_denied' using errcode='22023';end if;
 end if;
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

create or replace function atum.bot_api_webhook_claim(p_app uuid,p_lease_owner text,p_limit integer default 8) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare a atum_private.bot_api_apps;w atum_private.bot_api_webhooks;r atum_private.bot_api_deliveries;items jsonb:='[]';effective_limit integer;allowed_hosts text[];begin
 a:=atum_private.bot_api_app(p_app);if coalesce(octet_length(p_lease_owner),0) not between 1 and 128 or p_limit not between 1 and 8 then raise exception 'bot_api_invalid' using errcode='22023';end if;
 allowed_hosts:=atum_private.bot_api_webhook_allowed_hosts(p_app);if cardinality(allowed_hosts)=0 then return items;end if;
 select * into w from atum_private.bot_api_webhooks where app_id=p_app;if not found or w.url is null or w.paused_at is not null then return items;end if;effective_limit:=least(p_limit,w.max_connections);
 update atum_private.bot_api_deliveries set state='retry',lease_owner=null,lease_expires_at=null,next_attempt_at=clock_timestamp(),updated_at=clock_timestamp() where app_id=p_app and state='leased' and lease_expires_at<=clock_timestamp();
 for r in select d.* from atum_private.bot_api_deliveries d where d.app_id=p_app and d.state in('pending','retry') and d.next_attempt_at<=clock_timestamp()
  and not exists(select 1 from atum_private.bot_api_deliveries h where h.app_id=d.app_id and h.chat_id=d.chat_id and h.update_id<d.update_id and h.state in('pending','retry','leased','paused'))
  order by d.update_id for update skip locked limit effective_limit loop
  update atum_private.bot_api_deliveries set state='leased',attempt=attempt+1,failure_started_at=coalesce(failure_started_at,clock_timestamp()),lease_owner=p_lease_owner,lease_fence=lease_fence+1,lease_expires_at=clock_timestamp()+interval '30 seconds',updated_at=clock_timestamp() where delivery_id=r.delivery_id returning * into r;
  items:=items||jsonb_build_array(jsonb_build_object('delivery_id',r.delivery_id,'app_id',r.app_id,'bot_id',a.bot_id,'chat_id',r.chat_id,'update_id',r.update_id,'config_epoch',r.config_epoch,'lease_owner',r.lease_owner,'lease_fence',r.lease_fence,'lease_expires_at',r.lease_expires_at,'attempt',r.attempt,'endpoint',w.url,'allowed_hosts',allowed_hosts,'secret_token',w.secret_token,'exact_body',r.exact_body,'exact_body_sha256',r.exact_body_sha256));
 end loop;return items;end $$;

revoke all on function atum_private.bot_api_webhook_allowed_hosts(uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.bot_api_webhook_set(uuid,bigint,text,text,text[],boolean,integer),
  atum.bot_api_webhook_claim(uuid,text,integer) from public,anon,authenticated;
grant execute on function atum.bot_api_webhook_set(uuid,bigint,text,text,text[],boolean,integer),
  atum.bot_api_webhook_claim(uuid,text,integer) to service_role;

commit;
