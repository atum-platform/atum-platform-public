-- 0255: the owner's chat-view session (agent chat awareness S2; owner 2026-10-20, "Agents'
-- awareness of all user's chat messages is a CORE feature of Atum"; spec/agent-chats/v1).
--
-- The Shell reads an owner's PLAIN Matrix rooms for the owner's agents by calling Synapse's client
-- API as the owner: a short-lived MAS personal session (actor_user_id = the owner), the same
-- mechanism as the cloud owner reader and the Mac executors. It must be ONE stable device per owner
-- that is regenerated (MAS `regenerate`, 1 h tokens), never a device per call, or the owner's device
-- list and verification prompts fill with noise. This table is only that device's fence: which
-- device id, which MAS session id, when it expires. It holds NO token, no room, no message and no
-- content of any kind; the access token lives in the Shell's memory for its life (<= 1 h) and a
-- cold instance simply regenerates. Two begin/finish RPCs, executor-style:
--   chat_view_begin(owner, issuer, subject) -> {action: create|rotate, operationId, deviceId, sessionId}
--   chat_view_finish(owner, operation, session, expires) -> boolean (false for a stale operation)
-- plus chat_view_abandon (the MAS call failed or the credential was unusable: mark revoked so the
-- next begin creates again) and chat_view_erase (account deletion; returns the MAS session to revoke).
--
-- A create whose outcome is unknown is retried after 30 s with the SAME device id (the first session
-- self-expires within the hour). A concurrent begin inside that window is refused (matrix_pending).
-- An in-flight rotation is superseded by a newer begin: the older finish returns false and its token
-- is discarded, because MAS regenerate invalidates the previous token anyway.
--
-- Depends on 0132 (principals, identities). Sits below the 0290 reserve, so the I1A lock
-- migration_max stays 0290. Rollback: supabase/rollbacks/0255_chat_view_sessions.down.sql.
begin;

do $$ begin
  if to_regclass('atum.principal_identities') is null or to_regclass('atum_private.cloud_enrollments') is null then
    raise exception '0255 refused: 0132 (Matrix domain authority) and 0159 (cloud execution authority) must be applied first';
  end if;
end $$;

create table atum_private.chat_view_sessions (
  owner uuid primary key references atum.principals(id),
  device text not null check (device ~ '^ATUMCV[0-9A-F]{16}$'),
  session_id text check (session_id is null or session_id ~ '^[A-Za-z0-9]{1,255}$'),
  state text not null check (state in ('creating','active','revoked')),
  operation uuid not null,
  generation integer not null default 1 check (generation >= 1),
  expires_at timestamptz,
  begun_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  check (state <> 'active' or (session_id is not null and expires_at is not null)),
  check (state <> 'creating' or (session_id is null and expires_at is null))
);
alter table atum_private.chat_view_sessions enable row level security;
revoke all on atum_private.chat_view_sessions from public,anon,authenticated,service_role;

create function atum_private.chat_view_device() returns text
language sql volatile set search_path=pg_catalog,pg_temp as $$
  select 'ATUMCV'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,16)) $$;
revoke all on function atum_private.chat_view_device() from public,anon,authenticated,service_role;

