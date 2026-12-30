-- Short-lived callback routing only; OAuth tokens and raw state remain in Hermes.
begin;
create table atum_private.host_native_t3_sessions (
 state_hash text primary key check(state_hash ~ '^[a-f0-9]{64}$'),
 session jsonb not null check(jsonb_typeof(session)='object'), consumed_at timestamptz,
 expires_at timestamptz not null default (clock_timestamp()+interval '10 minutes')
);
alter table atum_private.host_native_t3_sessions enable row level security;
revoke all on atum_private.host_native_t3_sessions from public,anon,authenticated,service_role;
create function atum.host_native_t3_session_put(p_hash text,p_session jsonb) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if p_hash is null or p_hash !~ '^[a-f0-9]{64}$' or p_session is null or jsonb_typeof(p_session)<>'object'
  or (select array_agg(k order by k) from jsonb_object_keys(p_session) k) is distinct from array['agent','mac','owner','session_id']
  or exists(select 1 from jsonb_each(p_session) where jsonb_typeof(value)<>'string' or length(value#>>'{}') not between 1 and 512)
 then raise exception 'invalid_native_session'; end if;
 perform (p_session->>'owner')::uuid; perform (p_session->>'agent')::uuid;
 delete from atum_private.host_native_t3_sessions where expires_at<clock_timestamp();
 insert into atum_private.host_native_t3_sessions(state_hash,session) values(p_hash,p_session)
 on conflict(state_hash) do nothing;
 -- A repeat poll may return the same session; it never extends the original TTL.
 return exists(select 1 from atum_private.host_native_t3_sessions where state_hash=p_hash and session=p_session and consumed_at is null);
end $$;
create function atum.host_native_t3_session_take(p_hash text) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
 update atum_private.host_native_t3_sessions set consumed_at=clock_timestamp()
 where state_hash=p_hash and expires_at>clock_timestamp() and consumed_at is null returning session;
$$;
revoke all on function atum.host_native_t3_session_put(text,jsonb),atum.host_native_t3_session_take(text) from public,anon,authenticated;
grant execute on function atum.host_native_t3_session_put(text,jsonb),atum.host_native_t3_session_take(text) to service_role;
commit;
