-- 0335: account-wide subscription provider connections (R1, OpenCode Go). One owner row per
-- provider, Shell-sealed ciphertext only, owner-only connect/status/revoke, a per-turn resolve that
-- returns ciphertext to service_role, an audit without secrets, a source-aware cloud model choice,
-- a subscription grant the managed Proton gateway refuses, and an eraser that removes the secret.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error';
exception when others then return sqlstate||'/'||sqlerrm||'/'; end $$;

-- ── Fixture: two owners, one owned agent each, a controller and a cloud executor ──────────────
select set_config('s.a',atum.matrix_resolve_principal('https://subs.test/','SUBS-OWNER-A')->>'principal',true);
select set_config('s.b',atum.matrix_resolve_principal('https://subs.test/','SUBS-OWNER-B')->>'principal',true);
select set_config('s.a_agent',atum.matrix_assign_agent(current_setting('s.a')::uuid,
  'https://subs.test/','subs-a','@subs-a:subs.test')::text,true);
select set_config('s.b_agent',atum.matrix_assign_agent(current_setting('s.b')::uuid,
  'https://subs.test/','subs-b','@subs-b:subs.test')::text,true);
select set_config('s.digest',(select policy_digest from atum_private.matrix_model_policy where singleton),true);
select set_config('s.cipher1','v1.'||repeat('A',16)||'.'||repeat('B',22)||'.'||repeat('C',40),true);
select set_config('s.cipher2','v1.'||repeat('D',16)||'.'||repeat('E',22)||'.'||repeat('F',40),true);

insert into atum_private.cloud_controllers(id,active,capacity)
  values('33500000-0000-4000-8000-000000000001',true,6);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values('33500000-0000-4000-8000-000000000001',repeat('9',64));
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state,kind)
  values('33500000-0000-4000-8000-000000000002',current_setting('s.a')::uuid,
    current_setting('s.a_agent')::uuid,'subs-device-a','33500000-0000-4000-8000-000000000003','active','cloud');
insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,
    request_hash,disclosure_version,state,trust)
  values(current_setting('s.a')::uuid,current_setting('s.a_agent')::uuid,'cloud',
    '33500000-0000-4000-8000-000000000002','33500000-0000-4000-8000-000000000001',
    '33500000-0000-4000-8000-000000000004',repeat('8',64),1,'active','trusted');
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,
    agent_device,fence,state,expires_at)
  values('!subs:subs.test','$subs-1',current_setting('s.a_agent')::uuid,current_setting('s.a')::uuid,
    '33500000-0000-4000-8000-000000000002',repeat('7',64),'SD','AD',
    '33500000-0000-4000-8000-000000000005','dispatched',clock_timestamp()+interval '1 hour');
insert into atum_private.cloud_model_grants(token_digest,owner,agent,enrollment,executor,controller,
    invocation,reservation,lease_token,aliases,ceiling_micro_protons,funding,expires_at)
  select repeat('6',64),current_setting('s.a')::uuid,current_setting('s.a_agent')::uuid,e.id,
    '33500000-0000-4000-8000-000000000002','33500000-0000-4000-8000-000000000001',
    '33500000-0000-4000-8000-000000000005','33500000-0000-4000-8000-000000000006',
    '33500000-0000-4000-8000-000000000007','["default"]'::jsonb,50000,'wallet',
    clock_timestamp()+interval '1 hour'
  from atum_private.cloud_enrollments e
  where e.owner=current_setting('s.a')::uuid and e.agent=current_setting('s.a_agent')::uuid;

-- ── Catalogue and status ─────────────────────────────────────────────────────────────────────
select is((select count(*)::int from atum_private.provider_connection_models
  where provider='opencode_go' and active),13,'the R1 picker lists 13 OpenAI-compatible Go models');