create function atum.chat_view_begin(p_owner uuid,p_issuer text,p_subject text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.chat_view_sessions%rowtype; v_op uuid:=gen_random_uuid();
begin
  if p_owner is null or p_issuer is null or p_subject is null then raise exception 'matrix_invalid'; end if;
  -- The Shell names the owner it authenticated; the database re-proves that identity is the owner's
  -- and the owner is a live principal. Nothing else can start a session.
  perform 1 from atum.principal_identities i join atum.principals p on p.id=i.principal
    where i.principal=p_owner and i.issuer=p_issuer and i.subject=p_subject and p.state='active';
  if not found then raise exception 'matrix_denied'; end if;
  select * into r from atum_private.chat_view_sessions s where s.owner=p_owner for update;
  if not found then
    insert into atum_private.chat_view_sessions(owner,device,state,operation)
      values(p_owner,atum_private.chat_view_device(),'creating',v_op) returning * into r;
    return jsonb_build_object('action','create','operationId',r.operation,'deviceId',r.device,'sessionId',null,'generation',r.generation);
  end if;
  if r.state='revoked' then
    update atum_private.chat_view_sessions s set state='creating',session_id=null,expires_at=null,operation=v_op,
        device=atum_private.chat_view_device(),generation=r.generation+1,begun_at=clock_timestamp(),updated_at=clock_timestamp()
      where s.owner=p_owner returning * into r;
    return jsonb_build_object('action','create','operationId',r.operation,'deviceId',r.device,'sessionId',null,'generation',r.generation);
  end if;
  if r.state='creating' then
    if r.begun_at>clock_timestamp()-interval '30 seconds' then raise exception 'matrix_pending'; end if;
    update atum_private.chat_view_sessions s set operation=v_op,begun_at=clock_timestamp(),updated_at=clock_timestamp()
      where s.owner=p_owner returning * into r;
    return jsonb_build_object('action','create','operationId',r.operation,'deviceId',r.device,'sessionId',null,'generation',r.generation);
  end if;
  update atum_private.chat_view_sessions s set operation=v_op,updated_at=clock_timestamp()
    where s.owner=p_owner returning * into r;
  return jsonb_build_object('action','rotate','operationId',r.operation,'deviceId',r.device,'sessionId',r.session_id,'generation',r.generation);
end $$;

create function atum.chat_view_finish(p_owner uuid,p_operation uuid,p_session text,p_expires timestamptz) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_rows integer;
begin
  if p_owner is null or p_operation is null or p_session is null or p_expires is null then raise exception 'matrix_invalid'; end if;
  if p_session !~ '^[A-Za-z0-9]{1,255}$' then return false; end if;
  -- A personal session lives one hour; anything else is not the credential this fence was begun for.
  if p_expires<=clock_timestamp() or p_expires>clock_timestamp()+interval '70 minutes' then return false; end if;
  update atum_private.chat_view_sessions s set state='active',session_id=p_session,expires_at=p_expires,updated_at=clock_timestamp()
    where s.owner=p_owner and s.operation=p_operation and s.state in ('creating','active')
      and (s.session_id is null or s.session_id=p_session);
  get diagnostics v_rows=row_count;
  return v_rows=1;
end $$;

create function atum.chat_view_abandon(p_owner uuid,p_operation uuid,p_session text default null) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_rows integer;
begin
  if p_owner is null or p_operation is null then raise exception 'matrix_invalid'; end if;
  if p_session is not null and p_session !~ '^[A-Za-z0-9]{1,255}$' then return false; end if;
  update atum_private.chat_view_sessions s set state='revoked',session_id=coalesce(p_session,s.session_id),expires_at=null,
      updated_at=clock_timestamp()
    where s.owner=p_owner and s.operation=p_operation and s.state<>'revoked';
  get diagnostics v_rows=row_count;
  return v_rows=1;
end $$;

-- Erasure is explicit, never an FK cascade (the principal row is retained as a tombstone). The caller
-- (the future account-deletion step) revokes the returned MAS session; a personal session expires in
-- an hour regardless.
create function atum.chat_view_erase(p_owner uuid) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_session text;
begin
  if p_owner is null then raise exception 'matrix_invalid'; end if;
  delete from atum_private.chat_view_sessions s where s.owner=p_owner returning s.session_id into v_session;
  return v_session;
end $$;

revoke all on function atum.chat_view_begin(uuid,text,text),atum.chat_view_finish(uuid,uuid,text,timestamptz),
  atum.chat_view_abandon(uuid,uuid,text),atum.chat_view_erase(uuid) from public,anon,authenticated;
grant execute on function atum.chat_view_begin(uuid,text,text),atum.chat_view_finish(uuid,uuid,text,timestamptz),
  atum.chat_view_abandon(uuid,uuid,text),atum.chat_view_erase(uuid) to service_role;

commit;
