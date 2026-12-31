begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0465_hermes_chats.seed.sql

create function pg_temp.person() returns uuid language sql as $$select current_setting('ch.owner')::uuid$$;
create function pg_temp.agent() returns uuid language sql as $$select current_setting('ch.agent')::uuid$$;
create function pg_temp.sealed(n text) returns text language sql as $$
 select 'v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat(n,32) $$;
create function pg_temp.scopes(services text[]) returns text[] language sql as $$
 select array['openid','https://www.googleapis.com/auth/userinfo.email'] ||
   array(select 'https://www.googleapis.com/auth/'||s||'.readonly' from unnest(services) s) $$;
create function pg_temp.offer(n int,rev int,services text[]) returns jsonb language sql as $$
 select atum.google_connection_begin(pg_temp.person(),jsonb_build_object(
   'profile','atum.google-connection/3','requestId',md5('request'||n)::uuid,'operationId',md5('op'||n)::uuid,
   'returnTo','desktop','expectedRevision',rev,'requestedScopes',pg_temp.scopes(services),
   'verifierCiphertext',pg_temp.sealed('v'),'keyVersion',1,'stateHash',repeat(md5('state'||n),2))) $$;
create function pg_temp.take(n int) returns jsonb language sql as $$
 select atum.google_connection_callback_take(repeat(md5('state'||n),2)) $$;
create function pg_temp.complete(n int,services text[],sub text default '1001') returns jsonb language sql as $$
 select atum.google_connection_callback_finish(md5('op'||n)::uuid,jsonb_build_object(
   'profile','atum.google-connection/3','state','connected','refreshCiphertext',pg_temp.sealed('r'),
   'keyVersion',1,'scopes',pg_temp.scopes(services)) ||
   case when sub is null then '{}'::jsonb else jsonb_build_object('googleSub',sub,'googleEmail','owner@example.test') end) $$;
create function pg_temp.status() returns jsonb language sql as $$select atum.google_connection_status(pg_temp.person())$$;

select ok(not has_table_privilege('authenticated','atum_private.google_oauth_operations','UPDATE')
 and not has_table_privilege('service_role','atum_private.google_connections','SELECT')
 and not has_function_privilege('anon','atum.google_connection_begin(uuid,jsonb)','EXECUTE')
 and not has_function_privilege('authenticated','atum.google_connection_callback_finish(uuid,jsonb)','EXECUTE')
 and not has_function_privilege('service_role','atum_private.google_legacy_begin_snapshot()','EXECUTE')
 and not has_function_privilege('authenticated','atum_private.google_legacy_begin_snapshot()','EXECUTE')
 and not has_function_privilege('anon','atum_private.google_legacy_begin_snapshot()','EXECUTE')
 and not has_function_privilege('service_role','atum_private.google_personal_scopes(text[])','EXECUTE'),
 'no new client or service access to custody');
select is(pg_temp.status()->>'revision','0','no connection yet');
-- A legacy /1 begin waiting behind the upgrade resumes with the old
-- column list. It needs the same baseline as a newly compiled /1 begin.
create function pg_temp.queued_begin(n int) returns boolean language sql as $$
 insert into atum_private.google_oauth_operations(
   operation,owner,request_id,request_hash,return_to,state_hash,
   verifier_ciphertext,key_version,state,expires_at)
 values(md5('op'||n)::uuid,pg_temp.person(),md5('request'||n)::uuid,repeat('a',64),
   'desktop',repeat(md5('state'||n),2),pg_temp.sealed('v'),1,'pending',clock_timestamp()+interval '5 minutes')
 returning base_revision=0 and base_state='disconnected' and requested_scopes is null $$;
select ok(pg_temp.queued_begin(91),'queued legacy begin captures the original connection');
select is(pg_temp.take(91)->>'state','exchange','queued link can reach consent');
select is(atum.google_connection_callback_finish(md5('op91')::uuid,jsonb_build_object(
 'profile','atum.google-connection/1','state','refused','reason','provider_refused'))->>'reason',
 'provider_refused','finish honors the provider response instead of rejecting a missing snapshot');
