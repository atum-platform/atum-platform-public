\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
-- 0530: the platform side of the ChatGPT un-carry (plan 2026-11-21-self-work §12, UC steps 1-3). ChatGPT lives in Work on the account's
-- Macs: the cloud copy is revoked under the refresh fence, the legacy relay is tombstoned, no cloud login can be written again, and the
-- status says so (`work`) while counting only connected rows.

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;
create function pg_temp.sealed(p_n int default 1) returns text language sql as $$ select 'v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat(chr(96+p_n),24) $$;
create function pg_temp.status(p_owner text default current_setting('u.owner')) returns text language sql as $$ select atum.chatgpt_carry_status(p_owner::uuid) $$;
create function pg_temp.connect(p_owner text default current_setting('u.owner')) returns uuid language sql as $$
  select atum.provider_oauth_connect(p_owner::uuid,pg_temp.sealed(),1,now()+interval '1 hour',3600) $$;
create function pg_temp.row(p_owner text default current_setting('u.owner')) returns atum_private.provider_connections language sql as $$
  select c from atum_private.provider_connections c where owner=p_owner::uuid and provider='openai_codex' $$;
create function pg_temp.uncarry(p_input jsonb default '{}',p_owner text default current_setting('u.owner')) returns jsonb language sql as $$
  select atum.chatgpt_uncarry(p_owner::uuid,p_input) $$;

select set_config('u.owner',atum.matrix_resolve_principal('https://uncarry.test','O-UNC-1')->>'principal',true);
select set_config('u.other',atum.matrix_resolve_principal('https://uncarry.test','O-UNC-2')->>'principal',true);
select set_config('u.third',atum.matrix_resolve_principal('https://uncarry.test','O-UNC-3')->>'principal',true);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,
 matrix_user_id,matrix_device_id,matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at,revoked_at)
select '47700000-0000-4000-8000-000000000001',current_setting('u.third')::uuid,'Synthetic Mac','26.6.2',
 decode(repeat('51',91),'hex'),atum_private.key_id(decode(repeat('51',91),'hex')),
 decode(repeat('52',91),'hex'),atum_private.key_id(decode(repeat('52',91),'hex')),
 '@third:uncarry.test','UNC-MAC','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active',clock_timestamp(),null;

-- ── Privileges ──────────────────────────────────────────────────────────────────────────────────────────────────────
select ok(has_function_privilege('service_role','atum.chatgpt_uncarry(uuid,jsonb)','EXECUTE') and not has_function_privilege('authenticated','atum.chatgpt_uncarry(uuid,jsonb)','EXECUTE')
  and not has_function_privilege('anon','atum.chatgpt_uncarry(uuid,jsonb)','EXECUTE'),'only the service composition retires an account');
select ok(not has_table_privilege('service_role','atum_private.chatgpt_work_home','SELECT') and not has_table_privilege('authenticated','atum_private.chatgpt_work_home','SELECT'),'the ratchet table is private');
select ok(not has_function_privilege('service_role','atum_private.chatgpt_in_work(uuid)','EXECUTE'),'the private reader is not callable from outside');
select is((select count(*)::int from pg_trigger where tgname in ('chatgpt_cloud_custody_fence','chatgpt_relay_fence') and not tgisinternal),2,'both fence triggers are installed');
select ok(has_function_privilege('service_role','atum.chatgpt_carry_status(uuid)','EXECUTE') and has_function_privilege('service_role','atum.chatgpt_carry_commit(uuid,text,integer,timestamptz,integer)','EXECUTE'),
  'the existing carry grants survive the status replacement');

