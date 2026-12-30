-- Rollback for 0628_bot_api_seen_and_chips_signal.sql. Roll this back FIRST, while the 0628 Shell
-- and the 6e29403a app-bots image are still deployed; then roll back the app-bots image, then the
-- Shell (the reverse of the PR's 0627 -> Shell -> image -> 0628 order). The older Shell's strict
-- lease schemas refuse the 0628 claim keys and the `chatChipsSignal` method, so the Shell must
-- never go back below this change while 0628 is applied.
-- Restores the 0626 publish, the 0622 webhook claim and the 0315 outbound claim and lease bodies,
-- drops the signal trigger, retires every `chatChipsSignal` row and restores the 0315 CHECKs.
-- Chips themselves are untouched.
begin;
set local lock_timeout = '10s';

drop trigger if exists bot_api_chat_chips_signal on atum_private.bot_api_chat_chips;
drop function if exists atum_private.bot_api_chat_chips_signal_enqueue();

-- The 0315 CHECKs cannot hold while a signal row exists; signals are disposable wake-ups.
delete from atum_private.bot_api_outbound where method = 'chatChipsSignal';

alter table atum_private.bot_api_outbound drop constraint if exists bot_api_outbound_method_check;
alter table atum_private.bot_api_outbound drop constraint if exists bot_api_outbound_message_presence_check;
alter table atum_private.bot_api_outbound
  add constraint bot_api_outbound_method_check check (method in ('sendMessage', 'sendPhoto', 'sendChatAction'));
alter table atum_private.bot_api_outbound
  add constraint bot_api_outbound_message_presence_check check ((method = 'sendChatAction') = (message is null));

create or replace function atum.bot_api_outbound_publish(p_app uuid,p_bot_id uuid,p_outbound uuid,p_owner text,p_fence bigint,p_outcome text,p_matrix_event_ref text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare r atum_private.bot_api_outbound;effective text;next_at timestamptz;now_at timestamptz:=clock_timestamp();begin
 select * into r from atum_private.bot_api_outbound where app_id=p_app and bot_id=p_bot_id and id=p_outbound for update;
 if not found or r.state<>'leased' or r.lease_owner<>p_owner or r.lease_fence<>p_fence or r.lease_expires_at<=now_at then raise exception 'bot_api_lease_lost' using errcode='PT409';end if;
 if p_outcome not in('confirmed','unknown','failed','access_revoked') or (case when r.method='sendChatAction' then p_matrix_event_ref is not null
  else (p_outcome='confirmed')<>(p_matrix_event_ref is not null) end) then raise exception 'bot_api_invalid' using errcode='22023';end if;
 effective:=case when r.method='sendChatAction' and p_outcome='unknown' then 'failed'
  when p_outcome='unknown' and r.attempt>=8 then 'failed' else p_outcome end;
 if effective='unknown' then next_at:=now_at+case when r.attempt=1 then interval '1 second' when r.attempt=2 then interval '5 seconds'
  when r.attempt=3 then interval '30 seconds' when r.attempt=4 then interval '2 minutes' else interval '10 minutes' end;end if;
 update atum_private.bot_api_outbound set state=effective,matrix_event_ref=p_matrix_event_ref,next_attempt_at=coalesce(next_at,next_attempt_at),
  lease_owner=null,lease_expires_at=null,updated_at=now_at where id=r.id;
 return jsonb_strip_nulls(jsonb_build_object('state',effective,'message_id',r.message_id));end $$;

create or replace function atum.bot_api_webhook_claim(
  p_app uuid,
  p_lease_owner text,
  p_limit integer default 8
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.bot_api_apps;
  w atum_private.bot_api_webhooks;
  r atum_private.bot_api_deliveries;
  items jsonb := '[]';
  effective_limit integer;
  allowed_hosts text[];
begin
  a := atum_private.bot_api_app(p_app);
  if coalesce(octet_length(p_lease_owner), 0) not between 1 and 128 or p_limit not between 1 and 8 then
    raise exception 'bot_api_invalid' using errcode = '22023';
  end if;
  allowed_hosts := atum_private.bot_api_webhook_allowed_hosts(p_app);
  if cardinality(allowed_hosts) = 0 then return items; end if;
  select * into w from atum_private.bot_api_webhooks where app_id = p_app;
  if not found or w.url is null or w.paused_at is not null then return items; end if;
  effective_limit := least(p_limit, w.max_connections);

  update atum_private.bot_api_deliveries
  set state = 'retry', lease_owner = null, lease_expires_at = null,
      next_attempt_at = clock_timestamp(), updated_at = clock_timestamp()
  where app_id = p_app and state = 'leased' and lease_expires_at <= clock_timestamp();

  for r in
    select d.*
    from atum_private.bot_api_deliveries d
    join atum_private.bot_api_admissions adm on adm.id = d.admission_id
    where d.app_id = p_app
      and d.state in ('pending', 'retry')
      and d.next_attempt_at <= clock_timestamp()
      and (adm.source_kind <> 'chip_dismiss' or 'chip_dismiss' = any(w.allowed_updates))
      and not exists (
        select 1
        from atum_private.bot_api_deliveries h
        join atum_private.bot_api_admissions hadm on hadm.id = h.admission_id
        where h.app_id = d.app_id
          and h.chat_id = d.chat_id
          and h.update_id < d.update_id
          and h.state in ('pending', 'retry', 'leased', 'paused')
          -- Message FIFO and chip_dismiss FIFO are strictly isolated per chat.
          and ((adm.source_kind = 'chip_dismiss') = (hadm.source_kind = 'chip_dismiss'))
      )
    order by d.update_id
    for update of d skip locked
    limit effective_limit
  loop
    update atum_private.bot_api_deliveries
    set state = 'leased',
        attempt = attempt + 1,
        failure_started_at = coalesce(failure_started_at, clock_timestamp()),
        lease_owner = p_lease_owner,
        lease_fence = lease_fence + 1,
        lease_expires_at = clock_timestamp() + interval '30 seconds',
        updated_at = clock_timestamp()
    where delivery_id = r.delivery_id
    returning * into r;
    items := items || jsonb_build_array(jsonb_build_object(
      'delivery_id', r.delivery_id,
      'app_id', r.app_id,
      'bot_id', a.bot_id,
      'chat_id', r.chat_id,
      'update_id', r.update_id,
      'config_epoch', r.config_epoch,
      'lease_owner', r.lease_owner,
      'lease_fence', r.lease_fence,
      'lease_expires_at', r.lease_expires_at,
      'attempt', r.attempt,
      'endpoint', w.url,
      'allowed_hosts', allowed_hosts,
      'secret_token', w.secret_token,
      'exact_body', r.exact_body,
      'exact_body_sha256', r.exact_body_sha256
    ));
  end loop;
  return items;
end $$;


-- 0315 outbound single lease and batch claim, byte-for-byte.
create or replace function atum.bot_api_outbound_lease(p_app uuid,p_outbound uuid,p_owner text) returns jsonb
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

create or replace function atum.bot_api_outbound_claim(p_app uuid,p_owner text,p_limit integer default 25) returns jsonb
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

commit;
