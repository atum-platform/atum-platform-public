-- 0628_bot_api_seen_and_chips_signal.sql
-- Two app-bot engine commands from the public Desktop SDK (atum-desktop 6e29403a, PR #339/#340)
-- need platform data. App-agnostic: no app id, slug or name appears here.
--
-- 1. "Seen": `atum.bot_api_webhook_claim` additionally returns `read_room_ref` and
--    `read_event_ref` for a delivery whose admission is a Matrix user message
--    (`source_kind = 'message'`). The cloud controller sends `appBotRead` on exactly that event
--    after the app's webhook answers 2xx. Synthetic `/start` and `chip_dismiss` updates carry no
--    ref. The function is the 0622 definition byte-for-byte except the two additive keys; the
--    Shell's lease schema accepts them as optional, so the Shell must deploy before this.
-- 2. Chips wake signal: every change of `atum_private.bot_api_chat_chips.revision` (setChatChips
--    in 0623, a dismissal in 0622) enqueues ONE internal outbound row, method
--    `chatChipsSignal`, request exactly `{revision}`, in the chips row's room. The existing
--    outbound claim/lease/fence and the worker's audience check carry it; the worker sends
--    `appBotChipsSignal`. The row is written by this trigger only: `bot_api_outbound_reserve`
--    still refuses the method, so no Bot API caller can enqueue one. A pending older signal for
--    the same chat is superseded (`failed`): only the newest revision matters to a client.
-- 3. `atum.bot_api_outbound_publish` = 0626 with the non-message rule widened to the new
--    method: `chatChipsSignal`, like `sendChatAction`, never carries an event ref (confirmed
--    with NULL succeeds) and an `unknown` outcome is terminal (`failed`), so a signal never
--    sits in the retry ladder ahead of a chat's messages.
-- 4. `atum.bot_api_outbound_claim` / `atum.bot_api_outbound_lease` = 0315 with a signal kept out
--    of the chat's message order (it never blocks a reply and never waits behind one) and
--    attempted once: an expired signal lease ends `failed`, never `unknown`. A newer revision
--    supersedes every unfinished older signal, a leased one included.
-- Rollback: supabase/rollbacks/0628_bot_api_seen_and_chips_signal.down.sql.
begin;
set local lock_timeout = '5s';

do $$ begin
  if to_regclass('atum_private.bot_api_outbound') is null
    or to_regclass('atum_private.bot_api_chat_chips') is null
    or to_regclass('atum_private.app_bots') is null
    or to_regclass('atum_private.app_bot_devices') is null
    or to_regprocedure('atum_private.bot_api_random_text(integer)') is null
    or to_regprocedure('atum_private.bot_api_webhook_allowed_hosts(uuid)') is null then
    raise exception '0628 refused: Bot API outbound or chat-chips predecessors are absent';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 1. Widen the outbound method CHECK and the message-presence CHECK (resolved by definition)
-- ---------------------------------------------------------------------------
do $$
declare
  c record;
begin
  for c in
    select conname
    from pg_constraint
    where conrelid = 'atum_private.bot_api_outbound'::regclass
      and contype = 'c'
      and pg_get_constraintdef(oid) ilike '%sendChatAction%'
  loop
    execute format('alter table atum_private.bot_api_outbound drop constraint %I', c.conname);
  end loop;
  alter table atum_private.bot_api_outbound
    add constraint bot_api_outbound_method_check
    check (method in ('sendMessage', 'sendPhoto', 'sendChatAction', 'chatChipsSignal'));
  alter table atum_private.bot_api_outbound
    add constraint bot_api_outbound_message_presence_check
    check ((method in ('sendChatAction', 'chatChipsSignal')) = (message is null));
end $$;

-- ---------------------------------------------------------------------------
-- 2. Publish: 0626 with `chatChipsSignal` joining the no-event-ref, unknown-is-terminal group
-- ---------------------------------------------------------------------------
create or replace function atum.bot_api_outbound_publish(p_app uuid,p_bot_id uuid,p_outbound uuid,p_owner text,p_fence bigint,p_outcome text,p_matrix_event_ref text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare r atum_private.bot_api_outbound;effective text;next_at timestamptz;now_at timestamptz:=clock_timestamp();begin
 select * into r from atum_private.bot_api_outbound where app_id=p_app and bot_id=p_bot_id and id=p_outbound for update;
 if not found or r.state<>'leased' or r.lease_owner<>p_owner or r.lease_fence<>p_fence or r.lease_expires_at<=now_at then raise exception 'bot_api_lease_lost' using errcode='PT409';end if;
 if p_outcome not in('confirmed','unknown','failed','access_revoked') or (case when r.method in('sendChatAction','chatChipsSignal') then p_matrix_event_ref is not null
  else (p_outcome='confirmed')<>(p_matrix_event_ref is not null) end) then raise exception 'bot_api_invalid' using errcode='22023';end if;
 effective:=case when r.method in('sendChatAction','chatChipsSignal') and p_outcome='unknown' then 'failed'
  when p_outcome='unknown' and r.attempt>=8 then 'failed' else p_outcome end;
 if effective='unknown' then next_at:=now_at+case when r.attempt=1 then interval '1 second' when r.attempt=2 then interval '5 seconds'
  when r.attempt=3 then interval '30 seconds' when r.attempt=4 then interval '2 minutes' else interval '10 minutes' end;end if;
 update atum_private.bot_api_outbound set state=effective,matrix_event_ref=p_matrix_event_ref,next_attempt_at=coalesce(next_at,next_attempt_at),
  lease_owner=null,lease_expires_at=null,updated_at=now_at where id=r.id;
 return jsonb_strip_nulls(jsonb_build_object('state',effective,'message_id',r.message_id));end $$;

-- ---------------------------------------------------------------------------
-- 2b. Outbound claim and single lease: 0315 with signals outside the chat's message order
-- ---------------------------------------------------------------------------
-- A `chatChipsSignal` row is a disposable wake-up, never a message:
--  * it is never an ordering head: a pending or leased signal never blocks a later reply
--    (both paths exclude it from the per-chat head check, as 0315 already did for typing);
--  * it never waits behind a message either, and the batch claim takes messages first;
--  * it is attempted at most once: claimable only while `reserved` with `attempt = 0`, and an
--    expired signal lease ends `failed` (like typing), never `unknown`, so it never retries and a
--    stale revision can never be re-claimed. The trigger (section 4) fences it on revision.
-- Everything else is the 0315 definition.
create or replace function atum.bot_api_outbound_lease(p_app uuid,p_outbound uuid,p_owner text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$ declare r atum_private.bot_api_outbound;begin
 if coalesce(octet_length(p_owner),0) not between 1 and 128 then raise exception 'bot_api_invalid' using errcode='22023';end if;
 select * into r from atum_private.bot_api_outbound where app_id=p_app and id=p_outbound for update;
 if not found or r.state not in('reserved','unknown') or r.next_attempt_at>clock_timestamp() or r.attempt>=8
  or (r.method='sendChatAction' and r.created_at<=clock_timestamp()-interval '10 seconds')
  or (r.method='chatChipsSignal' and (r.state<>'reserved' or r.attempt<>0))
  or (r.method<>'chatChipsSignal' and exists(select 1 from atum_private.bot_api_outbound h where h.app_id=r.app_id and h.chat_id=r.chat_id
   and h.method not in('sendChatAction','chatChipsSignal') and h.state in('reserved','leased','unknown') and row(h.created_at,h.id)<row(r.created_at,r.id)))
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
 update atum_private.bot_api_outbound set state=case when method in('sendChatAction','chatChipsSignal') or attempt>=8 then 'failed' else 'unknown' end,
  next_attempt_at=case when method in('sendChatAction','chatChipsSignal') or attempt>=8 then next_attempt_at else now_at+case when attempt=1 then interval '1 second' when attempt=2 then interval '5 seconds'
   when attempt=3 then interval '30 seconds' when attempt=4 then interval '2 minutes' else interval '10 minutes' end end,
  lease_owner=null,lease_expires_at=null,updated_at=now_at
  where app_id=p_app and state='leased' and lease_expires_at<=now_at;
 for r in select d.* from atum_private.bot_api_outbound d where d.app_id=p_app and d.state in('reserved','unknown')
  and d.next_attempt_at<=now_at and d.attempt<8 and (d.method<>'sendChatAction' or d.created_at>now_at-interval '10 seconds')
  and (d.method<>'chatChipsSignal' or (d.state='reserved' and d.attempt=0))
  and (d.method='chatChipsSignal' or not exists(select 1 from atum_private.bot_api_outbound h where h.app_id=d.app_id and h.chat_id=d.chat_id
   and h.method not in('sendChatAction','chatChipsSignal') and h.state in('reserved','leased','unknown') and row(h.created_at,h.id)<row(d.created_at,d.id)))
  order by (d.method='chatChipsSignal'),d.created_at,d.id for update skip locked limit p_limit loop
  update atum_private.bot_api_outbound set state='leased',attempt=attempt+1,lease_owner=p_owner,lease_fence=lease_fence+1,
   lease_expires_at=case when method='sendChatAction' then created_at+interval '10 seconds' else now_at+interval '30 seconds' end,
   updated_at=now_at where id=r.id returning * into r;
  items:=items||jsonb_build_array(jsonb_strip_nulls(jsonb_build_object('outbound_id',r.id,'app_id',r.app_id,'bot_id',r.bot_id,'chat_id',r.chat_id,
   'admitted_room_ref',r.room_ref,'method',r.method,'request',r.request,'message',r.message,'matrix_transaction_id',r.matrix_txn_id,
   'device_generation',r.device_generation,'lease_owner',r.lease_owner,'lease_fence',r.lease_fence,'lease_expires_at',r.lease_expires_at)));
 end loop;return items;end $$;

-- ---------------------------------------------------------------------------
-- 3. Webhook claim: 0622 plus the admitted user message's room and event ("seen")
-- ---------------------------------------------------------------------------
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
  src atum_private.bot_api_admissions;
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
    select * into src from atum_private.bot_api_admissions where id = r.admission_id;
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
    ) || case
      -- Only a real Matrix user message is marked read; its event ref is a Matrix event id.
      -- (Postgres caps a regex repetition count at 255, so the length bound is separate.)
      when src.source_kind = 'message' and src.event_ref ~ '^\$[!-~]+$'
        and octet_length(src.event_ref) between 2 and 1024
        and octet_length(src.room_ref) between 1 and 255
      then jsonb_build_object('read_room_ref', src.room_ref, 'read_event_ref', src.event_ref)
      else '{}'::jsonb
    end);
  end loop;
  return items;
end $$;

-- ---------------------------------------------------------------------------
-- 4. Chips wake signal: one internal outbound row per stored revision change
-- ---------------------------------------------------------------------------
create function atum_private.bot_api_chat_chips_signal_enqueue()
returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum_private.bot_api_apps;
  generation integer;
  request jsonb;
  now_at timestamptz := clock_timestamp();
begin
  if tg_op = 'UPDATE' and new.revision is not distinct from old.revision then return new; end if;
  -- The engine accepts 1..2^31-1 (APP_BOT_CHAT_CHIPS_MAX_REVISION); outside it there is no signal.
  if new.invalidated or new.revision < 1 or new.revision > 2147483647 then return new; end if;

  select * into a from atum_private.bot_api_apps where app_id = new.app_id;
  if not found or a.transport_mode <> 'bot_api' or a.access_revoked_at is not null then return new; end if;

  -- The same publishable-device gate as `atum.bot_api_chat_resolve`; without one the wake-up is
  -- skipped (best effort), never an error for the chips write that caused it.
  select b.device_generation into generation
  from atum_private.app_bots b
  join atum_private.app_bot_devices d on d.app_id = b.app_id and d.generation = b.device_generation
  where b.app_id = new.app_id
    and b.state in ('active', 'acceptance')
    and d.published_at is not null
    and d.retired_at is null;
  if generation is null then return new; end if;

  -- Revision fence: every older signal for the chat that has not finished, leased included, ends
  -- here, so only the newest revision stays pending and an in-flight older one can no longer
  -- complete (its publish answers `bot_api_lease_lost`).
  update atum_private.bot_api_outbound
  set state = 'failed', lease_owner = null, lease_expires_at = null, updated_at = now_at
  where app_id = new.app_id and chat_id = new.chat_id and method = 'chatChipsSignal'
    and state in ('reserved', 'leased', 'unknown');

  request := jsonb_build_object('revision', new.revision);
  insert into atum_private.bot_api_outbound(
    app_id, bot_id, chat_id, room_ref, method, request, request_sha256, matrix_txn_id, device_generation
  ) values (
    new.app_id, a.bot_id, new.chat_id, new.room_ref, 'chatChipsSignal', request,
    encode(sha256(convert_to(request::text, 'UTF8')), 'hex'),
    'atum-bot-' || atum_private.bot_api_random_text(18), generation
  );
  return new;
end $$;

create trigger bot_api_chat_chips_signal
  after insert or update of revision on atum_private.bot_api_chat_chips
  for each row execute function atum_private.bot_api_chat_chips_signal_enqueue();

revoke all on function atum_private.bot_api_chat_chips_signal_enqueue()
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- `create or replace` keeps the 0622/0626 owners and the service_role-only grants; restate them.
revoke all on function
  atum.bot_api_webhook_claim(uuid, text, integer),
  atum.bot_api_outbound_publish(uuid, uuid, uuid, text, bigint, text, text),
  atum.bot_api_outbound_claim(uuid, text, integer),
  atum.bot_api_outbound_lease(uuid, uuid, text)
  from public, anon, authenticated;
grant execute on function
  atum.bot_api_webhook_claim(uuid, text, integer),
  atum.bot_api_outbound_publish(uuid, uuid, uuid, text, bigint, text, text),
  atum.bot_api_outbound_claim(uuid, text, integer),
  atum.bot_api_outbound_lease(uuid, uuid, text)
  to service_role;

commit;