select throws_ok($$select pg_temp.offer(1,0,'{}')$$,'P0001','matrix_invalid','no identity-only consent');
select throws_ok($$select pg_temp.offer(1,0,'{other}')$$,'P0001','matrix_invalid','deny unknown service');
select throws_ok($$select pg_temp.offer(1,0,'{gmail,gmail}')$$,'P0001','matrix_invalid','deny duplicate scopes');
select is(pg_temp.offer(1,0,'{gmail,drive}')->>'state','pending','begin a personal connection');
select throws_ok($$select pg_temp.queued_begin(92)$$,'PT409','matrix_conflict','queued legacy begin cannot supersede personal consent');
select is(pg_temp.offer(1,0,'{gmail,drive}')->>'operationId',md5('op1')::uuid::text,'exact retries reuse the operation');
select throws_ok($$select pg_temp.offer(1,0,'{gmail}')$$,'PT409','matrix_conflict','same request cannot change services');
select is(pg_temp.take(1)->'requestedScopes',to_jsonb(pg_temp.scopes('{gmail,drive}')),'server remembers selection');
select throws_ok($$select pg_temp.complete(1,'{calendar}')$$,'P0001','matrix_invalid','unrequested scopes rejected');
select throws_ok($$select pg_temp.complete(1,'{gmail}',null)$$,'P0001','matrix_invalid','require a verified identity pin');
select is(pg_temp.complete(1,'{gmail}')->>'state','connected','accept fewer than requested');
select is(pg_temp.take(1)->>'profile','atum.google-connection/3','terminal replay retains profile');
select is(pg_temp.status()->'scopes',to_jsonb(pg_temp.scopes('{gmail}')),'status only reports actual scopes');
select throws_ok($$select pg_temp.queued_begin(93)$$,'PT409','matrix_conflict','queued legacy begin cannot replace limited access');
select is(pg_temp.status()->>'profile','atum.google-connection/3','limited status never wears /1');
select is((select c->>'status' from jsonb_array_elements(atum.account_connections(pg_temp.person())->'connections') c
 where c->>'id'='google'),'needs_attention','legacy account registry never claims full access');
select set_config('g.other',atum.matrix_resolve_principal('https://chats.invalid','OTHER684')->>'principal',true);
select throws_ok($$select atum.google_mcp_prepare(current_setting('g.other')::uuid,pg_temp.agent(),gen_random_uuid())$$,
 '42501','matrix_denied','another owner cannot use the agent');
select set_config('g.sibling',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('g.sibling')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
 values(pg_temp.person(),current_setting('g.sibling')::uuid,'https://chats.invalid','SIBLING684','@sibling684:chats.invalid');
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
 values(pg_temp.person(),current_setting('g.sibling')::uuid,gen_random_uuid(),'Sibling',false);
insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer,incarnation,image,home_root,credential_binding)
 values(current_setting('g.sibling')::uuid,pg_temp.person(),'hermes',1,'46500000-0000-4000-8000-000000000003',
 '46500000-0000-4000-8000-000000000004','hermes:test','/agents/sibling','opaque');
select throws_ok($$select atum.google_mcp_prepare(pg_temp.person(),current_setting('g.sibling')::uuid,gen_random_uuid())$$,
 'P0001','matrix_denied','another assistant cannot prepare a personal grant');
select ok(not atum.google_mcp_confirm(pg_temp.person(),current_setting('g.sibling')::uuid,1),'another assistant cannot confirm');
select throws_ok($$select atum.google_connection_disconnect_begin(pg_temp.person(),jsonb_build_object(
 'profile','atum.google-connection/1','requestId',gen_random_uuid(),'expectedRevision',1))$$,
 'P0001','matrix_denied','legacy disconnect is reserved for locked operator erasure on limited grants');
select is(atum.google_mcp_human_prepare(pg_temp.person())->>'googleSub','1001','owner broker gets pinned subject');
select is(atum.google_mcp_prepare(pg_temp.person(),pg_temp.agent(),gen_random_uuid())->'scopes',
 to_jsonb(pg_temp.scopes('{gmail}')),'default assistant gets only mail');
select ok(atum.google_mcp_confirm(pg_temp.person(),pg_temp.agent(),1),'current default broker confirms');
select ok(not atum.google_owner_token_confirm(pg_temp.person(),pg_temp.agent(),1),'legacy token denied');
select throws_ok($$select atum.agent_runtime_google_prepare(current_setting('ch.credential'))$$,
 'P0001','matrix_denied','no unnegotiated host or index token');
select ok(not atum.agent_runtime_google_confirm(current_setting('ch.credential'),1),'index checkpoint denied');
select throws_ok($$select atum.google_mcp_work_propose(pg_temp.person(),1,'{"action":"send_email","sourceId":"google:gmail"}',
 repeat('a',64),'{}',repeat('b',64))$$,'P0001','owner_turn_required','no writes');