-- ── The status counts only connected rows (UC F4) ───────────────────────────────────────────────────────────────────
select is(pg_temp.status(),'no_relay','no relay and no cloud row: nothing to carry');
select pg_temp.connect();
select is(pg_temp.status(),'cloud_connection_exists','a connected cloud row is reported as such');
select atum.provider_oauth_disconnect(current_setting('u.owner')::uuid);
select is((pg_temp.row()).state,'revoked','the disconnect revoked the row');
select is(pg_temp.status(),'no_relay','a REVOKED row no longer reads as cloud_connection_exists (the desktop would re-commit the tombstone from it)');
insert into atum_private.chatgpt_relays(owner,device_service_id,revision,state,selected_at) values (current_setting('u.third')::uuid,'47700000-0000-4000-8000-000000000001',1,'enabled',now());
select is(pg_temp.status(current_setting('u.third')),'pending','a legacy relay with no cloud login still reads pending');
select is(atum.chatgpt_carry_commit(current_setting('u.third')::uuid,pg_temp.sealed(),1,now()+interval '1 hour',3600),'migrated','... and the first carry still commits (before un-carry)');
select is(pg_temp.status(current_setting('u.third')),'migrated','... and then reads migrated, as before');
select is(atum.chatgpt_carry_status(current_setting('u.other')::uuid),'no_relay','another account is unaffected');

-- ── Un-carry: CAS revoke of the carried row, under the refresh fence ───────────────────────────────────────────────
select set_config('u.conn',pg_temp.connect(current_setting('u.other'))::text,true);
select is(pg_temp.err(format('select pg_temp.uncarry(%L,%L)','{"note":"x"}',current_setting('u.other'))),'P0001:matrix_invalid:invalid','an unknown key is refused');
select is(pg_temp.err(format('select pg_temp.uncarry(%L,%L)','{"expectedConnectionId":"nope"}',current_setting('u.other'))),'P0001:matrix_invalid:invalid','a malformed expected connection is refused');
select is(pg_temp.uncarry(jsonb_build_object('expectedConnectionId',gen_random_uuid()),current_setting('u.other')),'{"state":"conflict","revoked":false,"selections":0}'::jsonb,
  'a different connection than the one the caller drained against is a conflict, not a revoke');
select is((pg_temp.row(current_setting('u.other'))).state,'connected','... and the row is untouched');
update atum_private.provider_connections set refresh_attempt=gen_random_uuid(),refresh_started_at=now(),refresh_lease_until=now()+interval '5 minutes' where owner=current_setting('u.other')::uuid;
select is(pg_temp.uncarry('{}',current_setting('u.other')),'{"state":"busy","revoked":false,"selections":0}'::jsonb,'a live refresh lease fences the revoke: busy');
select is((pg_temp.row(current_setting('u.other'))).state,'connected','... and the row is untouched');
select is(pg_temp.status(current_setting('u.other')),'cloud_connection_exists','... and the status is still the cloud one');
alter table atum_private.provider_connections disable trigger chatgpt_cloud_custody_fence;
update atum_private.provider_connections set refresh_lease_until=now()-interval '1 minute' where owner=current_setting('u.other')::uuid;
alter table atum_private.provider_connections enable trigger chatgpt_cloud_custody_fence;
select set_config('u.rev',(pg_temp.row(current_setting('u.other'))).revision::text,true);
select is(pg_temp.uncarry(jsonb_build_object('expectedConnectionId',current_setting('u.conn')),current_setting('u.other')),'{"state":"work","revoked":true,"selections":0}'::jsonb,'with the lease gone and the right connection the row is revoked');
select is((pg_temp.row(current_setting('u.other'))).state,'revoked','the cloud row is marked revoked');
select is((pg_temp.row(current_setting('u.other'))).secret_ciphertext,null,'... its ciphertext is nulled');
select is((pg_temp.row(current_setting('u.other'))).key_version,null,'... and its key version');
select is((pg_temp.row(current_setting('u.other'))).revision,current_setting('u.rev')::bigint+1,'... and the revision moves');
select is((pg_temp.row(current_setting('u.other'))).refresh_attempt,null,'... and no refresh attempt survives');
select is((select count(*)::int from atum_private.provider_connection_audit where owner=current_setting('u.other')::uuid and action='revoke'),1,'... audited as a revoke');
select is(pg_temp.status(current_setting('u.other')),'work','the status says ChatGPT lives in Work on this account''s Macs');
select is((select revoked_connection from atum_private.chatgpt_work_home where owner=current_setting('u.other')::uuid),current_setting('u.conn')::uuid,'the ratchet remembers which row was revoked (an id, never a credential)');
-- Idempotent: repeat and replay.
select is(pg_temp.uncarry('{}',current_setting('u.other')),'{"state":"work","revoked":false,"selections":0}'::jsonb,'a repeat is the same answer and revokes nothing more');
select is(pg_temp.uncarry(jsonb_build_object('expectedConnectionId',gen_random_uuid()),current_setting('u.other')),'{"state":"work","revoked":false,"selections":0}'::jsonb,'... whatever connection the repeat expects: the account is already done');
select is((pg_temp.row(current_setting('u.other'))).revision,current_setting('u.rev')::bigint+1,'... and the revision did not move again');
select is((select count(*)::int from atum_private.chatgpt_work_home where owner=current_setting('u.other')::uuid),1,'one ratchet row');
-- An account with no cloud row at all becomes `work` too, creating no row.
select is(pg_temp.uncarry('{}',current_setting('u.owner')),'{"state":"work","revoked":false,"selections":0}'::jsonb,'an account whose row was already revoked is retired with no new revoke');
select is(pg_temp.err(format('select pg_temp.uncarry(%L,%L)','{}',gen_random_uuid()::text)),'P0001:matrix_denied','a stranger id is refused (no active human)');
select is((select count(*)::int from atum_private.provider_connections where owner=current_setting('u.owner')::uuid),1,'no row is ever created by the cutover');

