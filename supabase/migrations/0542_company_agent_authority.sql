-- Specialist authority; the default-disabled company flag gates every scope.
begin;
set local lock_timeout='5s';
alter table atum.matrix_executors drop constraint matrix_executors_kind_check,
 add constraint matrix_executors_kind_check check(kind in ('local','cloud','owner_reader','company_ai','company_private_cos','company_agent'));
alter table atum_private.cloud_enrollments drop constraint cloud_enrollments_kind_check, drop constraint cloud_enrollments_check,
 add constraint cloud_enrollments_kind_check check(kind in ('cloud','owner_reader','company_ai','company_private_cos','company_agent')),
 add constraint cloud_enrollments_check check((kind in ('cloud','company_ai','company_private_cos','company_agent') and agent is not null) or (kind='owner_reader' and agent is null));
-- Trusted reconciliation must pin these facts to authenticated Marketplace receipts
-- in a later slice. There is intentionally no service_role/public write grant.
create table atum_private.company_agent_hires (
 id uuid primary key default gen_random_uuid(), request uuid not null, request_keys uuid[] not null default '{}', username text not null unique,
 created_at timestamptz not null default clock_timestamp(), home uuid not null default gen_random_uuid(),
 definition jsonb not null, skills jsonb not null, model text not null, host_ready jsonb,
 company uuid not null references atum.principals(id), agent uuid not null unique references atum.principals(id),
 executor uuid references atum.matrix_executors(id),
 offer_id text not null, offer_version text not null, definition_revision text not null,
 purchase uuid unique, entitlement uuid unique,
 state text not null check(state in ('reserved','preparing','ready','paused','ending','ended')),
 paid_through_at timestamptz,
 authority_generation bigint not null check(authority_generation between 1 and 9007199254740990),
 revision bigint not null check(revision between 1 and 9007199254740990),
 unique(company,id), unique(company,request)
);
create unique index company_agent_one_active_offer on atum_private.company_agent_hires(company,offer_id)
 where state in ('reserved','preparing','ready','paused','ending');
create table atum_private.company_agent_admissions (
 hire uuid primary key references atum_private.company_agent_hires(id),
 company uuid not null, channel uuid not null,
 revision bigint not null check(revision between 1 and 9007199254740990),
 active boolean not null default false,
 foreign key(company,hire) references atum_private.company_agent_hires(company,id),
 foreign key(company,channel) references atum_private.company_channels(company,id)
);
alter table atum_private.company_agent_hires enable row level security;
alter table atum_private.company_agent_admissions enable row level security;
revoke all on atum_private.company_agent_hires,atum_private.company_agent_admissions from public,anon,authenticated,service_role;

