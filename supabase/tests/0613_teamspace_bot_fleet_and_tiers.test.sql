begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

select ok(c.relrowsecurity and not exists (
  select 1 from aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a where a.grantee <> c.relowner
), c.relname || ' has RLS and owner-only table privileges')
from pg_class c where c.oid in (
  'atum_private.company_bots'::regclass, 'atum_private.company_bot_channel_admissions'::regclass,
  'atum_private.company_channel_leads'::regclass
);
select ok(p.prosecdef and p.proconfig @> array['search_path=pg_catalog, pg_temp'] and
  (select array_agg(a.grantee order by a.grantee)
   from aclexplode(p.proacl) a where a.grantee <> p.proowner) = array['service_role'::regrole::oid],
  p.proname || ' has service-only execution')
from pg_proc p where p.pronamespace = 'atum'::regnamespace and
  (p.proname ~ '^company_bot_(list|create|update|retire|ensure_default_cos|channel_admit|channel_revoke)$'
   or p.proname in ('company_effective_tier','company_channel_lead_set','company_channel_lead_remove'));
select ok(p.prosecdef and p.proconfig @> array['search_path=pg_catalog, pg_temp'] and
  (select array_agg(a.grantee order by a.grantee)
   from aclexplode(p.proacl) a where a.grantee <> p.proowner) = array['atum_ratelimit_preparer'::regrole::oid],
  'operator map has exactly the rate-limit preparer grant')
from pg_proc p where p.oid = 'atum.invite_guard_company_bots()'::regprocedure;
select ok(p.prosecdef and not exists (
  select 1 from aclexplode(p.proacl) a where a.grantee <> p.proowner
    and a.grantee is distinct from to_regrole('atum_gateway_billing')::oid
), 'billing readiness is private to the gateway login when installed')
from pg_proc p where p.oid = 'atum.company_bot_key_ready(uuid,uuid)'::regprocedure;
select is((select model || '/' || (definition->>'model_alias') from atum_private.company_agent_listings
  where offer_id = 'c1947ede-839f-442e-b5dd-b1d851d2dc9d'),
  'openai/gpt-6-luna/openai/gpt-6-luna','published listing and definition use the plain model');

create function pg_temp.id(k text) returns uuid language sql as $$ select current_setting('fleet.' || k)::uuid $$;
select set_config('fleet.owner',atum.matrix_resolve_principal('https://auth.atumplatform.com/','FleetOwner0613')->>'principal',true);
select set_config('fleet.member',atum.matrix_resolve_principal('https://auth.atumplatform.com/','FleetMember0613')->>'principal',true);
select set_config('fleet.other',atum.matrix_resolve_principal('https://auth.atumplatform.com/','FleetOther0613')->>'principal',true);
with org as (insert into atum.principals(kind) values ('organization') returning id)
select set_config('fleet.company',id::text,true) from org;
insert into atum_private.company_workspaces(principal,issuer,display_name,owner,created_by,avatar_uri,avatar_revision)
values (pg_temp.id('company'),'https://auth.atumplatform.com/','Fleet 0613',pg_temp.id('owner'),pg_temp.id('owner'),'mxc://atumplatform.com/FleetLogo',1);
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at) values
  (pg_temp.id('company'),pg_temp.id('owner'),'admin','active',pg_temp.id('owner'),now()),
  (pg_temp.id('company'),pg_temp.id('member'),'member','active',pg_temp.id('owner'),now()),
  (pg_temp.id('company'),pg_temp.id('other'),'member','active',pg_temp.id('owner'),now());

select set_config('fleet.cos',id::text,true) from atum_private.company_bots where company = pg_temp.id('company') and is_default_cos;
select is((select audience_tier || '/' || avatar_mode || '/' || state from atum_private.company_bots where id = pg_temp.id('cos')),
  'owner_admin/company_logo/provisioning','workspace creation provisions its default Owner/Admin CoS');
select is(atum.company_bot_ensure_default_cos(pg_temp.id('owner'),pg_temp.id('company'))->>'id',
  pg_temp.id('cos')::text,'ensure is idempotent');