-- ── The fence: nothing can write a cloud ChatGPT login again ────────────────────────────────────────────────────────
select is(pg_temp.err(format('select pg_temp.connect(%L)',current_setting('u.other'))),'PT409:chatgpt_in_work:cloud custody of this login is retired','the owner connect is refused for a retired account');
select is(pg_temp.err(format('select atum.chatgpt_carry_commit(%L,%L,1,now()+interval ''1 hour'',3600)',current_setting('u.other'),pg_temp.sealed())),'no error','an older desktop''s carry commit does not raise');
select is(atum.chatgpt_carry_commit(current_setting('u.other')::uuid,pg_temp.sealed(),1,now()+interval '1 hour',3600),'work','... it only learns the status (`work`), and writes nothing');
select is((pg_temp.row(current_setting('u.other'))).state,'revoked','the row stays revoked after the commit attempt');
select is((pg_temp.row(current_setting('u.other'))).secret_ciphertext,null,'... with no ciphertext: no desktop can re-arm the carry');
select is(atum.provider_oauth_prepare(current_setting('u.other')::uuid)->>'state','disconnected','the old mint reads disconnected: no Codex token is minted');
select is(pg_temp.err(format('insert into atum_private.provider_connections(owner,provider,revision,state,secret_ciphertext,key_version,connected_at) values (%L,''openai_codex'',99,''connected'',%L,1,now()) on conflict(owner,provider) do update set state=''connected'',secret_ciphertext=excluded.secret_ciphertext,key_version=1,connected_at=now(),revoked_at=null',current_setting('u.other'),pg_temp.sealed())),
  'PT409:chatgpt_in_work:cloud custody of this login is retired','a raw upsert to connected is refused by the table itself, not only by the functions');
select is(atum.provider_oauth_finish(current_setting('u.other')::uuid,current_setting('u.conn')::uuid,gen_random_uuid(),'success',pg_temp.sealed(2),now()+interval '1 hour',3600),false,'a refresh completion finds nothing to write');
select is((pg_temp.row(current_setting('u.other'))).state,'revoked','... and the row is still revoked');
select is(pg_temp.err(format('insert into atum_private.chatgpt_relays(owner,device_service_id,revision,state,selected_at) values (%L,''47700000-0000-4000-8000-000000000001'',1,''enabled'',now())',current_setting('u.other'))),
  'PT409:chatgpt_in_work:the legacy relay is retired','the legacy relay cannot be enabled for a retired account');
-- Another account still connects normally.
select is(pg_temp.err(format('select pg_temp.connect(%L)',current_setting('u.third'))),'no error','an account that is not retired still connects (the fence is per account)');