select throws_ok($$select pg_temp.offer(2,0,'{drive}')$$,'PT409','matrix_conflict','stale offered revision denied');
select pg_temp.offer(2,1,'{drive}'),pg_temp.take(2);
select is(pg_temp.complete(2,'{drive}','2002')->>'reason','google_account_mismatch','wrong subject refused');
select is(pg_temp.status()->>'revision','1','wrong account keeps old grant');
select pg_temp.offer(3,1,'{gmail,drive}'),pg_temp.take(3);
select pg_temp.offer(4,1,'{calendar}'),pg_temp.take(4);
select is(pg_temp.complete(3,'{gmail,drive}')->>'state','refused','superseded exchange cannot win');
select is(pg_temp.complete(4,'{calendar}')->>'state','connected','latest selection accepted');
select is(pg_temp.status()->'scopes',to_jsonb(pg_temp.scopes('{calendar}')),'new grant replaces old scope set');
select ok(not atum.google_mcp_human_confirm(pg_temp.person(),1),'old token no longer confirms');
select ok(atum.google_connection_token_rotate(pg_temp.person(),2,pg_temp.sealed('r'),pg_temp.sealed('z'),1),
 'rotating current refresh keeps limited state');
select ok(not atum.google_connection_token_failed_if_current(pg_temp.person(),2,pg_temp.sealed('r')),'stale failure loses');
select pg_temp.offer(5,2,'{gmail}'),pg_temp.take(5);
select ok(atum.google_connection_token_failed_if_current(pg_temp.person(),2,pg_temp.sealed('z')),'park failed credential');
select is(pg_temp.complete(5,'{gmail}')->>'state','refused','pending callback cannot resurrect a parked grant');
select ok(not atum.google_connection_token_rotate(pg_temp.person(),2,pg_temp.sealed('z'),pg_temp.sealed('r'),1),
 'late rotation cannot reactivate a parked personal grant');
select is(pg_temp.status()->>'state','attention','attention remains visible');
select ok(not atum.google_mcp_human_confirm(pg_temp.person(),2),'attention denies reads');
select throws_ok($$select atum.google_connection_disconnect_finish(pg_temp.person(),gen_random_uuid(),'confirmed')$$,
 'PT409','matrix_conflict','no fabricated revocation receipt for parked grant');
select pg_temp.offer(6,2,'{drive}'),pg_temp.take(6);
select is(pg_temp.complete(6,'{drive}')->>'state','connected','new explicit consent after attention');
select pg_temp.offer(7,3,'{gmail}'),pg_temp.take(7);
select set_config('g.op',atum.google_connection_disconnect_begin(pg_temp.person(),
 jsonb_build_object('profile','atum.google-connection/3','requestId',gen_random_uuid(),'expectedRevision',3))->>'operationId',true);
select is(atum.google_connection_disconnect_finish(pg_temp.person(),current_setting('g.op')::uuid,'unknown')->>'reason',
 'revocation_unknown','unconfirmed revoke remains fenced');
select throws_ok($$select pg_temp.offer(8,4,'{gmail}')$$,'PT409','matrix_conflict','no reconnect while revocation unresolved');
select is(pg_temp.complete(7,'{gmail}')->>'state','refused','disconnect fences outstanding exchanges');
select is(atum.google_connection_disconnect_finish(pg_temp.person(),current_setting('g.op')::uuid,'confirmed')->>'state',
 'disconnected','confirmed revoke releases identity and scopes');
select pg_temp.offer(9,4,'{drive}'),pg_temp.take(9);
select is(pg_temp.complete(9,'{drive}','2002')->>'state','connected','confirmed disconnect permits a new identity');

-- 0573 uses the /1 internal disconnect call in a locked, deleting owner's transaction.
select set_config('g.request',gen_random_uuid()::text,true);
insert into atum_private.account_deletion_requests(id,principal,idempotency_key,body_digest,recovery_bearer_hash,
 status_token_hash,mas_subject,completes_by,apple_code_presented) values(current_setting('g.request')::uuid,
 pg_temp.person(),'erasure684',repeat('a',64),repeat('b',64),repeat('c',64),'CHATOWNER',now()+interval '29 days',false);
update atum.principals set state='deleting' where id=pg_temp.person();
select atum.account_deletion_confirm_lock(current_setting('g.request')::uuid,repeat('c',64));
insert into atum_private.account_deletion_steps(request,system,ordinal,state)
 values(current_setting('g.request')::uuid,'apple_and_google',7,'running');
select set_config('g.erase',atum_private.account_deletion_operator_google(current_setting('g.request')::uuid,
 'ops.erasure.test')->>'operationId',true);
select is(atum_private.account_deletion_operator_google(current_setting('g.request')::uuid,'ops.erasure.test',
 current_setting('g.erase')::uuid,'confirmed')->>'state','disconnected','operator erasure revokes limited custody');
select ok(not exists(select 1 from atum_private.google_connections where owner=pg_temp.person()
 and (refresh_ciphertext is not null or google_sub is not null or cardinality(scopes)>0)),'erasure cleared pin and credential');
select * from finish();
rollback;