select is(atum.company_bot_ensure_default_cos(pg_temp.id('owner'),pg_temp.id('company'))->>'avatar_url',
  null,'0648 D9: canonical bot avatar is independent of company logo');
select throws_ok($$select atum.company_bot_update(pg_temp.id('owner'),pg_temp.id('company'),pg_temp.id('cos'),1,
  '{"avatarMode":"custom","avatarUrl":"https://example.test/bot.png"}')$$,
  'P0001','matrix_invalid','0648 narrows canonical bot: identity fields rejected via fleet API');
select is(atum.company_bot_update(pg_temp.id('owner'),pg_temp.id('company'),pg_temp.id('cos'),1,'{"state":"paused"}')->>'state',
  'paused','owner can pause canonical bot via fleet API');
select throws_ok($$select atum.company_bot_update(pg_temp.id('owner'),pg_temp.id('company'),pg_temp.id('cos'),1,'{"state":"paused"}')$$,
  'PT409','fleet_conflict','a stale bot revision changes nothing');
select throws_ok($$select atum.company_bot_update(pg_temp.id('owner'),pg_temp.id('company'),pg_temp.id('cos'),2,'{"audienceTier":"members"}')$$,
  'P0001','matrix_invalid','the update RPC cannot move an existing bot to another tier');
select throws_ok($$update atum_private.company_bots set audience_tier='members' where id=pg_temp.id('cos')$$,
  'P0001','fleet_identity_immutable','direct trusted updates also preserve the fixed tier');
select throws_ok($$select atum.company_bot_retire(pg_temp.id('owner'),pg_temp.id('company'),pg_temp.id('cos'),2)$$,
  'PT409','fleet_conflict','the default CoS cannot be retired through the fleet API');
select throws_ok($$select atum.company_bot_list(pg_temp.id('member'),pg_temp.id('company'))$$,
  'P0001','matrix_denied','ordinary members cannot read fleet administration');
select throws_ok($$select atum.company_bot_create(pg_temp.id('owner'),pg_temp.id('company'),
  '{"botKind":"custom","audienceTier":"members","displayName":"Wrong model","roleTitle":"Helper","modelAlias":"custom-model"}')$$,
  'P0001','matrix_invalid','unrecognized model names are refused');

select set_config('fleet.members_bot',atum.company_bot_create(pg_temp.id('owner'),pg_temp.id('company'),
  '{"botKind":"custom","audienceTier":"members","displayName":"Helper","roleTitle":"Helper","handle":"fleet_test_bot"}')->>'id',true);
select set_config('fleet.external_bot',atum.company_bot_create(pg_temp.id('owner'),pg_temp.id('company'),
  '{"botKind":"front_desk","audienceTier":"external","displayName":"Desk","roleTitle":"Front desk"}')->>'id',true);
select throws_ok($$select atum.company_bot_create(pg_temp.id('owner'),pg_temp.id('company'),
  '{"botKind":"custom","audienceTier":"leadership","displayName":"Extra","roleTitle":"Helper"}')$$,
  'PT409','fleet_cap_reached','default fleet cap counts the default CoS');
update atum_private.company_workspaces set bot_fleet_cap = 25 where principal = pg_temp.id('company');
select set_config('fleet.leader_bot',atum.company_bot_create(pg_temp.id('owner'),pg_temp.id('company'),
  '{"botKind":"custom","audienceTier":"leadership","displayName":"Leadership","roleTitle":"Helper"}')->>'id',true);

with channels as (
  insert into atum_private.company_channels(company,display_name,visibility,bot_audience_tier,state,created_by)
  select pg_temp.id('company'), name, visibility, tier,'active',pg_temp.id('owner')
  from (values ('general','public','members'),('project','private','members'),
    ('ownership','private','owner_admin'),('leaders','private','leadership'),('external','private','external'))
  c(name,visibility,tier) returning id, display_name
) select set_config('fleet.' || display_name,id::text,true) from channels;
insert into atum_private.company_channel_admissions(company,channel,member,membership_epoch,generation,state)
values (pg_temp.id('company'),pg_temp.id('general'),pg_temp.id('member'),1,1,'active')
on conflict (company,channel,member) do nothing;

