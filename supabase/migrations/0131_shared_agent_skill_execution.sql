-- Agent offerings and skills use one immutable source store and one task pin.
-- Preserve existing training IDs, revisions and instruction bytes in place.
alter table atum_private.agent_training_tasks drop constraint agent_training_tasks_skill_id_skill_revision_fkey;
alter table atum_private.protected_skill_revisions rename to protected_catalog_revisions;
alter table atum_private.protected_catalog_revisions rename column skill_id to item_id;
alter table atum_private.protected_catalog_revisions drop constraint protected_skill_revisions_kind_check;
alter table atum_private.protected_catalog_revisions add constraint protected_catalog_revisions_kind_check check(kind in ('agent','skill'));
alter table atum_private.protected_catalog_revisions drop constraint protected_skill_revisions_pkey;
alter table atum_private.protected_catalog_revisions add primary key(kind,item_id,revision);

create function atum_private.valid_model_policy(policy jsonb)
returns boolean language plpgsql immutable set search_path='' as $$
declare refs jsonb; entry jsonb; capability jsonb;
begin
 if policy is null or jsonb_typeof(policy)<>'object'
   or policy-array['preferred','requiredCapabilities','compatibleWith']<>'{}'::jsonb
   or not (policy ?& array['preferred','requiredCapabilities']) then return false; end if;
 if jsonb_typeof(policy->'requiredCapabilities')<>'array' or jsonb_array_length(policy->'requiredCapabilities')>8 then return false; end if;
 for capability in select jsonb_array_elements(policy->'requiredCapabilities') loop
   if jsonb_typeof(capability)<>'string' or capability#>>'{}' not in ('text','tools','vision') then return false; end if;
 end loop;
 for refs in select value from jsonb_each(policy) where key in ('preferred','compatibleWith') loop
   if jsonb_typeof(refs)<>'array' or jsonb_array_length(refs)>16 then return false; end if;
   for entry in select jsonb_array_elements(refs) loop
     if jsonb_typeof(entry)<>'object' or entry-array['kind','id']<>'{}'::jsonb
       or not(entry ?& array['kind','id']) or jsonb_typeof(entry->'kind')<>'string' or entry->>'kind' not in ('model','family')
       or jsonb_typeof(entry->'id')<>'string' or entry->>'id' !~ '^[A-Za-z0-9][A-Za-z0-9._:/-]{0,127}$' then return false; end if;
   end loop;
 end loop;
 return jsonb_typeof(policy->'preferred')='array';
end;
$$;
alter table atum_private.protected_catalog_revisions add column model_policy jsonb not null
 default '{"preferred":[],"requiredCapabilities":[]}'::jsonb check(atum_private.valid_model_policy(model_policy));

alter table atum_private.agent_training_tasks rename to managed_execution_tasks;
alter table atum_private.managed_execution_tasks alter column skill_id drop not null;
alter table atum_private.managed_execution_tasks alter column skill_revision drop not null;
alter table atum_private.managed_execution_tasks add column skill_kind text generated always as ('skill'::text) stored;
alter table atum_private.managed_execution_tasks add column agent_kind text generated always as ('agent'::text) stored;
alter table atum_private.managed_execution_tasks add column agent_item_id text;
alter table atum_private.managed_execution_tasks add column agent_revision integer;
alter table atum_private.managed_execution_tasks add foreign key(skill_kind,skill_id,skill_revision)
 references atum_private.protected_catalog_revisions(kind,item_id,revision);
alter table atum_private.managed_execution_tasks add foreign key(agent_kind,agent_item_id,agent_revision)
 references atum_private.protected_catalog_revisions(kind,item_id,revision);
alter table atum_private.managed_execution_tasks add check((skill_id is null)=(skill_revision is null));
alter table atum_private.managed_execution_tasks add check((agent_item_id is null)=(agent_revision is null));
alter table atum_private.managed_execution_tasks add check(skill_id is not null or agent_item_id is not null);

create function atum.publish_protected_catalog_revision(target_kind text,target_item_id text,
 private_instructions text,target_model_policy jsonb)
