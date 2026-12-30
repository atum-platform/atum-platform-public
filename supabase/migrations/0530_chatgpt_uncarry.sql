-- Self-work slice B, lane P: the platform side of the ChatGPT un-carry (plan 2026-11-21-self-work §12, UC steps 1-3 as revalidated).
-- After this, ChatGPT lives in Work on the account's Macs (T3's own Codex flow, the maker's unmodified client, under the person's login):
-- the cloud copy of the login is revoked and can never be written again. There is NO path back to cloud custody, on rollback or otherwise.
--
-- Per account, in this order (the Shell drains between 1 and 2; docs/session-logs/2026-11-22-work-subscriptions-platform.md):
--   1. FENCE the old writers first. `chatgpt_work_home` gets a `retiring` row; a BEFORE trigger on provider_connections then refuses any
--      write that leaves an openai_codex row `connected` (the device flow, the owner connect, the carry commit and a refresh commit all end
--      in that write) and one on chatgpt_relays refuses `enabled`. The connected row is first marked `reconnect`, so the old mint answers
--      `reconnect` and returns no token from that moment, even from its cache.
--   2. DRAIN (the Shell, with the controller's existing durable drain).
--   3. PERSIST the Atum model selection of every agent that was on ChatGPT, then
--   4. REVOKE the carried row by compare-and-set under the refresh fence (nulls the ciphertext and the key version, marks the row revoked),
--      tombstone and disable the legacy relay, stop its plan grants, and mark the account `work`. 3 and 4 are one transaction.
--   `chatgpt_uncarry` is one call that does 1, 3 and 4 and answers `busy` (a refresh lease is live, a connect is in flight) or `conflict`
--   (a newer login replaced the row the caller drained against); it is idempotent and safe to repeat after any partial failure of the caller.
--   It never creates a login.
--  * `chatgpt_carry_status` (UC step 3): counts only CONNECTED rows (a revoked row no longer reads as `cloud_connection_exists`, which made
--    the desktop re-commit the tombstone, UC F4) and gains `work`: "ChatGPT lives in Work on this account's Macs", returned only once the
--    cloud copy is revoked. Older desktops know four states and act on `pending`, `migrated` and `cloud_connection_exists`; they do nothing
--    with `work`.
--  * `migrated_at` is left set (UC step 3's open question): it keeps the old relay unservable (0492 admission fails closed) and the 0476
--    `migrated` answer for an account that is not yet in `work`.
-- Rollback: supabase/rollbacks/0530_chatgpt_uncarry.down.sql (keeps the ratchet, the triggers and the status; see its header).
begin;
-- Finite waits on the locks the foreign keys and the triggers on the account's rows take.
set local lock_timeout='5s';

-- (A re-apply after the rollback finds the ratchet kept, so every create below tolerates it.)
create table if not exists atum_private.chatgpt_work_home (
  owner uuid primary key references atum.principals(id) on delete cascade,
  -- `retiring`: the old writers are fenced and the cloud copy may still exist. `work`: the cloud copy is revoked.
  state text not null default 'retiring' check (state in ('retiring','work')),
  retiring_at timestamptz not null default clock_timestamp(),
  retired_at timestamptz,
  -- The cloud row the cutover revoked, when there was one (ids only; never a credential).
  revoked_connection uuid,
  revoked_revision bigint,
  check ((state='work') = (retired_at is not null))
);
alter table atum_private.chatgpt_work_home enable row level security;
revoke all on atum_private.chatgpt_work_home from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- True from the moment the old writers are fenced (`retiring`) and for ever after (`work`).
create or replace function atum_private.chatgpt_in_work(p_owner uuid) returns boolean language sql stable security definer
set search_path=pg_catalog,pg_temp as $$ select exists(select 1 from atum_private.chatgpt_work_home where owner=p_owner) $$;

-- The fence. Both triggers fire on the INSERT half of an upsert too, before any row is written.
create or replace function atum_private.chatgpt_cloud_custody_fence() returns trigger language plpgsql security definer
set search_path=pg_catalog,pg_temp as $$
begin
  if tg_table_name='provider_connections' then
    if new.provider='openai_codex' and new.state='connected' and atum_private.chatgpt_in_work(new.owner) then
      raise exception 'chatgpt_in_work' using errcode='PT409', detail='cloud custody of this login is retired';
    end if;
  elsif new.state='enabled' and atum_private.chatgpt_in_work(new.owner) then
    raise exception 'chatgpt_in_work' using errcode='PT409', detail='the legacy relay is retired';
  end if;
  return new;
end $$;
drop trigger if exists chatgpt_cloud_custody_fence on atum_private.provider_connections;
create trigger chatgpt_cloud_custody_fence before insert or update on atum_private.provider_connections
  for each row execute function atum_private.chatgpt_cloud_custody_fence();
drop trigger if exists chatgpt_relay_fence on atum_private.chatgpt_relays;
create trigger chatgpt_relay_fence before insert or update on atum_private.chatgpt_relays
  for each row execute function atum_private.chatgpt_cloud_custody_fence();

-- UC step 3: the status. Same signature, so every caller (the Shell, the pre-move projection) keeps working and keeps its grants.
-- `work` only after the cloud copy is revoked; while an account is `retiring` it reads as it did before.
create or replace function atum.chatgpt_carry_status(p_owner uuid) returns text
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select case when exists(select 1 from atum_private.chatgpt_work_home where owner=p_owner and state='work') then 'work'
 when exists(select 1 from atum_private.chatgpt_relays where owner=p_owner and migrated_at is not null) then 'migrated'
 when exists(select 1 from atum_private.provider_connections where owner=p_owner and provider='openai_codex' and state='connected')
 then 'cloud_connection_exists' when exists(select 1 from atum_private.chatgpt_relays where owner=p_owner and state='enabled')
 then 'pending' else 'no_relay' end
$$;

-- Step 3 of the per-account order: every agent that was on a ChatGPT selection gets the Atum model PERSISTED (the managed default, the
-- same one host_model_selection serves when nothing is chosen, 0483), so no resume ever finds a removed ChatGPT choice. An agent that
-- already holds an Atum choice keeps it. The insert fires the existing trigger that clears the ChatGPT choice; the delete covers the
-- agents that kept their Atum choice. A Google-latched agent is re-routed to its protected route by the existing resolver, never demoted.
create or replace function atum_private.chatgpt_persist_atum_selection(p_owner uuid) returns integer language plpgsql security definer
set search_path=pg_catalog,pg_temp as $$
declare v_n integer;
begin
  select count(*) into v_n from atum_private.matrix_chatgpt_model_choices where owner=p_owner;
  insert into atum_private.matrix_model_choices(owner,agent,revision,model,effort,policy_digest)
    select c.owner,c.agent,1,cat.alias,cat.default_effort,mp.policy_digest
    from atum_private.matrix_chatgpt_model_choices c
      join atum_private.matrix_model_policy mp on mp.singleton and mp.active
      join atum_private.matrix_model_catalog cat on cat.alias='nguyet-thuc' and cat.active
    where c.owner=p_owner
    on conflict (owner,agent) do nothing;
  delete from atum_private.matrix_chatgpt_model_choices where owner=p_owner;
  return v_n;
end $$;

-- UC steps 1, 3 and 4, idempotent. p_input: {} or {"expectedConnectionId": uuid, "phase": "fence"|"retire"} (the connection is the row the
-- caller drained against; a different one means a newer login replaced it and nothing is changed). Phase `fence` does step 1 only and answers
-- "retiring"; `retire` (the default) does all of it. Answers {"state":"work"|"retiring"|"busy"|"conflict","revoked":boolean,"selections":integer};
-- `busy` leaves the old writers fenced (step 1 stays done) and nothing else changed.
create or replace function atum.chatgpt_uncarry(p_owner uuid,p_input jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.provider_connections; q atum_private.chatgpt_relays; h atum_private.chatgpt_work_home; v_expected uuid; v_revoked boolean:=false; v_fence_only boolean;
  v_selections integer:=0; v_now timestamptz:=clock_timestamp();
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('expectedConnectionId','phase'))
    or (p_input ? 'phase' and p_input->>'phase' not in ('fence','retire'))
    or (p_input ? 'expectedConnectionId' and (jsonb_typeof(p_input->'expectedConnectionId')<>'string'
      or p_input->>'expectedConnectionId' !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'))
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_expected:=(p_input->>'expectedConnectionId')::uuid;
  v_fence_only:=coalesce(p_input->>'phase','retire')='fence';
  -- The account lifecycle locks the carry commit, the Shell connect/disconnect/mint and the relay take, in the same order.
  perform pg_advisory_xact_lock(hashtextextended('shell-connection:'||p_owner::text,0));
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.chatgpt-relay:'||p_owner::text,336));
  select * into h from atum_private.chatgpt_work_home where owner=p_owner for update;
  select * into r from atum_private.provider_connections where owner=p_owner and provider='openai_codex' for update;
  -- Before anything changes: a newer login than the one the caller drained against is the caller's to look at again.
  if v_expected is not null and r.owner is not null and r.state='connected' and r.connection_id<>v_expected then
    return jsonb_build_object('state','conflict','revoked',false,'selections',0); end if;
  -- STEP 1: fence the old writers. The connected row is marked `reconnect` BEFORE the fence row exists (the fence refuses the write after).
  if h.owner is null then
    if r.owner is not null and r.state='connected' then
      update atum_private.provider_connections set oauth_health='reconnect',updated_at=v_now where owner=p_owner and provider='openai_codex';
    end if;
    insert into atum_private.chatgpt_work_home(owner) values (p_owner) returning * into h;
  end if;
  if h.state='work' then return jsonb_build_object('state','work','revoked',false,'selections',0); end if;
  -- Phase `fence` stops here: the old writers are off, nothing else changed, and the Shell can now drain the account.
  if v_fence_only then return jsonb_build_object('state','retiring','revoked',false,'selections',0); end if;
  if exists(select 1 from atum_private.shell_connection_receipts where owner=p_owner and state='pending'
    and split_part(request_key,':',1) in ('connect','disconnect','poll')) then return jsonb_build_object('state','busy','revoked',false,'selections',0); end if;
  if r.owner is not null and r.state='connected' then
    -- The refresh fence: a live refresh owns the row across its network gap. Its commit is already refused by the fence, but the revoke
    -- waits for the lease so the answer is the same one the connection's own disconnect gives.
    if r.refresh_attempt is not null and r.refresh_lease_until>v_now then return jsonb_build_object('state','busy','revoked',false,'selections',0); end if;
  end if;
  -- STEP 3: the Atum selection is persisted before the revoke, in the same transaction as it.
  v_selections:=atum_private.chatgpt_persist_atum_selection(p_owner);
  -- STEP 4: the compare-and-set revoke of the carried row.
  if r.owner is not null and r.state='connected' then
    update atum_private.provider_connections set state='revoked',secret_ciphertext=null,key_version=null,connected_at=null,revoked_at=v_now,
      revision=revision+1,refresh_attempt=null,refresh_started_at=null,refresh_lease_until=null,oauth_health='reconnect',updated_at=v_now
      where owner=p_owner and provider='openai_codex';
    insert into atum_private.provider_connection_audit(owner,provider,action) values (p_owner,'openai_codex','revoke');
    v_revoked:=true;
  end if;
  -- The legacy relay: tombstoned (keeps admission refusing) and disabled, with its plan grants stopped, as the owner's own disable does.
  select * into q from atum_private.chatgpt_relays where owner=p_owner for update;
  if found then
    if q.state='enabled' then
      update atum_private.chatgpt_relays set device_service_id=null,revision=revision+1,state='disabled',selected_at=null,disabled_at=v_now,updated_at=v_now,
        migrated_at=coalesce(migrated_at,v_now) where owner=p_owner;
      delete from atum_private.chatgpt_relay_models where owner=p_owner;
      insert into atum_private.chatgpt_relay_audit(owner,action,device_service_id,revision,model_count) values (p_owner,'disable',q.device_service_id,q.revision+1,0);
    elsif q.migrated_at is null then
      update atum_private.chatgpt_relays set migrated_at=v_now,revision=revision+1,updated_at=v_now where owner=p_owner;
    end if;
  end if;
  update atum_private.cloud_model_grants set stopped_at=coalesce(stopped_at,v_now) where owner=p_owner and model_source='chatgpt_plan' and stopped_at is null;
  update atum_private.chatgpt_work_home set state='work',retired_at=v_now,revoked_connection=case when v_revoked then r.connection_id end,
    revoked_revision=case when v_revoked then r.revision+1 end where owner=p_owner;
  return jsonb_build_object('state','work','revoked',v_revoked,'selections',v_selections);
end $$;

revoke all on function atum_private.chatgpt_in_work(uuid),atum_private.chatgpt_cloud_custody_fence(),atum_private.chatgpt_persist_atum_selection(uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.chatgpt_uncarry(uuid,jsonb) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.chatgpt_uncarry(uuid,jsonb) to service_role;
commit;