select throws_ok($$select atum.company_bot_channel_admit(pg_temp.id('owner'),pg_temp.id('company'),pg_temp.id('cos'),pg_temp.id('general'),0)$$,
  'PT409','fleet_channel_incompatible','public General excludes the all-access CoS');
select throws_ok($$select atum.company_bot_channel_admit(pg_temp.id('owner'),pg_temp.id('company'),pg_temp.id('leader_bot'),pg_temp.id('project'),0)$$,
  'PT409','fleet_channel_incompatible','private member channels also exclude leadership bots');
select throws_ok($$select atum.company_bot_channel_admit(pg_temp.id('owner'),pg_temp.id('company'),pg_temp.id('external_bot'),pg_temp.id('general'),0)$$,
  'PT409','fleet_channel_incompatible','external bots cannot enter internal rooms');
select lives_ok($$select atum.company_bot_channel_admit(pg_temp.id('owner'),pg_temp.id('company'),pg_temp.id('cos'),pg_temp.id('ownership'),0)$$,
  'Owner/Admin CoS can be admitted to its tier');
select lives_ok($$select atum.company_bot_channel_admit(pg_temp.id('owner'),pg_temp.id('company'),pg_temp.id('external_bot'),pg_temp.id('external'),0)$$,
  'external bot can be admitted to its dedicated tier');
select lives_ok($$select atum.company_bot_channel_admit(pg_temp.id('owner'),pg_temp.id('company'),pg_temp.id('members_bot'),pg_temp.id('general'),0)$$,
  'members bot can enter its public channel');
select lives_ok($$select atum.company_bot_channel_admit(pg_temp.id('owner'),pg_temp.id('company'),pg_temp.id('members_bot'),pg_temp.id('project'),0)$$,
  'same members bot can enter another private channel of its tier');
select throws_ok($$select atum.company_bot_channel_revoke(pg_temp.id('owner'),pg_temp.id('company'),pg_temp.id('members_bot'),pg_temp.id('project'),0)$$,
  'PT409','fleet_conflict','stale channel CAS fails');
select is(atum.company_bot_channel_revoke(pg_temp.id('owner'),pg_temp.id('company'),pg_temp.id('members_bot'),pg_temp.id('project'),1)->>'active',
  'false','revoking one channel keeps its CAS tombstone');

select is(atum.company_channel_lead_set(pg_temp.id('owner'),pg_temp.id('company'),pg_temp.id('general'),pg_temp.id('member'),0)->>'active',
  'true','admin assigns a lead to an admitted member');
select is(atum.company_effective_tier(pg_temp.id('company'),pg_temp.id('member'),pg_temp.id('general')),
  'team_lead','lead resolves in its channel');
select is(atum.company_effective_tier(pg_temp.id('company'),pg_temp.id('member'),null),
  'members','lead remains an ordinary company member');
select throws_ok($$select atum.company_channel_lead_set(pg_temp.id('member'),pg_temp.id('company'),pg_temp.id('general'),pg_temp.id('other'),0)$$,
  'P0001','matrix_denied','lead cannot delegate company authority');
select is(atum.company_channel_lead_remove(pg_temp.id('owner'),pg_temp.id('company'),pg_temp.id('general'),pg_temp.id('member'),1)->>'active',
  'false','explicit lead removal increments its CAS');
select lives_ok($$select atum.company_channel_lead_set(pg_temp.id('owner'),pg_temp.id('company'),pg_temp.id('general'),pg_temp.id('member'),2)$$,
  'lead can be reappointed with the current CAS');
update atum_private.company_memberships set state='revoking'
where company=pg_temp.id('company') and member=pg_temp.id('member');
select is((select count(*) from atum_private.company_channel_leads where company = pg_temp.id('company')),
  0::bigint,'offboarding removes lead authority');
select throws_ok($$select atum.company_effective_tier(pg_temp.id('company'),pg_temp.id('member'),pg_temp.id('general'))$$,
  'P0001','matrix_denied','offboarded lead cannot resolve channel authority');

