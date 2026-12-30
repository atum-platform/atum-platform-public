-- Require fresh attestations for the relaxed, dedicated owner chat-key policy.
-- Google-protected inference still requires ZDR in request routing.
begin;
create or replace function atum_private.owner_chat_key_policy_attested(p_owner uuid) returns boolean
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select exists(select 1 from atum_private.hermes_usage_keys k where k.payer=p_owner
   and k.audience_type='owner' and k.purpose='chat' and (k.state->>'final')::boolean is not true)
 and not exists(select 1 from atum_private.hermes_usage_keys k
   left join atum_private.chat_key_policy_attestations a using(key_hash)
   where k.payer=p_owner and k.audience_type='owner' and k.purpose='chat'
   and (k.state->>'final')::boolean is not true
   and ((k.state->>'provider_disabled')::boolean is true or k.state->>'disable_reason' is not null
        or (k.state->>'policy_violated')::boolean is true or a.status is distinct from 'ok' or a.digest is distinct from 'fd1f1c0d41cf6af885eb1e08962f15c0816402f9e3482211e1520c7bd49c9bed'
        or a.attested_at is null
        or a.attested_at<=clock_timestamp()-interval '5 minutes'
        or a.attested_at>clock_timestamp()));
$$;
revoke all on function atum_private.owner_chat_key_policy_attested(uuid)
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
commit;