-- ── The legacy relay is tombstoned and disabled ─────────────────────────────────────────────────────────────────────
select is((select state from atum_private.chatgpt_relays where owner=current_setting('u.third')::uuid),'enabled','before: the third account''s relay is enabled');
insert into atum_private.chatgpt_relay_models(owner,device_service_id,model,display_name,efforts,default_effort,context_tokens,output_tokens,sort_order)
  values (current_setting('u.third')::uuid,'47700000-0000-4000-8000-000000000001','gpt-x','GPT X','["low"]','low',1000,1000,1);
select pg_temp.uncarry('{}',current_setting('u.third'));
select is((select state from atum_private.chatgpt_relays where owner=current_setting('u.third')::uuid),'disabled','after: the relay is disabled');
select ok((select migrated_at is not null and device_service_id is null from atum_private.chatgpt_relays where owner=current_setting('u.third')::uuid),'... tombstoned (migrated_at stays set) and no longer bound to a Mac');
select is((select count(*)::int from atum_private.chatgpt_relay_models where owner=current_setting('u.third')::uuid),0,'... with no model left');
select is((select count(*)::int from atum_private.chatgpt_relay_audit where owner=current_setting('u.third')::uuid and action='disable'),1,'... audited');
select is(pg_temp.status(current_setting('u.third')),'work','... and the status is work');
select is((pg_temp.row(current_setting('u.third'))).state,'revoked','the third account''s cloud row was revoked in the same step');
select is(pg_temp.err(format('select pg_temp.uncarry(%L,%L)','{}',current_setting('u.third'))),'no error','repeating it is safe');
-- A busy account connection is waited on, not overwritten.
select set_config('u.fourth',atum.matrix_resolve_principal('https://uncarry.test','O-UNC-4')->>'principal',true);
insert into atum_private.shell_connection_receipts(owner,request_key,fingerprint,state) values (current_setting('u.fourth')::uuid,'connect:'||current_setting('u.fourth')||':req-0001','fp','pending');
select is(pg_temp.uncarry('{}',current_setting('u.fourth')),'{"state":"busy","revoked":false,"selections":0}'::jsonb,'a connect in flight makes the cutover answer busy');
select is(pg_temp.status(current_setting('u.fourth')),'no_relay','... and nothing was retired');

-- ── Step order: the old writers are fenced FIRST, and stay fenced while the cutover waits ──────────────────────────
select set_config('u.sixth',atum.matrix_resolve_principal('https://uncarry.test','O-UNC-6')->>'principal',true);
select pg_temp.connect(current_setting('u.sixth'));
select is(pg_temp.err(format('select pg_temp.uncarry(%L,%L)','{"phase":"later"}',current_setting('u.sixth'))),'P0001:matrix_invalid:invalid','an unknown phase is refused');
select is(pg_temp.uncarry('{"phase":"fence"}',current_setting('u.sixth')),'{"state":"retiring","revoked":false,"selections":0}'::jsonb,'phase fence answers retiring');
select is(pg_temp.status(current_setting('u.sixth')),'cloud_connection_exists','... changes nothing but the fence: the status is still the cloud one');
select is((pg_temp.row(current_setting('u.sixth'))).state,'connected','... the cloud row is still connected');
select is(pg_temp.uncarry('{"phase":"fence"}',current_setting('u.sixth')),'{"state":"retiring","revoked":false,"selections":0}'::jsonb,'... and a repeat is the same');
alter table atum_private.provider_connections disable trigger chatgpt_cloud_custody_fence;
update atum_private.provider_connections set refresh_attempt=gen_random_uuid(),refresh_started_at=now(),refresh_lease_until=now()+interval '5 minutes' where owner=current_setting('u.sixth')::uuid;
alter table atum_private.provider_connections enable trigger chatgpt_cloud_custody_fence;
select is(pg_temp.uncarry('{}',current_setting('u.sixth')),'{"state":"busy","revoked":false,"selections":0}'::jsonb,'a live refresh lease: the cutover answers busy');
select is((select state from atum_private.chatgpt_work_home where owner=current_setting('u.sixth')::uuid),'retiring','... but the old writers are already fenced (retiring)');
select is(pg_temp.status(current_setting('u.sixth')),'cloud_connection_exists','... and the status is NOT `work` while the cloud copy exists');
select is(pg_temp.err(format('select pg_temp.connect(%L)',current_setting('u.sixth'))),'PT409:chatgpt_in_work:cloud custody of this login is retired','a connect during the wait is refused');
select is(atum.provider_oauth_prepare(current_setting('u.sixth')::uuid)->>'state','reconnect','the old mint hands out nothing from that moment, even from its cache');
select is(pg_temp.err(format('select atum.provider_oauth_finish(%L,%L,%L,''success'',%L,now()+interval ''1 hour'',3600)',current_setting('u.sixth'),(pg_temp.row(current_setting('u.sixth'))).connection_id,(pg_temp.row(current_setting('u.sixth'))).refresh_attempt,pg_temp.sealed(2))),
  'PT409:chatgpt_in_work:cloud custody of this login is retired','a refresh in flight cannot commit a fresh token');
