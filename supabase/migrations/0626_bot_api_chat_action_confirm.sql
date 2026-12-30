-- 0626_bot_api_chat_action_confirm.sql
-- A confirmed sendChatAction (typing) carries no Matrix event: the indicator is an ephemeral
-- typing notification, not a timeline event. 0315 required every `confirmed` publish to carry
-- `p_matrix_event_ref`, so every successful typing completion raised `bot_api_invalid` and the
-- row ended `failed` (prod 2026-12-11: Moon 3/3 sendChatAction rows failed).
--
-- This replaces `atum.bot_api_outbound_publish` with the 0315 definition byte-for-byte except
-- the outcome/event-ref predicate:
--   * sendChatAction: no outcome may carry an event ref (confirmed now succeeds with NULL);
--   * every other method: unchanged, `confirmed` if and only if an event ref is present.
-- `create or replace` keeps the signature, owner, and the 0315 grants (service_role execute
-- only). No later migration redefined this function before 0626. The CASE is parenthesised
-- because the PL/pgSQL IF scanner otherwise ends the condition at the CASE's own THEN.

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
