-- Positive funding projection on the existing authenticated host notice poll.
-- No wallet amount, key, or new RPC surface leaves the ledger.
begin;
set local lock_timeout='10s';
create or replace function atum.hermes_wallet_notice(p_key text,p_failure boolean default false) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare k atum_private.hermes_usage_keys; n atum_private.hermes_owner_notices;
 w bigint; r bigint; available bigint; pending boolean;
begin
 select * into strict k from atum_private.hermes_usage_keys where key_hash=p_key;
 w:=greatest(0,atum_private.hermes_wallet_lock(k.payer));
 -- The wait may span a committed hold/allocation change. Use current state.
 select * into strict k from atum_private.hermes_usage_keys where key_hash=p_key;
 select case when coalesce(sum(micro_protons),0)>40500000000 then 40500000000 else 0 end into r
 from atum_private.usage_overruns where payer=k.payer and created_at>=clock_timestamp()-interval '30 days';
 available:=w-r-least(w,(k.state->>'gateway')::bigint);
 select * into n from atum_private.hermes_owner_notices where owner=k.payer for update;
 -- A refill closes the episode, including an already delivered episode.
 if n.active and available>0 and w>n.wallet_at_notice then
   update atum_private.hermes_owner_notices set active=false where owner=k.payer;
   n.active:=false;
 end if;
 pending:=coalesce(k.state->>'disable_reason','')='' and
   ((k.state->>'write_state') in ('in_flight','unknown') or exists(
     select 1 from atum_private.hermes_cap_outbox where key_hash=p_key and revision>delivered
     and (k.state->>'applied_limit')::bigint < (k.state->>'settled')::bigint + least((k.state->>'allowance_micro_usd')::bigint,greatest(0,available)/40500)));
 if p_failure and available>0 and pending then
   return jsonb_build_object('state','still_topping_up');
 end if;
 if (available<=0 or p_failure) and not coalesce((k.state->>'final')::boolean,false) then
   insert into atum_private.hermes_owner_notices(owner,agent,wallet_at_notice)
   values(k.payer,k.agent,w)
   on conflict(owner) do update set agent=excluded.agent,episode=gen_random_uuid(),active=true,
     wallet_at_notice=excluded.wallet_at_notice,published_event=null,created_at=clock_timestamp()
   where not hermes_owner_notices.active;
 end if;
 select * into n from atum_private.hermes_owner_notices where owner=k.payer;
 if n.active and n.published_event is null and n.agent=k.agent then
   return jsonb_build_object('state','pending','notice',jsonb_build_object(
     'owner',n.owner,'agent',n.agent,'episode',n.episode,'code',n.code,'copy_key',n.copy_key));
 end if;
 return jsonb_build_object('state','none','wallet_funded',
   available>0 and not coalesce(pending,true)
   and k.state->>'write_state'='idle'
   and not coalesce((k.state->>'provider_disabled')::boolean,true)
   and coalesce(k.state->>'disable_reason','')=''
   and not coalesce((k.state->>'final')::boolean,true)
   and coalesce((k.state->>'applied_limit')::bigint,0)>coalesce((k.state->>'settled')::bigint,0));
end $$;
commit;