-- Ownership changes use the existing v1.3 owner-transfer CAS.
select lives_ok($$select atum.company_admin_command(pg_temp.id('owner'),'transfer-owner',pg_temp.id('company'),null,
  jsonb_build_object('requestId',gen_random_uuid(),'targetMemberRef',atum_private.company_member_ref(pg_temp.id('company'),pg_temp.id('other')),
    'expectedAuthorityGeneration',(select generation from atum_private.company_workspaces where principal=pg_temp.id('company'))))$$,
  'existing ownership transfer completes');
update atum_private.company_memberships set state='removed' where company=pg_temp.id('company') and member=pg_temp.id('owner');
select is(atum.company_bot_ensure_default_cos(pg_temp.id('other'),pg_temp.id('company'))->>'id',
  pg_temp.id('cos')::text,'new owner sees the same CoS after creator offboarding');

select set_config('fleet.agent',(select agent::text from atum_private.company_bots where id=pg_temp.id('members_bot')),true);
select set_config('fleet.executor',gen_random_uuid()::text,true);
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
values (pg_temp.id('company'),pg_temp.id('agent'),'https://auth.atumplatform.com/','FleetBot0613',
  '@agent-06130000000000000001:atumplatform.com');
insert into atum.matrix_executors(id,owner,device,operation_id,state,agent,kind)
values (pg_temp.id('executor'),pg_temp.id('company'),'FLEET0613',gen_random_uuid(),'active',pg_temp.id('agent'),'company_bot');
update atum_private.company_bots set executor = pg_temp.id('executor'), state = 'active' where id=pg_temp.id('members_bot');
select is(atum.invite_guard_company_bots()->'@agent-06130000000000000001:atumplatform.com',
  jsonb_build_object('mxid','@agent-06130000000000000001:atumplatform.com','company_id',pg_temp.id('company'),
    'audience_tier','members','public_discoverable',false),'only active bound bots are exported to Synapse');
update atum_private.company_funding_policy set enabled=false where company=pg_temp.id('company');
select ok(not atum.company_bot_key_ready(pg_temp.id('company'),pg_temp.id('agent')),'disabled funding fails closed');
update atum_private.company_funding_policy set enabled=true where company=pg_temp.id('company');
select ok(atum.company_bot_key_ready(pg_temp.id('company'),pg_temp.id('agent')),'active funded bot is key-ready');
select ok(not atum.company_bot_key_ready(pg_temp.id('other'),pg_temp.id('agent')),'foreign payer is refused');
select is(atum.company_key_recovery_name(pg_temp.id('company'),pg_temp.id('agent')),
  'atum-company-' || pg_temp.id('company')::text || '-' || pg_temp.id('agent')::text,'fleet recovery name is per agent');

-- The creator FK can clear provenance even after the bot's executor stops.
update atum.matrix_executors set state='revoking' where id=pg_temp.id('executor');
with creator as (insert into atum.principals(kind) values ('human') returning id)
update atum_private.company_bots b set created_by=creator.id from creator
where b.company=pg_temp.id('company') and b.id=pg_temp.id('members_bot');
select lives_ok($$delete from atum.principals where id=(
  select created_by from atum_private.company_bots where id=pg_temp.id('members_bot')
)$$, 'creator erasure can clear provenance while the executor is inactive');
select ok((select created_by is null and state='active' and revision=1
  from atum_private.company_bots where id=pg_temp.id('members_bot')),
  'clearing provenance preserves bot state and revision');
select is(atum.company_bot_update(pg_temp.id('other'),pg_temp.id('company'),pg_temp.id('members_bot'),1,
  '{"state":"paused"}')->>'state', 'paused', 'the bot can be paused after losing its executor');
select throws_ok($$select atum.company_bot_update(pg_temp.id('other'),pg_temp.id('company'),pg_temp.id('members_bot'),2,
  '{"state":"active"}')$$, 'PT409','fleet_conflict','resuming with an inactive executor reports a conflict');
