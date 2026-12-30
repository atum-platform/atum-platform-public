-- Owner notices are distinct from operator alerts. No Matrix credentials here.
begin;
create table atum_private.hermes_owner_notices (
 owner uuid primary key, agent uuid not null, episode uuid not null default gen_random_uuid(),
 code text not null default 'wallet_empty' check(code='wallet_empty'),
 copy_key text not null default 'cloudAgentStatusText.unfunded' check(copy_key='cloudAgentStatusText.unfunded'),
 active boolean not null default true, wallet_at_notice bigint not null,
 published_event text, created_at timestamptz not null default clock_timestamp()
);
alter table atum_private.hermes_owner_notices enable row level security;
revoke all on atum_private.hermes_owner_notices from public,anon,authenticated,service_role;
create function atum.hermes_wallet_notice(p_key text,p_failure boolean default false) returns jsonb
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
 return jsonb_build_object('state','none');
end $$;
create function atum.host_owner_notice(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid,p_agent uuid,p_failure_reason text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare k text;
begin
 perform atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent);
 if p_failure_reason is not null and p_failure_reason<>'allowance_exhausted' then raise exception 'runtime_invalid'; end if;
 select key_hash into k from atum_private.hermes_usage_keys where payer=p_owner and agent=p_agent and retired_at is null;
 if k is null then return jsonb_build_object('state','none'); end if;
 return atum.hermes_wallet_notice(k,p_failure_reason is not null);
end $$;
create function atum.host_owner_notice_ack(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid,p_agent uuid,p_episode uuid,p_published_event text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 perform atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent);
 if p_published_event is null or p_published_event !~ '^\$[!-~]+$' or length(p_published_event)>1024 then raise exception 'runtime_invalid'; end if;
 perform atum_private.hermes_wallet_lock(p_owner);
 update atum_private.hermes_owner_notices set published_event=coalesce(published_event,p_published_event)
 where owner=p_owner and agent=p_agent and episode=p_episode;
 if not found then raise exception 'runtime_stale'; end if;
 return jsonb_build_object('state','published');
end $$;
revoke all on function atum.hermes_wallet_notice(text,boolean),atum.host_owner_notice(uuid,uuid,text,uuid,uuid,text),atum.host_owner_notice_ack(uuid,uuid,text,uuid,uuid,uuid,text) from public,anon,authenticated;
grant execute on function atum.hermes_wallet_notice(text,boolean),atum.host_owner_notice(uuid,uuid,text,uuid,uuid,text),atum.host_owner_notice_ack(uuid,uuid,text,uuid,uuid,uuid,text) to service_role;
commit;