returns integer language plpgsql security definer set search_path='' as $$
declare next_revision integer;
begin
 if target_kind not in ('agent','skill') or not atum_private.valid_model_policy(target_model_policy) then
   raise exception 'invalid_request' using errcode='22023'; end if;
 perform 1 from atum_private.catalog_items where kind=target_kind and id=target_item_id
   and source=jsonb_build_object('type','cloud_'||target_kind) for update;
 if not found then raise exception 'not_found' using errcode='P0002'; end if;
 select coalesce(max(revision),0)+1 into next_revision from atum_private.protected_catalog_revisions
   where kind=target_kind and item_id=target_item_id;
 if exists(select 1 from atum_private.protected_catalog_revisions where kind=target_kind and item_id=target_item_id
   and revision=next_revision-1 and instructions=private_instructions and model_policy=target_model_policy) then return next_revision-1; end if;
 insert into atum_private.protected_catalog_revisions(kind,item_id,revision,instructions,model_policy)
   values(target_kind,target_item_id,next_revision,private_instructions,target_model_policy);
 return next_revision;
end;
$$;
-- Concrete skill publisher adapter; both consumers use the same implementation.
create or replace function atum.publish_protected_skill_revision(target_skill_id text,private_instructions text)
returns integer language sql security definer set search_path='' as $$
 select atum.publish_protected_catalog_revision('skill',target_skill_id,private_instructions,
   '{"preferred":[],"requiredCapabilities":[]}'::jsonb);
$$;

create function atum_private.execution_task_projection(task atum_private.managed_execution_tasks)
returns jsonb language sql stable set search_path='' as $$
 select jsonb_build_object('task_id',task.id,'assistant_id',task.assistant_id,
   'assistant_identity_id',(select identity_id from atum.assistants where id=task.assistant_id),
   'conversation_id',task.conversation_id,'skill_id',task.skill_id);
$$;