update atum.matrix_executors set state='active' where id=pg_temp.id('executor');
select is(atum.company_bot_update(pg_temp.id('other'),pg_temp.id('company'),pg_temp.id('members_bot'),2,
  '{"state":"active"}')->>'state', 'active', 'resuming with an active executor succeeds');

update atum_private.company_channels set state='archived',archived_at=now() where id=pg_temp.id('general');
select ok(not exists (select 1 from atum_private.company_bot_channel_admissions
  where channel=pg_temp.id('general') and active),'archiving invalidates active bot admissions');
insert into atum_private.company_channel_admissions(company,channel,member,membership_epoch,generation,state)
values (pg_temp.id('company'),pg_temp.id('project'),pg_temp.id('other'),1,1,'active')
on conflict (company,channel,member) do nothing;
select lives_ok($$select atum.company_channel_lead_set(pg_temp.id('other'),pg_temp.id('company'),pg_temp.id('project'),pg_temp.id('other'),0)$$,
  'a separate channel has its own lead grant');
update atum_private.company_channels set state='archived',archived_at=now() where id=pg_temp.id('project');
select ok(not exists (select 1 from atum_private.company_channel_leads where channel=pg_temp.id('project')),
  'archiving removes channel-scoped leads');
select is(atum.company_bot_retire(pg_temp.id('other'),pg_temp.id('company'),pg_temp.id('members_bot'),3)->>'state',
  'retired','the transferred owner can retire a custom bot');
select ok(not atum.company_bot_key_ready(pg_temp.id('company'),pg_temp.id('agent')),'retired bot is no longer key-ready');
select ok(not (atum.invite_guard_company_bots() ? '@agent-06130000000000000001:atumplatform.com'),'retired bot leaves Synapse export');

select set_config('fleet.legacy_agent',agent::text,true), set_config('fleet.legacy_executor',executor::text,true)
from atum_private.company_ai_identity_jobs where company = pg_temp.id('company');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
values (pg_temp.id('company'),pg_temp.id('legacy_agent'),'https://auth.atumplatform.com/','FleetLegacy0613',
  '@agent-06130000000000000002:atumplatform.com');
insert into atum.matrix_executors(id,owner,device,operation_id,state,agent,kind)
values (pg_temp.id('legacy_executor'),pg_temp.id('company'),'LEGACY0613',gen_random_uuid(),'active',pg_temp.id('legacy_agent'),'company_ai');
insert into atum_private.company_ai_agents(company,agent,executor,state)
values (pg_temp.id('company'),pg_temp.id('legacy_agent'),pg_temp.id('legacy_executor'),'ready');
select ok(exists (
  select 1 from jsonb_array_elements(atum.company_bot_list(pg_temp.id('other'),pg_temp.id('company'))->'bots') row
  where row->>'agent' = pg_temp.id('legacy_agent')::text and row @> '{"legacy":true,"audience_tier":"members","is_default_cos":false}'
), 'existing shared CoS is projected without becoming the privileged default');
select is(atum.company_bot_key_ready(pg_temp.id('company'),pg_temp.id('legacy_agent')),
  atum.company_pilot_key_ready(pg_temp.id('company'),pg_temp.id('legacy_agent')),
  'legacy billing uses the original runtime and tariff predicate');

with org as (insert into atum.principals(kind) values ('organization') returning id)
select set_config('fleet.erasure_company',id::text,true) from org;
insert into atum_private.company_workspaces(principal,issuer,display_name,owner,created_by)
values (pg_temp.id('erasure_company'),'https://auth.atumplatform.com/','Disposable Fleet',pg_temp.id('other'),pg_temp.id('other'));
delete from atum_private.company_funding_policy where company=pg_temp.id('erasure_company');
delete from atum_private.company_ai_identity_jobs where company=pg_temp.id('erasure_company');
delete from atum_private.company_workspaces where principal=pg_temp.id('erasure_company');
select ok(not exists(select 1 from atum_private.company_bots where company=pg_temp.id('erasure_company')),
  'deleting the workspace cascades its company-owned fleet');

select * from finish();
rollback;
