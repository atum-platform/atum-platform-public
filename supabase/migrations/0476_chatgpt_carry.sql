-- Owner 2026-11-14 authorizes one-time OAuth custody transfer from the Mac.
begin;
alter table atum_private.chatgpt_relays add column migrated_at timestamptz;
create function atum.chatgpt_carry_status(p_owner uuid) returns text
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select case when exists(select 1 from atum_private.chatgpt_relays where owner=p_owner and migrated_at is not null)
 then 'migrated' when exists(select 1 from atum_private.provider_connections where owner=p_owner and provider='openai_codex')
 then 'cloud_connection_exists' when exists(select 1 from atum_private.chatgpt_relays where owner=p_owner and state='enabled')
 then 'pending' else 'no_relay' end
$$;
create function atum.chatgpt_carry_commit(p_owner uuid,p_sealed text,p_key_version integer,
 p_expiry timestamptz,p_lifetime integer) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_state text;
begin
 -- Same account lifecycle lock as Shell connect/disconnect/mint. Never replace a newer login.
 perform pg_advisory_xact_lock(hashtextextended('shell-connection:'||p_owner::text,0));
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 if exists(select 1 from atum_private.shell_connection_receipts where owner=p_owner and state='pending'
   and split_part(request_key,':',1) in ('connect','disconnect','poll')) then return 'busy'; end if;
 perform 1 from atum_private.chatgpt_relays where owner=p_owner for update;
 v_state := atum.chatgpt_carry_status(p_owner);
 if v_state <> 'pending' then return v_state; end if;
 if p_sealed is null or p_sealed !~ '^v1[.]' or p_key_version is null or p_key_version < 1 then
   raise exception 'invalid sealed credential'; end if;
 perform atum.provider_oauth_connect(p_owner,p_sealed,p_key_version,p_expiry,p_lifetime);
 update atum_private.chatgpt_relays set migrated_at=clock_timestamp() where owner=p_owner;
 return 'migrated';
end $$;
revoke all on function atum.chatgpt_carry_status(uuid),atum.chatgpt_carry_commit(uuid,text,integer,timestamptz,integer)
 from public,anon,authenticated;
grant execute on function atum.chatgpt_carry_status(uuid),atum.chatgpt_carry_commit(uuid,text,integer,timestamptz,integer) to service_role;
-- G13 account publication uses the existing OpenCode store and native provider ID.
create function atum.provider_opencode_borrow(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.provider_connections;
begin
 select * into r from atum_private.provider_connections where owner=p_owner and provider='opencode_go' for share;
 if not found or r.state <> 'connected' then return jsonb_build_object('state','disconnected'); end if;
 return jsonb_build_object('sealed',r.secret_ciphertext,'revision',r.revision);
end $$;
revoke all on function atum.provider_opencode_borrow(uuid) from public,anon,authenticated;
grant execute on function atum.provider_opencode_borrow(uuid) to service_role;
commit;