alter table atum_private.provider_connections disable trigger chatgpt_cloud_custody_fence;
update atum_private.provider_connections set refresh_lease_until=now()-interval '1 minute' where owner=current_setting('u.sixth')::uuid;
alter table atum_private.provider_connections enable trigger chatgpt_cloud_custody_fence;
select is(pg_temp.uncarry('{}',current_setting('u.sixth'))->>'state','work','the retry after the lease completes the cutover');
select is((select state from atum_private.chatgpt_work_home where owner=current_setting('u.sixth')::uuid),'work','... and the ratchet moves to work');
select is(pg_temp.status(current_setting('u.sixth')),'work','... and only then does the status say so');

-- ── The Atum model selection is persisted before the revoke ────────────────────────────────────────────────────────
select set_config('u.seventh',atum.matrix_resolve_principal('https://uncarry.test','O-UNC-7')->>'principal',true);
select set_config('u.s1',atum.matrix_assign_agent(current_setting('u.seventh')::uuid,'https://uncarry.test','unc-s1','@unc-s1:uncarry.test')::text,true);
select set_config('u.s2',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values (current_setting('u.s2')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user) values (current_setting('u.seventh')::uuid,current_setting('u.s2')::uuid,'https://uncarry.test','unc-s2','@unc-s2:uncarry.test');
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default) values (current_setting('u.seventh')::uuid,current_setting('u.s2')::uuid,gen_random_uuid(),'Un-carry fixture two',false);
insert into atum_private.matrix_model_choices(owner,agent,revision,model,effort,policy_digest)
  select current_setting('u.seventh')::uuid,current_setting('u.s2')::uuid,4,'nguyet-thuc','low',policy_digest from atum_private.matrix_model_policy where singleton;
insert into atum_private.matrix_chatgpt_model_choices(owner,agent,model,effort) values (current_setting('u.seventh')::uuid,current_setting('u.s1')::uuid,'gpt-x','high');
select pg_temp.connect(current_setting('u.seventh'));
select is((select count(*)::int from atum_private.matrix_chatgpt_model_choices where owner=current_setting('u.seventh')::uuid),1,'before: the agent is on a ChatGPT selection');
select is(pg_temp.uncarry('{}',current_setting('u.seventh')),'{"state":"work","revoked":true,"selections":1}'::jsonb,'the cutover reports how many selections it moved');
select is((select count(*)::int from atum_private.matrix_chatgpt_model_choices where owner=current_setting('u.seventh')::uuid),0,'after: no ChatGPT selection is left');
select is((select model||'/'||effort||'/'||revision from atum_private.matrix_model_choices where owner=current_setting('u.seventh')::uuid and agent=current_setting('u.s1')::uuid),'nguyet-thuc/medium/1','the agent now HAS a persisted Atum choice (the managed default)');
select is((select model||'/'||effort||'/'||revision from atum_private.matrix_model_choices where owner=current_setting('u.seventh')::uuid and agent=current_setting('u.s2')::uuid),'nguyet-thuc/low/4','an agent that already had an Atum choice keeps it exactly');
select is(pg_temp.uncarry('{}',current_setting('u.seventh'))->>'selections','0','a repeat moves nothing');
select * from finish();
rollback;