create table atum_private.company_hire_policy(company uuid primary key references atum_private.company_workspaces(principal), enabled boolean not null default false);
-- No company is enabled until an operator inserts its policy row.
alter table atum_private.company_hire_policy enable row level security;
revoke all on atum_private.company_hire_policy from public,anon,authenticated,service_role,ledger_service;
create function atum_private.company_agent_scope(p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.agent_runtime; h atum_private.company_agent_hires;
 a atum_private.company_agent_admissions; w atum_private.company_workspaces;
begin
 if not exists(select 1 from atum_private.company_hire_policy where enabled and company=(select owner from atum_private.agent_runtime where agent=p_agent)) then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 select * into r from atum_private.agent_runtime where agent=p_agent for share;
 if not found or r.runtime<>'hermes' or r.state not in ('active','moving') or r.generation<1 or r.computer is null or r.incarnation is null then raise exception 'matrix_denied'; end if;
 select * into h from atum_private.company_agent_hires where agent=p_agent and company=r.owner for share;
 if not found or h.state not in ('ready','ending') or h.paid_through_at is null or h.paid_through_at<=clock_timestamp() then raise exception 'matrix_denied'; end if;
 select * into w from atum_private.company_workspaces where principal=h.company and retired_at is null for share;
 if not found or w.generation<>h.authority_generation
 or not exists(select 1 from atum.principals where id=h.company and kind='organization' and state='active')
 or not exists(select 1 from atum.principals where id=p_agent and kind='agent' and state='active')
 or not exists(select 1 from atum.matrix_agents where owner=h.company and principal=p_agent)
 or exists(select 1 from atum_private.company_ai_agents where agent=p_agent)
 or not exists(select 1 from atum_private.cloud_enrollments where agent=p_agent and owner=h.company and executor=h.executor and kind='company_agent' and state='active' and trust='trusted')
 then raise exception 'matrix_denied'; end if;
 perform 1 from atum.principals where id in (h.company,p_agent) for share;
 select * into a from atum_private.company_agent_admissions where hire=h.id and company=h.company and active for share;
 if not found or not exists(select 1 from atum_private.company_channels where company=h.company and id=a.channel and state='active' and visibility='public') then raise exception 'matrix_denied'; end if;
 perform 1 from atum_private.company_channels where company=h.company and id=a.channel and state='active' and visibility='public' for share;
 if not found then raise exception 'matrix_denied'; end if;
 return jsonb_build_object('owner',h.company,'agent',p_agent,'computer',r.computer,'incarnation',r.incarnation,'generation',r.generation,
 'companyId',h.company,'payer',h.company,'budgetScope',h.company,'authorityGeneration',w.generation,'bindingRevision',h.revision,
 'audience',jsonb_build_object('kind','company_agent','id',p_agent),'companyRole','company-agent',
 'hireId',h.id,'offerId',h.offer_id,'offerVersion',h.offer_version,'definitionRevision',h.definition_revision,
 'channelId',a.channel,'admissionRevision',a.revision);
end $$;

alter function atum_private.company_host_agent_binding(uuid) rename to company_host_agent_binding_pre_0542;
alter function atum_private.company_runtime_scope(uuid) rename to company_runtime_scope_pre_0542;
create function atum_private.company_runtime_scope(p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if exists(select 1 from atum_private.cloud_enrollments where agent=p_agent and kind='company_agent') then
 return atum_private.company_agent_scope(p_agent); end if;
 return atum_private.company_runtime_scope_pre_0542(p_agent);
end $$;
create function atum_private.company_host_agent_binding(p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if exists(select 1 from atum_private.cloud_enrollments where agent=p_agent and kind='company_agent') then
 perform 1 from atum_private.agent_runtime where agent=p_agent and state='active' and desired='running' for share;
 if not found then raise exception 'matrix_denied'; end if;
 return atum_private.company_agent_scope(p_agent); end if;
 return atum_private.company_host_agent_binding_pre_0542(p_agent);
end $$;
-- These predicates are also used by generated board/project helper clones.
create or replace function atum_private.ch_member(p_agent uuid,p_company uuid) returns uuid
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb;
begin b:=atum_private.company_host_agent_binding(p_agent);
 if b->>'companyId' is distinct from p_company::text or b#>>'{audience,kind}' not in ('company','member') then raise exception 'matrix_denied'; end if;
 return (b->>'memberPrincipal')::uuid; end $$;
alter function atum_private.company_host_channel(uuid,uuid,uuid) rename to company_host_channel_pre_0542;
create function atum_private.company_host_channel(p_agent uuid,p_company uuid,p_channel uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb;
begin b:=atum_private.company_host_agent_binding(p_agent);
 if b#>>'{audience,kind}'='company_agent' then
 return b->>'companyId'=p_company::text and b->>'channelId'=p_channel::text; end if;
 return atum_private.company_host_channel_pre_0542(p_agent,p_company,p_channel);
end $$;
-- Fail closed before any current governance dispatcher reads an optional human.
do $$ declare body text;
begin
 select pg_get_functiondef('atum.company_host_execute(text,jsonb,jsonb)'::regprocedure) into body;
 if position(' b:=atum.company_host_binding(p_credential);' in body)=0 then raise exception '0542 dispatcher predecessor drift'; end if;
 execute replace(body,' b:=atum.company_host_binding(p_credential);',
 ' b:=atum.company_host_binding(p_credential); if b#>>''{audience,kind}'' not in (''company'',''member'') then raise exception ''matrix_denied''; end if;');
end $$;
-- Exact-room turn branch preserves the current human source validation and company
-- usage ledger. Sender provenance remains source-only and is verified by Shell.
do $$ declare body text;
begin
 select pg_get_functiondef('atum.s2_company_turn(text,text,text,jsonb,text)'::regprocedure) into body;
 if position($a$b#>>'{audience,kind}' is distinct from 'company'$a$ in body)=0 then raise exception '0542 turn predecessor drift'; end if;
 body:=replace(body,$a$b#>>'{audience,kind}' is distinct from 'company'$a$, $a$b#>>'{audience,kind}' not in ('company','company_agent')$a$);
 body:=replace(body,'  payer_id:=(b->>''payer'')::uuid;',
 '  if b#>>''{audience,kind}''=''company_agent'' and not atum_private.company_host_channel((b->>''agent'')::uuid,(b->>''companyId'')::uuid,(p_source->>''channelId'')::uuid) then raise exception ''matrix_denied''; end if;
  payer_id:=(b->>''payer'')::uuid;');
 execute body;
end $$;
-- Project visibility cannot use a missing member as a permissive branch.
alter function atum_private.company_host_project_visible(uuid,uuid,uuid) rename to company_host_project_visible_pre_0542;
create function atum_private.company_host_project_visible(p_agent uuid,p_company uuid,p_project uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb;
begin b:=atum_private.company_host_agent_binding(p_agent);
 if b#>>'{audience,kind}' not in ('company','member') then return false; end if;
 return atum_private.company_host_project_visible_pre_0542(p_agent,p_company,p_project);
end $$;
revoke all on function atum_private.company_host_project_visible(uuid,uuid,uuid) from public,anon,authenticated,service_role;
-- The old board-current helper is not a specialist publication authority.
do $$ declare body text;
begin
 select pg_get_functiondef('atum_private.s2_company_board_turn_current(jsonb,jsonb,jsonb)'::regprocedure) into body;
 if position('select exists(' in body)=0 then raise exception '0542 current predecessor drift'; end if;
 execute replace(body,'select exists(', 'select p_binding#>>''{audience,kind}''=''company'' and exists(');
end $$;
-- Cached usage receipts must not outlive specialist admission or paid-through.
alter function atum.company_usage_ceiling(uuid,uuid) rename to company_usage_ceiling_pre_0542;
revoke all on function atum.company_usage_ceiling_pre_0542(uuid,uuid) from public,anon,authenticated,service_role;
create function atum.company_usage_ceiling(p_payer uuid,p_agent uuid) returns bigint
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb;
begin
 if exists(select 1 from atum_private.cloud_enrollments where agent=p_agent and kind='company_agent') then
 b:=atum_private.company_host_agent_binding(p_agent);
 if b->>'payer' is distinct from p_payer::text then return null; end if;
 end if;
 return atum.company_usage_ceiling_pre_0542(p_payer,p_agent);
 exception when raise_exception then if sqlerrm='matrix_denied' then return null; end if; raise;
end $$;
revoke all on function atum.company_usage_ceiling(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.company_usage_ceiling(uuid,uuid) to service_role;
-- Channel-only source projection. No board checkpoint, CoS profile or owner alias.
create function atum.company_agent_source_facts(p_credential text,p_channel uuid,p_room text,p_sender_user text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb; sender jsonb; room_id text; user_id text; ch atum_private.company_channels;
begin
 b:=atum.company_host_binding(p_credential);
 if b#>>'{audience,kind}' is distinct from 'company_agent' or b->>'channelId' is distinct from p_channel::text then raise exception 'matrix_denied'; end if;
 select * into ch from atum_private.company_channels where company=(b->>'companyId')::uuid and id=p_channel and state='active' and visibility='public' for share;
 if not found then raise exception 'matrix_denied'; end if;
 select room into room_id from atum_private.company_channel_rooms where company=ch.company and channel=ch.id for share;
 if room_id is null or room_id is distinct from p_room then raise exception 'matrix_denied'; end if;
 select matrix_user into user_id from atum.matrix_agents where owner=ch.company and principal=(b->>'agent')::uuid;
 sender:=atum_private.company_verified_sender(ch.company,ch.id,p_sender_user);
 return jsonb_build_object('companyId',ch.company,'channelId',ch.id,'room',room_id,'agentUserId',user_id,
 'memberPrincipal',sender->>'memberPrincipal','admissionGeneration',(sender->>'channelAdmissionGeneration')::bigint,
 'channelGeneration',ch.generation,'admissionRevision',(b->>'admissionRevision')::bigint);
end $$;
revoke all on function atum.company_agent_source_facts(text,uuid,text,text) from public,anon,authenticated;
grant execute on function atum.company_agent_source_facts(text,uuid,text,text) to service_role;
-- No grants on new internal functions, including to the service role.
revoke all on function atum_private.company_agent_scope(uuid),atum_private.company_runtime_scope(uuid),
 atum_private.company_host_agent_binding(uuid),atum_private.company_host_channel(uuid,uuid,uuid) from public,anon,authenticated,service_role;
notify pgrst,'reload schema';
commit;