select ok(has_function_privilege('ledger_service','atum.cloud_model_grant_check(text,uuid,text)','EXECUTE')
  and not has_function_privilege('service_role','atum.cloud_model_grant_check(text,uuid,text)','EXECUTE')
  and not has_function_privilege('atum_drive_ingress','atum.cloud_model_grant_check(text,uuid,text)','EXECUTE')
  and not has_function_privilege('public','atum.cloud_model_grant_check(text,uuid,text)','EXECUTE')
  and not has_function_privilege('ledger_service',
    'atum_private.cloud_model_grant_check_pre_0335(text,uuid,text)','EXECUTE'),
  'the composed managed grant check stays ledger-only and its 0323 predecessor stays private');
select is((select count(*)::int from atum_private.provider_connection_models
  where model in ('minimax-m3','minimax-m2.7','qwen3.7-max','qwen3.6-plus')),0,
  'Anthropic-Messages-only Go models are absent from the R1 catalogue');
select is(atum.provider_connection_status(current_setting('s.a')::uuid)->>'revision','0',
  'a never-connected owner reports revision 0');
select is(atum.provider_connection_status(current_setting('s.a')::uuid)#>>'{connections,0,state}','disconnected',
  'a never-connected owner reports disconnected');
select is(atum.provider_connection_status(current_setting('s.a')::uuid)#>>'{connections,0,modelPolicy}','none',
  'a disconnected owner claims no subscription model policy');
