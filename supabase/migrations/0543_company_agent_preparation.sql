begin;
create function atum_private.company_agent_prepare_scope(p_agent uuid,p_ignore_window boolean) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.agent_runtime; h atum_private.company_agent_hires;
 a atum_private.company_agent_admissions; w atum_private.company_workspaces;
begin
 if not exists(select 1 from atum_private.company_hire_policy where enabled and company=(select owner from atum_private.agent_runtime where agent=p_agent)) then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 select * into r from atum_private.agent_runtime where agent=p_agent for share;
 if not found or r.runtime<>'hermes' or r.state not in ('active','moving') or r.generation<1 or r.computer is null or r.incarnation is null then raise exception 'matrix_denied'; end if;
 select * into h from atum_private.company_agent_hires where agent=p_agent and company=r.owner for share;
 if not found or not ((h.state in ('ready','ending') and h.paid_through_at>clock_timestamp()) or (h.state='preparing' and (h.created_at+interval '30 minutes'>clock_timestamp() or p_ignore_window))) then raise exception 'matrix_denied'; end if;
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


revoke all on function atum_private.company_agent_prepare_scope(uuid,boolean) from public,anon,authenticated,service_role;
-- Discovery may prepare an unpaid hire inside its 30-minute window.
-- Turn/effect/source authority still requires company_agent_scope (paid ready only).
create or replace function atum_private.company_runtime_scope(p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if exists(select 1 from atum_private.cloud_enrollments where agent=p_agent and kind='company_agent') then
 return atum_private.company_agent_prepare_scope(p_agent,false); end if;
 return atum_private.company_runtime_scope_pre_0542(p_agent);
end $$;
alter function atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint) rename to company_pre_0543_host_account;
revoke all on function atum.company_pre_0543_host_account(uuid,uuid,text,uuid,uuid,bigint) from public,anon,authenticated,service_role;
create function atum.agent_runtime_host_account(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid,p_agent uuid,p_generation bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb; result jsonb;
begin
 if not exists(select 1 from atum_private.cloud_enrollments where agent=p_agent and kind='company_agent') then
 return atum.company_pre_0543_host_account(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation); end if;
 -- p_digest authenticates the host via the existing snapshot, NOT an image hash.
 if not exists(select 1 from jsonb_array_elements(atum.agent_runtime_host_snapshot(p_computer,p_incarnation,p_digest)) r
 where r->>'owner'=p_owner::text and r->>'agent'=p_agent::text and (r->>'generation')::bigint=p_generation)
 then raise exception 'runtime_binding_invalid'; end if;
 b:=atum_private.company_agent_prepare_scope(p_agent,false);
 if (b->>'owner',b->>'computer',b->>'incarnation',(b->>'generation')::bigint)
 is distinct from (p_owner::text,p_computer::text,p_incarnation::text,p_generation) then raise exception 'runtime_binding_invalid'; end if;
 select jsonb_build_object('ownerPrincipal',p_owner,'agentPrincipal',p_agent,'executorId',h.executor,
 'mxid',m.matrix_user,'agentUserId',m.matrix_user,'ownerUserId',null,'ownerRoom',cr.room,
 'isMain',false,'isNew',false,'ownerTimeZone','Asia/Ho_Chi_Minh','ownerLanguage','vi',
 'googleConnected',false,'firstLearningAdmitted',false,'model',h.model,
 'persona',h.definition->>'soul','privateInstructions','','listingSkills',h.skills,
 'matrixSession',false,'companyBinding',b,'companyRole','company-agent') into result
 from atum_private.company_agent_hires h
 join atum.matrix_agents m on m.owner=h.company and m.principal=h.agent
 join atum_private.company_channel_rooms cr on cr.company=h.company and cr.channel=(b->>'channelId')::uuid
 where h.id=(b->>'hireId')::uuid;
 if result is null then raise exception 'runtime_binding_invalid'; end if;
 return result;
end $$;
revoke all on function atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint) from public,anon,authenticated;
grant execute on function atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint) to service_role;
do $$ begin
 if exists(select 1 from pg_roles where rolname='atum_host_bridge') then
 execute 'revoke all on function atum.company_pre_0543_host_account(uuid,uuid,text,uuid,uuid,bigint) from atum_host_bridge';
 execute 'grant execute on function atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint) to atum_host_bridge';
 end if;
end $$;
-- Company turn admission already selects a meter by payer AND agent (0533).
-- Preserve the owner and guest uniqueness contracts; let CoS and specialist
-- meters coexist without pooling their per-agent task ceilings.
drop index atum_private.hermes_one_spendable_key;
create unique index hermes_one_spendable_key on atum_private.hermes_usage_keys(payer,purpose)
 where audience_type='owner' and (state->>'final')::boolean is not true;
create unique index hermes_one_company_agent_key on atum_private.hermes_usage_keys(payer,agent,purpose)
 where audience_type='company' and (state->>'final')::boolean is not true;
-- Expose the minimal recovery-name fact instead of granting billing SELECT on
-- the company identity registry. Preserve the established CoS provider name.
create function atum.company_key_recovery_name(p_company uuid,p_agent uuid) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not atum.company_pilot_key_ready(p_company,p_agent) then raise exception 'matrix_denied'; end if;
 if exists(select 1 from atum_private.company_ai_agents where company=p_company and agent=p_agent) then
 return 'atum-owner-'||p_company::text; end if;
 return 'atum-company-'||p_company::text||'-'||p_agent::text;
end $$;
revoke all on function atum.company_key_recovery_name(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.company_key_recovery_name(uuid,uuid) to service_role;
do $$ begin
 if exists(select 1 from pg_roles where rolname='atum_gateway_billing') then
 grant select on table atum_private.guest_contacts to atum_gateway_billing;
 drop policy if exists atum_gateway_billing_select on atum_private.guest_contacts;
 create policy atum_gateway_billing_select on atum_private.guest_contacts for select to atum_gateway_billing using (true);
 grant execute on function atum.company_key_recovery_name(uuid,uuid),atum.company_pilot_key_ready(uuid,uuid),
 atum.company_usage_ceiling(uuid,uuid),atum.guest_usage_ceiling(uuid,uuid,uuid,text),
 atum_private.s2_company_turn_expire_one() to atum_gateway_billing;
 end if;
end $$;
notify pgrst,'reload schema';
commit;