create function atum.desktop_start_agent_task(target_user_id uuid,target_assistant_id uuid,
 target_conversation_id text,target_skill_id text default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare task atum_private.managed_execution_tasks%rowtype; hire atum_private.agent_hires%rowtype;
 selected_skill_revision integer; selected_agent_revision integer; private_bytes integer;
begin
 if not atum.public_managed_subject_eligible(target_user_id) then raise exception 'denied' using errcode='42501'; end if;
 perform 1 from atum.assistants where id=target_assistant_id and owner_user_id=target_user_id
   and status='active' and identity_id is not null for share;
 if not found then raise exception 'denied' using errcode='42501'; end if;
 select * into hire from atum_private.agent_hires where assistant_id=target_assistant_id and user_id=target_user_id;
 if hire.id is not null and not atum_private.agent_hire_active(hire) then raise exception 'hire_paused' using errcode='42501'; end if;
 if target_skill_id is not null then
   perform 1 from atum_private.catalog_entitlements where user_id=target_user_id and assistant_id=target_assistant_id
     and kind='skill' and item_id=target_skill_id and state='active' for share;
   if not found then raise exception 'training_required' using errcode='42501'; end if;
 end if;
 select * into task from atum_private.managed_execution_tasks where user_id=target_user_id
   and assistant_id=target_assistant_id and conversation_id=target_conversation_id;
 if found then
   if (target_skill_id is not null and task.skill_id is distinct from target_skill_id) or task.agent_item_id is distinct from hire.item_id then
     raise exception 'training_task_conflict' using errcode='22023'; end if;
   return atum_private.execution_task_projection(task);
 end if;
 if hire.id is null and target_skill_id is null then return null; end if;
 select max(revision) into selected_skill_revision from atum_private.protected_catalog_revisions where kind='skill' and item_id=target_skill_id;
 select max(revision) into selected_agent_revision from atum_private.protected_catalog_revisions where kind='agent' and item_id=hire.item_id;
 if (target_skill_id is not null and selected_skill_revision is null) or (hire.id is not null and selected_agent_revision is null) then
   raise exception 'skill_unavailable' using errcode='55000'; end if;
 -- Include stable agent framing in the same 16 KiB private context budget.
 select coalesce(sum(octet_length(instructions)),0) + case when hire.id is null then 0 else 30 end into private_bytes
   from atum_private.protected_catalog_revisions where
     (kind='skill' and item_id=target_skill_id and revision=selected_skill_revision)
     or (kind='agent' and item_id=hire.item_id and revision=selected_agent_revision);
 if private_bytes>16384 then raise exception 'instruction_budget_exceeded' using errcode='22023'; end if;
 insert into atum_private.managed_execution_tasks(user_id,assistant_id,conversation_id,skill_id,skill_revision,agent_item_id,agent_revision)
   values(target_user_id,target_assistant_id,target_conversation_id,target_skill_id,selected_skill_revision,hire.item_id,selected_agent_revision)
   on conflict(user_id,assistant_id,conversation_id) do nothing;
 select * into task from atum_private.managed_execution_tasks where user_id=target_user_id
   and assistant_id=target_assistant_id and conversation_id=target_conversation_id;
 if (target_skill_id is not null and task.skill_id is distinct from target_skill_id) or task.agent_item_id is distinct from hire.item_id then
   raise exception 'training_task_conflict' using errcode='22023'; end if;
 return atum_private.execution_task_projection(task);
end;
$$;

create or replace function atum.desktop_start_training_task(target_user_id uuid,target_assistant_id uuid,
 target_conversation_id text,target_skill_id text)
returns jsonb language sql security definer set search_path='' as $$
 select atum.desktop_start_agent_task(target_user_id,target_assistant_id,target_conversation_id,target_skill_id);
$$;

-- One live authority check for both the pre-reservation and provider boundary.
-- Ordinary/custom agents may have no task. Hired employees must have a pin.
create function atum_private.authorized_execution_task(target_user_id uuid,target_identity_id uuid,
 target_conversation_id text,target_task_id uuid)
returns atum_private.managed_execution_tasks language plpgsql stable set search_path='' as $$
declare task atum_private.managed_execution_tasks%rowtype; selected_assistant uuid; hire atum_private.agent_hires%rowtype;
begin
 if not atum.public_managed_subject_eligible(target_user_id) then raise exception 'denied' using errcode='42501'; end if;
 select id into selected_assistant from atum.assistants where owner_user_id=target_user_id
   and identity_id=target_identity_id and status='active';
 if selected_assistant is null then raise exception 'denied' using errcode='42501'; end if;
 select * into hire from atum_private.agent_hires where user_id=target_user_id and assistant_id=selected_assistant;
 if hire.id is not null and not atum_private.agent_hire_active(hire) then raise exception 'hire_paused' using errcode='42501'; end if;
 select * into task from atum_private.managed_execution_tasks where user_id=target_user_id
   and assistant_id=selected_assistant and conversation_id=target_conversation_id;
 if task.id is null then
   if hire.id is not null then raise exception 'hire_task_required' using errcode='42501'; end if;
   if target_task_id is not null then raise exception 'training_task_invalid' using errcode='42501'; end if;
   return null;
 end if;
 if (target_task_id is not null and task.id<>target_task_id) or task.agent_item_id is distinct from hire.item_id then
   raise exception 'training_task_invalid' using errcode='42501'; end if;
 if task.skill_id is not null and not exists(select 1 from atum_private.catalog_entitlements where user_id=target_user_id
   and assistant_id=selected_assistant and kind='skill' and item_id=task.skill_id and state='active') then
   raise exception 'training_required' using errcode='42501'; end if;
 return task;
end;
$$;

create function atum.authorize_agent_execution(target_user_id uuid,target_identity_id uuid,
 target_conversation_id text,target_task_id uuid default null)
returns jsonb language sql security definer set search_path='' as $$
 select case when task.id is null then null else atum_private.execution_task_projection(task) end
   from atum_private.authorized_execution_task(target_user_id,target_identity_id,target_conversation_id,target_task_id) task;
$$;

create or replace function atum.resolve_training_task(target_user_id uuid,target_identity_id uuid,
 target_conversation_id text,target_task_id uuid default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare task atum_private.managed_execution_tasks%rowtype; private_body text; agent_body text;
begin
 task := atum_private.authorized_execution_task(target_user_id,target_identity_id,target_conversation_id,target_task_id);
 if task.id is null then return null; end if;
 select instructions into private_body from atum_private.protected_catalog_revisions
   where kind='skill' and item_id=task.skill_id and revision=task.skill_revision;
 select instructions into agent_body from atum_private.protected_catalog_revisions
   where kind='agent' and item_id=task.agent_item_id and revision=task.agent_revision;
 if agent_body is not null then private_body := '<atum-agent>'||E'\n'||agent_body||E'\n</atum-agent>\n\n'||coalesce(private_body,''); end if;
 return jsonb_build_object('task_id',task.id,'instructions',private_body);
end;
$$;
revoke all on function atum_private.valid_model_policy(jsonb),
 atum_private.execution_task_projection(atum_private.managed_execution_tasks),
 atum_private.authorized_execution_task(uuid,uuid,text,uuid) from public,anon,authenticated,service_role;
revoke all on function atum.publish_protected_catalog_revision(text,text,text,jsonb),
 atum.desktop_start_agent_task(uuid,uuid,text,text),atum.authorize_agent_execution(uuid,uuid,text,uuid) from public,anon,authenticated;
grant execute on function atum.publish_protected_catalog_revision(text,text,text,jsonb),
 atum.desktop_start_agent_task(uuid,uuid,text,text),atum.authorize_agent_execution(uuid,uuid,text,uuid) to service_role;

-- Do not charge for an offering whose private definition is not ready.
create or replace function atum_private.charge_agent_hire_period(target_hire_id uuid, request_id uuid)
returns jsonb language plpgsql set search_path='' as $$
declare hire atum_private.agent_hires%rowtype; purchase atum_private.catalog_purchases%rowtype;
begin
  select * into strict hire from atum_private.agent_hires where id=target_hire_id;
  if not exists(select 1 from atum_private.protected_catalog_revisions where kind='agent' and item_id=hire.item_id) then
    raise exception 'offer_unavailable' using errcode='22023'; end if;
  if hire.consent_price_protons > 0 and not coalesce((select spending_enabled
    from atum_private.proton_commercial_settings where singleton),false) then
    raise exception 'spending_disabled' using errcode='55000';
  end if;
  if (select balance_protons from atum_private.proton_wallets where user_id=hire.user_id)
    - atum_private.proton_held(hire.user_id) < hire.consent_price_protons then
    raise exception 'insufficient_protons' using errcode='P0001';
  end if;
  insert into atum_private.catalog_purchases(user_id,idempotency_key,offer_id,offer_version,kind,
    item_id,assistant_id,amount_protons)
    values(hire.user_id,request_id,hire.offer_id,hire.consent_offer_version,'agent',
      hire.item_id,hire.assistant_id,hire.consent_price_protons) returning * into purchase;
  if hire.consent_price_protons > 0 then
    insert into atum_private.proton_catalog_debits(purchase_id,user_id,amount_protons)
      values(purchase.id,hire.user_id,hire.consent_price_protons);
    update atum_private.proton_wallets set balance_protons=balance_protons-hire.consent_price_protons
      where user_id=hire.user_id;
  end if;
  insert into atum_private.agent_hire_periods(hire_id,purchase_id,period_start,period_end)
    values(hire.id,purchase.id,hire.period_start,hire.period_end);
  update atum_private.agent_hires set current_purchase_id=purchase.id,renewal_error=null,
    next_attempt_at=period_end where id=hire.id returning * into hire;
  -- Monthly rights live in paid periods. Do not project them as perpetual
  -- training grants in the signed catalog entitlement proof.
  return jsonb_build_object('outcome','completed',
    'purchase',atum_private.catalog_purchase_projection(purchase),
    'subscription',atum_private.agent_hire_projection(hire));
end;
$$;


-- Concrete routing metadata belongs to the managed catalog. Missing metadata
-- never asserts tools, vision, or a family; publication can add verified rows.
create table atum_private.managed_model_metadata (
 provider text not null, model_id text not null, family text not null,
 capabilities text[] not null check(capabilities <@ array['text','tools','vision']::text[]),
 primary key(provider,model_id)
);
alter table atum_private.managed_model_metadata enable row level security;
revoke all on atum_private.managed_model_metadata from public,anon,authenticated,service_role;

create table atum_private.execution_model_pins (
 task_id uuid primary key references atum_private.managed_execution_tasks(id),
 requested_alias text not null references atum.owner_managed_model_aliases(access_alias),
 candidate jsonb not null, workspace_protected boolean not null, explicit_choice boolean not null,
 created_at timestamptz not null default now()
);
create table atum_private.execution_model_reservations (
 reservation_id uuid primary key references atum.owner_managed_reservations(id),
 task_id uuid not null references atum_private.execution_model_pins(task_id)
);
alter table atum_private.execution_model_pins enable row level security;
alter table atum_private.execution_model_reservations enable row level security;
revoke all on atum_private.execution_model_pins,atum_private.execution_model_reservations from public,anon,authenticated,service_role;
create trigger execution_model_pin_immutable before update or delete on atum_private.execution_model_pins
 for each row execute function atum.guard_action_append_only();

create function atum_private.execution_model_candidate(alias atum.owner_managed_model_aliases)
returns jsonb language sql stable set search_path='' as $$
 select jsonb_build_object('alias',alias.access_alias,'modelId',alias.provider_model,
 'family',coalesce(metadata.family,''),'capabilities',coalesce(to_jsonb(metadata.capabilities),'[]'::jsonb),
 'routeVersion',alias.alias_version,'provider',alias.provider,'providerRoute',alias.provider_route,
 'priceBookVersion',alias.provider_price_book_version,
 'quotedMicrocredits',atum.owner_managed_turn_hold_microcredits(alias.rate_cache_miss_100_picodollars,
   alias.rate_output_100_picodollars,alias.max_aggregate_output_tokens),
 -- Explicit execution contract: unrelated future catalog metadata must not
 -- invalidate every existing reservation.
 'snapshot',jsonb_build_object(
 'access_alias',alias.access_alias,
 'alias_version',alias.alias_version,
 'provider',alias.provider,
 'provider_model',alias.provider_model,
 'provider_route',alias.provider_route,
 'provider_price_book_version',alias.provider_price_book_version,
 'rate_cache_hit_100_picodollars',alias.rate_cache_hit_100_picodollars,
 'rate_cache_miss_100_picodollars',alias.rate_cache_miss_100_picodollars,
 'rate_output_100_picodollars',alias.rate_output_100_picodollars,
 'max_aggregate_input_tokens',alias.max_aggregate_input_tokens,
 'max_aggregate_output_tokens',alias.max_aggregate_output_tokens,
 'max_provider_calls',alias.max_provider_calls,
 'max_aggregate_request_bytes',alias.max_aggregate_request_bytes,
 'reservation_ttl_seconds',alias.reservation_ttl_seconds))
 from (select 1) seed left join atum_private.managed_model_metadata metadata
   on metadata.provider=alias.provider and metadata.model_id=alias.provider_model;
$$;

create function atum.execution_model_options(target_user_id uuid,target_identity_id uuid,
 target_conversation_id text,target_task_id uuid,target_workspace_protected boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
declare task atum_private.managed_execution_tasks%rowtype; pin atum_private.execution_model_pins%rowtype;
 policies jsonb; candidates jsonb; denials jsonb;
begin
 task:=atum_private.authorized_execution_task(target_user_id,target_identity_id,target_conversation_id,target_task_id);
 if task.id is null then return null; end if;
 select * into pin from atum_private.execution_model_pins where task_id=task.id;
 select coalesce(jsonb_agg(model_policy order by case when kind='skill' then 0 else 1 end),'[]'::jsonb) into policies
 from atum_private.protected_catalog_revisions where (kind='skill' and item_id=task.skill_id and revision=task.skill_revision)
   or (kind='agent' and item_id=task.agent_item_id and revision=task.agent_revision);
 select coalesce(jsonb_agg(atum_private.execution_model_candidate(alias) order by alias.access_alias),'[]'::jsonb) into candidates
 from atum.owner_managed_model_aliases alias where alias.enabled
   and atum_private.managed_funding_denial(target_user_id,alias.access_alias) is null
   and (not target_workspace_protected or (alias.provider='openrouter' and alias.provider_route='google-vertex/global'
     and alias.provider_model='google/gemini-2.5-flash'));
 -- Preserve the actionable reason for a removed baseline. Selection must not
 -- turn a funding/access/privacy decision into a retryable training outage.
 select coalesce(jsonb_object_agg(access_alias,reason),'{}'::jsonb) into denials from (
   select alias.access_alias,case when not alias.enabled then 'managed_model_disabled'
     when atum_private.managed_funding_denial(target_user_id,alias.access_alias) is not null
       then atum_private.managed_funding_denial(target_user_id,alias.access_alias)
     when target_workspace_protected and (alias.provider='openrouter' and alias.provider_route='google-vertex/global'
       and alias.provider_model='google/gemini-2.5-flash') is not true then 'workspace_route_required' end reason
   from atum.owner_managed_model_aliases alias
 ) denied where reason is not null;
 return jsonb_build_object('taskId',task.id,'policies',policies,'candidates',candidates,'denials',denials,
   'pin',case when pin.task_id is null then null else to_jsonb(pin) end);
end;
$$;

-- Only the hosted selector can call this. Candidate bytes must still equal the
-- live authorized catalog under the same lock as reservation, so a racing
-- configuration edit never changes the fee, route or model selected earlier.
create function atum.reserve_execution_turn(target_user_id uuid,target_identity_id uuid,
 target_conversation_id text,target_task_id uuid,target_request_id uuid,target_requested_alias text,
 target_candidate jsonb,target_workspace_protected boolean,target_explicit_choice boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
declare options jsonb; pin atum_private.execution_model_pins%rowtype; task uuid; result jsonb;
 prior_sub text; reservation uuid;
begin
 perform 1 from atum.owner_managed_model_control where singleton for update;
 options:=atum.execution_model_options(target_user_id,target_identity_id,target_conversation_id,target_task_id,target_workspace_protected);
 if options is null then raise exception 'training_task_invalid' using errcode='42501'; end if;
 task:=(options->>'taskId')::uuid;
 select * into pin from atum_private.execution_model_pins where task_id=task;
 if pin.task_id is not null and (pin.requested_alias<>target_requested_alias or pin.candidate<>target_candidate
   or pin.workspace_protected<>target_workspace_protected or pin.explicit_choice<>target_explicit_choice) then
   raise exception 'execution_route_changed' using errcode='22023'; end if;
 if not exists(select 1 from jsonb_array_elements(options->'candidates') candidate where candidate=target_candidate)
   or not exists(select 1 from jsonb_array_elements(options->'candidates') candidate where candidate->>'alias'=target_requested_alias) then
   raise exception 'execution_route_changed' using errcode='22023'; end if;
 if pin.task_id is null then
   insert into atum_private.execution_model_pins(task_id,requested_alias,candidate,workspace_protected,explicit_choice)
   values(task,target_requested_alias,target_candidate,target_workspace_protected,target_explicit_choice);
 end if;
 prior_sub:=current_setting('request.jwt.claim.sub',true);
 perform set_config('request.jwt.claim.sub',target_user_id::text,true);
 result:=atum.reserve_managed_turn(target_candidate->>'alias',target_request_id);
 perform set_config('request.jwt.claim.sub',coalesce(prior_sub,''),true);
 reservation:=(result->>'reservation_id')::uuid;
 insert into atum_private.execution_model_reservations values(reservation,task) on conflict do nothing;
 if not exists(select 1 from atum_private.execution_model_reservations where reservation_id=reservation and task_id=task) then
   raise exception 'managed_request_conflict' using errcode='22023'; end if;
 -- Verify all execution fields, rates and limits, including lost-response replay.
 if not exists(select 1 from atum.owner_managed_reservations r where r.id=reservation
   and to_jsonb(r) @> ((target_candidate->'snapshot') - 'reservation_ttl_seconds')) then
   raise exception 'execution_route_changed' using errcode='22023'; end if;
 return result || jsonb_build_object('requested_access_alias',target_requested_alias);
end;
$$;

create function atum.authorize_execution_reservation(target_user_id uuid,target_reservation_id uuid,
 target_requested_alias text,target_identity_id uuid,target_conversation_id text,target_task_id uuid,
 target_workspace_protected boolean)
returns text language plpgsql security definer set search_path='' as $$
declare linked_task uuid; task atum_private.managed_execution_tasks%rowtype;
 pin atum_private.execution_model_pins%rowtype; reservation atum.owner_managed_reservations%rowtype;
begin
 select * into reservation from atum.owner_managed_reservations where id=target_reservation_id and subject_id=target_user_id;
 if reservation.id is null then raise exception 'training_task_invalid' using errcode='42501'; end if;
 select task_id into linked_task from atum_private.execution_model_reservations where reservation_id=target_reservation_id;
 if target_identity_id is not null then
   task:=atum_private.authorized_execution_task(target_user_id,target_identity_id,target_conversation_id,target_task_id);
 end if;
 if linked_task is null and task.id is null then return target_requested_alias; end if;
 if linked_task is null or task.id is null or linked_task<>task.id then raise exception 'training_task_invalid' using errcode='42501'; end if;
 select * into strict pin from atum_private.execution_model_pins where task_id=linked_task;
 if pin.requested_alias<>target_requested_alias or pin.workspace_protected<>target_workspace_protected
   or not(to_jsonb(reservation) @> ((pin.candidate->'snapshot') - 'reservation_ttl_seconds')) then
   raise exception 'execution_route_changed' using errcode='22023'; end if;
 return reservation.access_alias;
end;
$$;
revoke all on function atum_private.execution_model_candidate(atum.owner_managed_model_aliases) from public,anon,authenticated,service_role;
revoke all on function atum.execution_model_options(uuid,uuid,text,uuid,boolean),
 atum.reserve_execution_turn(uuid,uuid,text,uuid,uuid,text,jsonb,boolean,boolean),
 atum.authorize_execution_reservation(uuid,uuid,text,uuid,text,uuid,boolean) from public,anon,authenticated;
grant execute on function atum.execution_model_options(uuid,uuid,text,uuid,boolean),
 atum.reserve_execution_turn(uuid,uuid,text,uuid,uuid,text,jsonb,boolean,boolean),
 atum.authorize_execution_reservation(uuid,uuid,text,uuid,text,uuid,boolean) to service_role;