select is(jsonb_array_length(atum.provider_connection_status(current_setting('s.a')::uuid)
  #>'{connections,0,models}'),13,'the picker model list is served while disconnected');
select is(atum_private.matrix_model_destination_snapshot(current_setting('s.b')::uuid,
  current_setting('s.b_agent')::uuid)->'choices','[]'::jsonb,
  '0335 preserves an existing agent with no stored model choices');

-- ── Connect stores only sealed ciphertext and is owner-only ───────────────────────────────────
select lives_ok($$select atum.provider_connection_connect(current_setting('s.a')::uuid,
  jsonb_build_object('profile','atum.provider-connections/1',
    'requestId','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','provider','opencode_go',
    'secretCiphertext',current_setting('s.cipher1'),'keyVersion',1))$$,
  'an active owner connects OpenCode Go');
select is(atum.provider_connection_status(current_setting('s.a')::uuid)->>'revision','1',
  'the first connection is revision 1');
select is(atum.provider_connection_status(current_setting('s.a')::uuid)#>>'{connections,0,state}','connected',
  'the connection is connected');
select is(atum.provider_connection_status(current_setting('s.a')::uuid)#>>'{connections,0,modelPolicy}','subscription',
  'a connected subscription exposes its model policy');
select is((select count(*)::int from atum_private.provider_connection_audit
  where owner=current_setting('s.a')::uuid and action='connect'),1,'connect writes one audit row');
select ok(position('v1.' in atum.provider_connection_status(current_setting('s.a')::uuid)::text)=0,
  'status never contains the sealed credential');
select ok(position('secretCiphertext' in atum.provider_connection_status(current_setting('s.a')::uuid)::text)=0,
  'status never names the credential column');
select is(atum.provider_connection_connect(current_setting('s.a')::uuid,
  jsonb_build_object('profile','atum.provider-connections/1',
    'requestId','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','provider','opencode_go',
    'secretCiphertext',current_setting('s.cipher1'),'keyVersion',1)),atum.provider_connection_status(current_setting('s.a')::uuid),
  'an exact connect replay returns the stored result without another revision');
select matches(pg_temp.err($$select atum.provider_connection_connect(current_setting('s.a')::uuid,
  jsonb_build_object('profile','atum.provider-connections/1',
    'requestId','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','provider','opencode_go',
    'secretCiphertext',current_setting('s.cipher2'),'keyVersion',1))$$),'^PT409/request_conflict/',
  'reusing a request id with different bytes is a conflict');
select matches(pg_temp.err($$select atum.provider_connection_connect(current_setting('s.a_agent')::uuid,
  jsonb_build_object('profile','atum.provider-connections/1',
    'requestId','abababab-abab-4bab-8bab-abababababab','provider','opencode_go',
    'secretCiphertext',current_setting('s.cipher1'),'keyVersion',1))$$),'^P0001/matrix_denied/',
  'a non-human principal cannot connect a subscription');
select matches(pg_temp.err($$select atum.provider_connection_connect(current_setting('s.a')::uuid,
  jsonb_build_object('profile','atum.provider-connections/1',
    'requestId','acacacac-acac-4cac-8cac-acacacacacac','provider','opencode_go',
    'apiKey','synthetic-only','keyVersion',1))$$),'^P0001/matrix_invalid/',
  'the SQL surface never accepts a plaintext key, only the sealed envelope');
select is(atum.provider_connection_connect(current_setting('s.a')::uuid,
  jsonb_build_object('profile','atum.provider-connections/1',
    'requestId','adadadad-adad-4dad-8dad-adadadadadad','provider','opencode_go',
    'secretCiphertext',current_setting('s.cipher2'),'keyVersion',1))->>'revision','2',
  'replacing the key advances the connection revision');
select is(atum.provider_connection_resolve(current_setting('s.a')::uuid,'opencode_go')->>'secretCiphertext',
  current_setting('s.cipher2'),'resolve returns the current sealed ciphertext to the service edge');
select is(atum.provider_connection_status(current_setting('s.b')::uuid)->>'revision','0',
  'another owner never sees this connection');
select is(atum.provider_connection_resolve(current_setting('s.b')::uuid,'opencode_go')->>'state','revoked',
  'another owner resolves nothing');

-- ── Revoke: CAS, immediate clear, no silent fallback ─────────────────────────────────────────
select is(atum.provider_connection_revoke(current_setting('s.a')::uuid,
  jsonb_build_object('profile','atum.provider-connections/1',
    'requestId','bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb','provider','opencode_go',
    'expectedRevision',1))#>>'{_providerConnectionError,reason}','revision_conflict',
  'a stale revoke is a revision conflict');
select is(atum.provider_connection_status(current_setting('s.a')::uuid)->>'revision','2',
  'a refused revoke changes nothing');
select is(atum.provider_connection_revoke(current_setting('s.a')::uuid,
  jsonb_build_object('profile','atum.provider-connections/1',
    'requestId','cccccccc-cccc-4ccc-8ccc-cccccccccccc','provider','opencode_go',
    'expectedRevision',2))->>'revision','3','a current revoke advances the revision');
select is(atum.provider_connection_status(current_setting('s.a')::uuid)#>>'{connections,0,state}','disconnected',
  'revoke leaves the provider disconnected');
select ok((select secret_ciphertext is null and key_version is null and connected_at is null
  from atum_private.provider_connections where owner=current_setting('s.a')::uuid
    and provider='opencode_go'),'revoke deletes the sealed credential and key version');
select is((select count(*)::int from atum_private.provider_connection_audit
  where owner=current_setting('s.a')::uuid and action='revoke'),1,'revoke writes one audit row');
select is(atum.provider_connection_resolve(current_setting('s.a')::uuid,'opencode_go')->>'state','revoked',
  'a revoked connection resolves nothing');
select matches(pg_temp.err($$select atum.provider_connection_revoke(current_setting('s.a')::uuid,
  jsonb_build_object('profile','atum.provider-connections/1',
    'requestId','dddddddd-dddd-4ddd-8ddd-dddddddddddd','provider','opencode_go',
    'expectedRevision',3))$$),'^P0001/not_connected/','revoking a disconnected provider is a refusal');

-- ── Source-aware cloud choice and the subscription grant ────────────────────────────────────
insert into atum_private.matrix_model_choices(owner,agent,revision,model,effort,policy_digest)
  values(current_setting('s.a')::uuid,current_setting('s.a_agent')::uuid,1,'nguyet-thuc','medium',
    current_setting('s.digest'));
select is(atum.matrix_model_destination_write(current_setting('s.a')::uuid,
  current_setting('s.a_agent')::uuid,jsonb_build_object('profile','atum.model-choice/1.4',
    'requestId','eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee','expectedRevision',1,
    'policyDigest',current_setting('s.digest'),
    'choice',jsonb_build_object('destination','cloud','source','opencode_go',
      'model','glm-5.2','effort','high')))#>>'{_modelChoiceError,reason}','not_connected',
  'a subscription choice requires a connected provider');
select atum.provider_connection_connect(current_setting('s.a')::uuid,
  jsonb_build_object('profile','atum.provider-connections/1',
    'requestId','efefefef-efef-4fef-8fef-efefefefefef','provider','opencode_go',
    'secretCiphertext',current_setting('s.cipher1'),'keyVersion',1));
select is(atum.matrix_model_destination_write(current_setting('s.a')::uuid,
  current_setting('s.a_agent')::uuid,jsonb_build_object('profile','atum.model-choice/1.4',
    'requestId','f0f0f0f0-f0f0-4f0f-8f0f-f0f0f0f0f0f0','expectedRevision',1,
    'policyDigest',current_setting('s.digest'),
    'choice',jsonb_build_object('destination','cloud','source','opencode_go',
      'model','glm-5.2','effort','high')))->>'profile','atum.model-choice/1.4',
  'a subscription cloud choice returns the additive 1.4 snapshot');
select is(atum.matrix_model_destination_write(current_setting('s.a')::uuid,
  current_setting('s.a_agent')::uuid,jsonb_build_object('profile','atum.model-choice/1.4',
    'requestId','f1f1f1f1-f1f1-4f1f-8f1f-f1f1f1f1f1f1','expectedRevision',1,
    'policyDigest',current_setting('s.digest'),
    'choice',jsonb_build_object('destination','cloud','source','opencode_go',
      'model','glm-5.2','effort','low')))#>>'{_modelChoiceError,reason}','revision_conflict',
  'the destination write stays revision-fenced');
select is(atum_private.matrix_model_grant_resolve(current_setting('s.a')::uuid,
  current_setting('s.a_agent')::uuid)->>'source','opencode_go',
  'grant resolution is source-aware');
select is(atum_private.matrix_model_grant_resolve(current_setting('s.a')::uuid,
  current_setting('s.a_agent')::uuid)->>'maxTurnMicroProtons','0',
  'a subscription grant charges zero Protons');
select is(atum_private.matrix_model_apply_grant(jsonb_build_object('grants',
  jsonb_build_object('model',jsonb_build_object('token','synthetic','expiresAt',1))),
  '33500000-0000-4000-8000-000000000005')#>>'{grants,model,source}','opencode_go',
  'the dispatch grant carries the subscription source');
select is(atum_private.matrix_model_apply_grant(jsonb_build_object('grants',
  jsonb_build_object('model',jsonb_build_object('token','synthetic','expiresAt',1))),
  '33500000-0000-4000-8000-000000000005')#>>'{grants,model,maxTurnMicroProtons}','0',
  'the dispatch grant states zero Proton model spend');
select is((select array_agg(key order by key) from jsonb_object_keys(
  atum_private.matrix_model_apply_grant(jsonb_build_object('grants',jsonb_build_object('model',
    jsonb_build_object('token','synthetic','expiresAt',1))),
    '33500000-0000-4000-8000-000000000005')#>'{grants,model}') key),
  array['alias','aliases','connectionRevision','contextBudget','effort','expiresAt','maxTurnMicroProtons',
    'model','outputBudget','policyDigest','source','token']::text[],
  'the subscription dispatch exposes only the frozen source-specific grant keys');
select is(atum.provider_connection_edge_authorize(repeat('6',64))->>'state','active',
  'the subscription edge admits the live turn grant');
select is(atum.provider_connection_edge_authorize(repeat('6',64))->>'model','glm-5.2',
  'the edge receives exactly the selected model');
select is((select model_max_turn_micro_protons from atum_private.cloud_model_grants
  where invocation='33500000-0000-4000-8000-000000000005'),0::bigint,
  'the stored subscription grant carries the zero-Proton sentinel');
select matches(pg_temp.err($$update atum_private.cloud_model_grants
  set model_max_turn_micro_protons=1 where invocation='33500000-0000-4000-8000-000000000005'$$),
  '^23514/','a subscription grant cannot be stored with a Proton ceiling');
delete from atum_private.provider_connection_edge_calls where token_digest=repeat('6',64);
select is((select count(*)::int from generate_series(1,90) g
  where atum.provider_connection_edge_authorize(repeat('6',64))->>'state'='active'),90,
  'one turn token is admitted for its model-iteration cap');
select is(atum.provider_connection_edge_authorize(repeat('6',64))->>'reason','grant_exhausted',
  'the next call on the same token is refused');
select is((select calls from atum_private.provider_connection_edge_calls
  where token_digest=repeat('6',64)),90,'the counter stops at the cap');
select is((select count(*)::int from atum_private.provider_connection_audit
  where owner=current_setting('s.a')::uuid and action='edge_refused' and reason='grant_exhausted'),1,
  'an exhausted token is audited without a credential');
delete from atum_private.provider_connection_edge_calls where token_digest=repeat('6',64);
-- Retention: the existing 0236 job now also removes stale replay rows and token counters.
insert into atum_private.provider_connection_requests(owner,request_id,request_hash,result,created_at)
  values(current_setting('s.a')::uuid,'99999999-9999-4999-8999-999999999999',repeat('a',64),'{}'::jsonb,
    clock_timestamp()-interval '31 days');
insert into atum_private.provider_connection_edge_calls(token_digest,owner,calls,first_at,last_at)
  values(repeat('6',64),current_setting('s.a')::uuid,1,
    clock_timestamp()-interval '8 days',clock_timestamp()-interval '8 days');
select is(atum_private.cloud_health_retention(1),2,
  'the existing retention job removes one stale replay row and one stale token counter per batch');
select is((select count(*)::int from atum_private.provider_connection_requests
  where request_id='99999999-9999-4999-8999-999999999999'),0,'the stale replay row is gone');
select is((select count(*)::int from atum_private.provider_connection_edge_calls
  where token_digest=repeat('6',64)),0,'the stale token counter is gone');
select is((select count(*)::int from atum_private.provider_connection_requests
  where owner=current_setting('s.a')::uuid and request_id='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'),1,
  'a recent replay row survives retention');
select is(atum.cloud_model_grant_check(repeat('6',64),
  '33500000-0000-4000-8000-000000000001',repeat('9',64))->>'state','revoked',
  'the managed Proton gateway refuses a subscription grant (no Atum billing)');
select atum.provider_connection_revoke(current_setting('s.a')::uuid,
  jsonb_build_object('profile','atum.provider-connections/1',
    'requestId','f2f2f2f2-f2f2-4f2f-8f2f-f2f2f2f2f2f2','provider','opencode_go','expectedRevision',4));
select is(atum.provider_connection_edge_authorize(repeat('6',64))->>'reason','connection_revoked',
  'revoking the connection aborts the turn grant at the edge');
select is(atum_private.matrix_model_grant_resolve(current_setting('s.a')::uuid,
  current_setting('s.a_agent')::uuid)->>'state','unavailable',
  'revoked connection remains unavailable in saved choice; 0433 owns turn fallback');
select is(atum_private.matrix_model_grant_resolve(current_setting('s.a')::uuid,
  current_setting('s.a_agent')::uuid)->>'reason','provider_unavailable',
  'the unavailable grant says the provider is gone, not that billing changed');
select cmp_ok((select count(*)::int from atum_private.provider_connection_audit
  where owner=current_setting('s.a')::uuid and action='edge_refused'),'>=',1,
  'a refused subscription edge call writes an audit row without secrets');
select ok(position('v1.' in (select coalesce(string_agg(row_to_json(a)::text,','),'')
  from atum_private.provider_connection_audit a)::text)=0,
  'the audit trail never contains the sealed credential');

-- An explicit Atum cloud write clears the subscription choice; the fallback is never silent.
insert into atum_private.matrix_model_choices(owner,agent,revision,model,effort,policy_digest)
  values(current_setting('s.a')::uuid,current_setting('s.a_agent')::uuid,2,'nguyet-thuc','medium',
    current_setting('s.digest'))
  on conflict(owner,agent) do update set revision=excluded.revision,model=excluded.model,
    effort=excluded.effort,policy_digest=excluded.policy_digest;
select is((select count(*)::int from atum_private.matrix_subscription_model_choices
  where owner=current_setting('s.a')::uuid),0,'an Atum choice clears the subscription choice');
select is(atum_private.matrix_model_destination_snapshot(current_setting('s.a')::uuid,
  current_setting('s.a_agent')::uuid)->>'profile','atum.model-choice/1.3',
  'without a subscription choice the snapshot returns the frozen 1.3 profile');

-- ── Expiry and stop fences ──────────────────────────────────────────────────────────────────
select atum.provider_connection_connect(current_setting('s.a')::uuid,
  jsonb_build_object('profile','atum.provider-connections/1',
    'requestId','f4f4f4f4-f4f4-4f4f-8f4f-f4f4f4f4f4f4','provider','opencode_go',
    'secretCiphertext',current_setting('s.cipher1'),'keyVersion',1));
update atum_private.cloud_model_grants g set subscription_connection_revision=c.revision
  from atum_private.provider_connections c
  where g.token_digest=repeat('6',64) and c.owner=current_setting('s.a')::uuid and c.provider='opencode_go';
update atum.principals set state='suspended' where id=current_setting('s.a_agent')::uuid;
select is(atum.provider_connection_edge_authorize(repeat('6',64))->>'reason','grant_revoked',
  'a suspended agent is refused at the edge even with a live connection');
update atum.principals set state='active' where id=current_setting('s.a_agent')::uuid;
update atum_private.cloud_model_grants set stopped_at=clock_timestamp() where token_digest=repeat('6',64);
select is(atum.provider_connection_edge_authorize(repeat('6',64))->>'reason','grant_revoked',
  'a stopped turn grant is refused at the edge');
update atum_private.cloud_model_grants set stopped_at=null,expires_at=clock_timestamp()-interval '1 second'
  where token_digest=repeat('6',64);
select is(atum.provider_connection_edge_authorize(repeat('6',64))->>'reason','grant_expired',
  'an expired turn grant is refused at the edge');

-- ── Erasure removes the secret ──────────────────────────────────────────────────────────────
select atum.provider_connection_connect(current_setting('s.a')::uuid,
  jsonb_build_object('profile','atum.provider-connections/1',
    'requestId','f3f3f3f3-f3f3-4f3f-8f3f-f3f3f3f3f3f3','provider','opencode_go',
    'secretCiphertext',current_setting('s.cipher1'),'keyVersion',1));
insert into atum_private.provider_connection_edge_calls(token_digest,owner,calls)
  values(repeat('6',64),current_setting('s.a')::uuid,1)
  on conflict(token_digest) do update set calls=1;
select is(atum.provider_connection_erase(current_setting('s.a')::uuid)->>'erased','true',
  'erasure removes the account connection');
select is((select count(*)::int from atum_private.provider_connections
  where owner=current_setting('s.a')::uuid),0,'no provider connection row survives erasure');
select is((select count(*)::int from atum_private.provider_connection_requests
  where owner=current_setting('s.a')::uuid),0,'no connect replay row survives erasure');
select is((select count(*)::int from atum_private.provider_connection_edge_calls
  where owner=current_setting('s.a')::uuid),0,'no turn-token counter survives erasure');
select is((select count(*)::int from atum_private.provider_connection_audit
  where owner=current_setting('s.a')::uuid and action='erase'),1,'erasure is audited without the secret');

-- ── Privileges: the secret surface is service_role only ────────────────────────────────────
select ok(not has_table_privilege('anon','atum_private.provider_connections','select'),
  'anon cannot read provider connections');
select ok(not has_table_privilege('authenticated','atum_private.provider_connections','select'),
  'authenticated cannot read provider connections');
select ok(not has_function_privilege('authenticated','atum.provider_connection_resolve(uuid,text)','execute'),
  'authenticated cannot resolve a credential');
select ok(has_function_privilege('service_role','atum.provider_connection_resolve(uuid,text)','execute'),
  'service_role owns the gateway resolve');
select ok(not has_function_privilege('ledger_service','atum.provider_connection_resolve(uuid,text)','execute'),
  'the managed ledger role cannot resolve a subscription credential');
select ok(not has_function_privilege('anon','atum.provider_connection_status(uuid)','execute'),
  'anon cannot read subscription status');
select * from finish();
rollback;
