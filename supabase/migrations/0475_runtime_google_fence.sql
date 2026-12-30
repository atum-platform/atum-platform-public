-- Runtime route authority, independent of unrelated owner subscriptions.
-- No route or attestation is seeded. Only the trusted release/host verifier may
-- publish evidence after certifying the broker's upstream AND native launch.
-- This migration alone does not enable Google on an S2 runtime.
begin;
create table atum_private.google_model_routes (
 digest text primary key check(digest ~ '^[a-f0-9]{64}$'),
 route_url text not null check(route_url ~ '^http://[a-zA-Z0-9.-]+:[0-9]{1,5}/v1$'),
 providers text[] not null check(cardinality(providers)>0 and array_position(providers,null) is null),
 enabled boolean not null default false
);
create table atum_private.agent_runtime_google_fences (
 agent uuid primary key references atum_private.agent_runtime(agent),
 owner uuid not null references atum.principals(id),
 generation bigint not null, computer uuid not null, incarnation uuid not null,
 image text not null,
 route_digest text not null references atum_private.google_model_routes(digest),
 route_url text not null,
 fence_active boolean not null check(fence_active),
 latched boolean not null check(latched),
 verified_until timestamptz not null
);
alter table atum_private.google_model_routes enable row level security;
alter table atum_private.agent_runtime_google_fences enable row level security;
revoke all on atum_private.google_model_routes,atum_private.agent_runtime_google_fences
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create or replace function atum_private.agent_runtime_google_refusal(p_owner uuid,p_agent uuid) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.agent_runtime; w atum_private.agent_runtime_google_fences;
 route atum_private.google_model_routes; provider_id text;
begin
 if not atum_private.google_main_agent(p_owner,p_agent) then return 'not_eligible'; end if;
 if coalesce((select s.gates from atum_private.agent_source_gates s where s.owner=p_owner),
     atum_private.agent_source_gate_default())->>'google' is distinct from 'true' then return 'not_eligible'; end if;
 select * into r from atum_private.agent_runtime where owner=p_owner and agent=p_agent for share;
 if not found or r.runtime<>'hermes' or r.state<>'active' then return 'not_eligible'; end if;
 select * into w from atum_private.agent_runtime_google_fences where owner=p_owner and agent=p_agent for share;
 if not found or not w.fence_active or not w.latched or w.verified_until<=clock_timestamp()
   or (w.generation,w.computer,w.incarnation,w.image) is distinct from (r.generation,r.computer,r.incarnation,r.image)
   then return 'not_eligible'; end if;
 select * into route from atum_private.google_model_routes where digest=w.route_digest for share;
 if not found or not route.enabled or route.route_url<>w.route_url then return 'not_eligible'; end if;
 -- Includes every reachable helper/fallback provider certified by this digest.
 -- Hold policy rows until prepare/confirm completes, including revocation races.
 foreach provider_id in array route.providers loop
   perform 1 from atum_private.provider_connection_policy where provider=provider_id and google_data='allowed' for share;
   if not found then return 'not_eligible'; end if;
 end loop;
 return null;
end $$;
commit;
