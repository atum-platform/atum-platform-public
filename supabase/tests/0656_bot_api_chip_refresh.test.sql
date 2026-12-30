-- One isolated transaction. The multi-connection harness commits the same seed separately.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0656_chip_refresh.seed.sql
\set app '65600000-0000-4000-8000-000000000001'
\set ver '65600000-0000-4000-8000-000000000002'
\set usr '65600000-0000-4000-8000-000000000003'
\set room '!chips0656:chat.example'
select numeric_id chat from atum_private.bot_api_pairwise_ids where app_id=:'app' and kind='person' \gset
create temporary table fixture as select :'app'::uuid app,:'ver'::uuid ver,:'usr'::uuid usr,:'room'::text room,:chat::bigint chat;
create function pg_temp.report(seq bigint,st text default 'linked',rid text default 'synthetic-report-1') returns jsonb language sql as $$
 select atum.bot_panel_report_binding('CHIPSTEST656',repeat('e',64),chat,st,rid,seq) from fixture $$;
create function pg_temp.configure(kinds text[] default array['message','chip_dismiss','chip_refresh']) returns jsonb language sql as $$
 select atum.bot_api_webhook_set(app,config_epoch,'https://neutral-chips-0656.atumplatform.com/hook','secret',kinds)
 from fixture join atum_private.bot_api_apps on app_id=app $$;
create function pg_temp.consider(rev bigint default 0) returns text language sql as $$
 select atum_private.bot_api_chip_refresh_consider(usr,app,ver,room,rev) from fixture $$;
create function pg_temp.claim() returns jsonb language sql as $$
 select atum.bot_api_webhook_claim(app,'owner',8) from fixture $$;
create function pg_temp.source() returns jsonb language sql as $$
 select atum.bot_api_chat_chips_revision_source(app,ver,chat) from fixture $$;
create function pg_temp.counts() returns bigint[] language sql as $$
 select array[(select count(*) from atum_private.bot_api_chip_refresh_state where app_id=app),
   (select count(*) from atum_private.bot_api_admissions where app_id=app),
   (select count(*) from atum_private.bot_api_deliveries where app_id=app)] from fixture $$;
create function pg_temp.complete(status integer,outcome text default 'retry') returns text language sql as $$
 select atum.bot_api_webhook_complete(app,delivery_id,'owner',lease_fence,config_epoch,outcome,null,null,status)->>'state'
 from fixture join atum_private.bot_api_deliveries on app_id=app where state='leased' $$;

select ok(has_function_privilege('service_role',p.oid,'execute') and not has_function_privilege('anon',p.oid,'execute')
  and not has_function_privilege('authenticated',p.oid,'execute') and p.prosecdef and p.pronargdefaults=0,
  'service only, no defaults '||p.oid::regprocedure)
from pg_proc p where pronamespace='atum'::regnamespace and (proname in ('bot_panel_report_binding','bot_api_chat_chips_revision_source')
  or (proname='matrix_app_bot_chat_chips_read' and pronargs=6) or (proname='bot_api_webhook_info' and pronargs=2));
select ok(not has_function_privilege('service_role',oid,'execute'),'private helper '||proname)
 from pg_proc where pronamespace='atum_private'::regnamespace and proname like 'bot_api_chip_refresh_%';

-- F, C. Opt-in and legacy overloads.
select pg_temp.configure(array['message']);
select is(atum.matrix_app_bot_chat_chips_read(:'usr',:'app',:'ver',:'room',true,true)::text,
  atum.matrix_app_bot_chat_chips_read(:'usr',:'app',:'ver',:'room',true)::text,'legacy read bytes');
select is(pg_temp.counts(),array[0,0,0]::bigint[],'no subscription, zero writes');
select pg_temp.configure(array['message','chip_dismiss']);
select pg_temp.configure(array['message','chip_refresh']);
select pg_temp.configure();
select is(atum.bot_api_webhook_info(:'app')#>'{info,allowed_updates}','["message","chip_dismiss"]','legacy info');
select is(atum.bot_api_webhook_info(:'app',true)#>'{info,allowed_updates}','["message","chip_dismiss","chip_refresh"]','full info');
select throws_ok(format('select pg_temp.configure(%L::text[])',k),'22023','bot_api_invalid','bad kinds '||k)
 from unnest(array['{chip_refresh}','{message,message}','{message,chip_refresh,chip_dismiss}','{message,other}']) k;

-- G. The app asserts link state only in its own pairwise space.
select throws_ok('select pg_temp.report('||seq||')','22023','bot_api_invalid','invalid report_seq '||seq)
 from unnest(array['0','-1','9007199254740992','null']) seq;
select throws_ok($$select pg_temp.report(1,'wrong')$$,'22023','bot_api_invalid','invalid state');
select throws_ok($$select pg_temp.report(1,'linked','short')$$,'22023','bot_api_invalid','invalid id');
select throws_ok($$select atum.bot_panel_report_binding('CHIPSTEST656',repeat('e',64),0,'linked','synthetic-report-1',1)$$,
 '22023','bot_api_not_found','unknown user refused');
select is(pg_temp.consider(),'skip:binding','no binding minted');
select is(pg_temp.report(10),'{"applied":true,"duplicate":false,"stale":false,"binding_revision":1,"linked":true,"link_confirmed":true}'::jsonb,'first report confirms');
select is(pg_temp.report(10)->>'duplicate','true','retry is duplicate');
select throws_ok($$select pg_temp.report(10,'unlinked')$$,'PT409','bot_api_report_seq_conflict','equal sequence different state');
select throws_ok($$select pg_temp.report(10,'linked','synthetic-report-2')$$,'PT409','bot_api_report_seq_conflict','equal sequence different id');
select atum.matrix_bot_panel_status(:'usr',:'app');
select is(pg_temp.report(11,'unlinked')->>'binding_revision','2','unlink bumps');
select is(pg_temp.report(10)->>'stale','true','delayed link ignored');
select is(pg_temp.report(12,'unlinked')->>'binding_revision','2','repeated unlink stable');
select ok((select bool_and(receipt is null and expires_at<=clock_timestamp()) from atum_private.bot_panel_attempts where app_id=:'app'),'obsolete attempt expired without receipt');
select is(pg_temp.report(13)->>'binding_revision','3','relink bumps');
select atum.matrix_bot_panel_status(:'usr',:'app');
select is(pg_temp.report(14)->>'binding_revision','3','reaffirmation stable');
select atum.bot_panel_complete_link('CHIPSTEST656',repeat('e',64),jsonb_build_object('profile','atum.bot-link-completion/1',
 'attempt_id',id,'user_id',user_id,'app_version_id',app_version_id,'expected_revision',revision,'state','linked'))
 from atum_private.bot_panel_attempts where app_id=:'app' and revision=3;
select is(pg_temp.report(14)->>'link_confirmed','false','duplicate observes intervening completeLink');
select is(pg_temp.consider(),'skip:binding','desktop receipt alone is insufficient');
select is(pg_temp.report(15)->>'binding_revision','5','unconfirmed true bumps');
select is(pg_temp.source()->'source','null'::jsonb,'no row has no source');

-- A. Refresh neither grants nor redirects send authority, including after pruning.
select throws_ok($$select atum.bot_api_chat_resolve(app,chat) from fixture$$,'22023','bot_api_not_found','no admission');
select is(pg_temp.consider(),'enqueued:never_set','reported, current consent, no chips');
select throws_ok($$select atum.bot_api_chat_resolve(app,chat) from fixture$$,'22023','bot_api_not_found','hint alone grants nothing');
select is(pg_temp.consider(),'skip:cooldown','cooldown');
select is(pg_temp.counts(),array[1,1,1]::bigint[],'one state, admission and delivery');
select ok(d.exact_body=adm.public_update::text and d.exact_body_sha256=encode(sha256(convert_to(d.exact_body,'UTF8')),'hex')
  and adm.public_update->'chip_refresh'=jsonb_build_object('date',(adm.public_update#>>'{chip_refresh,date}')::bigint,
  'reason','never_set','revision',0,'chat',jsonb_build_object('id',:chat,'type','private','first_name','Atum user'),
  'from',jsonb_build_object('id',:chat,'is_bot',false,'first_name','Atum user')),'exact public bytes and digest')
 from atum_private.bot_api_deliveries d join atum_private.bot_api_admissions adm on adm.id=d.admission_id where d.app_id=:'app';
insert into atum_private.bot_api_admissions(app_id,source_transport,room_ref,event_ref,source_kind,mode,
 admitted_room_ref,chat_id,update_id,public_update,access_epoch,admitted_at)
 values(:'app','client_sync','!older:test','$real','message','bot_api','!older:test',:chat,700,'{}',1,now()-interval '31 days');
select is(atum.bot_api_chat_resolve(:'app',:chat)->>'room_ref','!older:test','newer hint cannot redirect');
select atum.bot_api_prune();
select throws_ok($$select atum.bot_api_chat_resolve(app,chat) from fixture$$,'22023','bot_api_not_found','hint cannot extend a pruned admission');
select pg_temp.configure();
select is(terminal_reason,'dropped_by_allowed_updates','resubscribe drops pending hint') from atum_private.bot_api_deliveries where app_id=:'app';
select throws_ok($$select atum.bot_api_operator_replay(app,delivery_id,'replay') from fixture join atum_private.bot_api_deliveries on app_id=app$$,
 '22023','bot_api_invalid','no replay');
select ok(fenced_at is null,'never leased, no fence') from atum_private.bot_api_chip_refresh_state where app_id=:'app';

delete from atum_private.bot_api_chip_refresh_state where app_id=:'app';
delete from atum_private.bot_api_admissions where app_id=:'app';

-- B/D. Exercise each refusal in its own subtransaction, before and after admission.
create function pg_temp.refusal(scenario text,mutation text,queued boolean) returns text language plpgsql as $$
declare
 f fixture;
 result text;
 passed boolean;
begin
 select * into f from fixture;
 begin
   if queued and pg_temp.consider()<>'enqueued:never_set' then raise exception 'bad fixture'; end if;
   execute replace(replace(mutation,'@app',quote_literal(f.app)),'@usr',quote_literal(f.usr));
   if queued then
     passed := pg_temp.claim()='[]'; passed := passed and exists(select from atum_private.bot_api_deliveries
       where app_id=f.app and state='dead_letter' and attempt=0);
   else
     result := pg_temp.consider();
     passed := result like 'skip:%' and pg_temp.counts()=array[0,0,0]::bigint[];
   end if;
   raise exception using errcode='Z0656';
 exception when sqlstate 'Z0656' then null;
 end;
 return ok(passed,scenario||case when queued then ' superseded before POST' else ' refused without writes' end);
end $$;
select pg_temp.refusal(scenario,mutation,queued)
from (values
 ('unlink',$$select pg_temp.report(16,'unlinked')$$,true),
 ('missing consent',$$delete from atum_private.app_bot_consents where app_id=@app$$,true),
 ('revoked',$$select atum.app_bot_consent_revoke(@usr,'neutral-chips-0656')$$,true),
 ('disclosure',$$update atum_private.app_bots set disclosure_version=2 where app_id=@app$$,true),
 ('null link',$$update atum_private.bot_panel_bindings set linked=null where app_id=@app$$,true),
 ('historic link',$$update atum_private.bot_panel_bindings set link_report_revision=null where app_id=@app$$,true),
 ('generation',$$update atum_private.bot_panel_bindings set link_report_revision=2 where app_id=@app$$,true),
 ('room',$$update atum_private.canonical_rooms set room_id='!other:test' where app_id=@app$$,true),
 ('host',$$update atum_private.bot_api_webhooks set url='https://other.example/hook' where app_id=@app$$,true),
 ('unsubscribe',$$select pg_temp.configure(array['message'])$$,true),
 ('transport',$$update atum_private.bot_api_apps set transport_mode='legacy_turn' where app_id=@app$$,true),
 ('endpoint paused',$$select atum.bot_api_operator_pause(@app,'pause')$$,false),
 ('bot paused',$$update atum_private.app_bots set state='paused' where app_id=@app$$,false),
 ('disabled',$$update atum.apps set status='disabled',disabled_reason='disabled test' where id=@app$$,false),
 ('access revoked',$$select atum.bot_api_access_revoke(@app)$$,false),
 ('no pairwise',$$delete from atum_private.bot_api_pairwise_ids where app_id=@app and kind='person'$$,true),
 ('id exhausted',$$update atum_private.bot_api_apps set next_update_id=9007199254740991 where app_id=@app$$,false)
) cases(scenario,mutation,recheck) cross join (values(true),(false)) stages(queued) where recheck or not queued;
select pg_temp.refusal('publish before lease',$$select atum.bot_api_chat_chips_set(app,ver,chat,'[]',repeat('b',64),0,null,5) from fixture$$,true);
select pg_temp.refusal('version replacement',$$
  insert into atum.app_versions(id,app_id,version,runtime_kind,runtime_base_url,protocol_version,config_digest,status,
    conformance_status,conformance_evidence_digest,conformance_checked_at,approved_at)
  values('65600000-0000-4000-8000-000000000004',@app,'656.next','remote','https://neutral-chips-0656.atumplatform.com',
    2,repeat('a',64),'approved','passed',repeat('b',64),clock_timestamp(),clock_timestamp());
  update atum.apps set active_version_id='65600000-0000-4000-8000-000000000004' where id=@app$$,true);
select pg_temp.refusal('relink',$$select pg_temp.report(16,'unlinked'); select pg_temp.report(17)$$,true);
select pg_temp.refusal('access epoch',$$update atum_private.bot_api_apps set access_epoch=access_epoch+1 where app_id=@app$$,true);
select pg_temp.refusal('pending fenced',$$update atum_private.bot_api_chip_refresh_state set fenced_at=now(),fenced_binding_revision=5 where app_id=@app$$,true);
select pg_temp.refusal('reaccept '||writer,
  $$select atum.app_bot_consent_revoke(@usr,'neutral-chips-0656'); select atum.$$||writer||$$(@usr,'neutral-chips-0656',1,'vi','ios')$$,true)
  from unnest(array['app_bot_consent_pre_0266','app_bot_consent']) writer;
select pg_temp.refusal('guest reaccept',$$update atum_private.app_bots set guest_enabled=true,direct_profile='atum.turn-memory/2' where app_id=@app;
 select atum.app_bot_consent_revoke(@usr,'neutral-chips-0656'); select atum.app_bot_consent(@usr,'neutral-chips-0656',1,'en','ios')$$,true);
select is(atum_private.bot_api_chip_refresh_consider(:'usr',:'app',gen_random_uuid(),:'room',0),'skip:version','wrong version');

-- I. A failure after allocating the id and writing the admission/delivery rolls all of them back.
savepoint injected;
alter table atum_private.bot_api_chip_refresh_state add constraint fail_hint check(false);
select is(atum.matrix_app_bot_chat_chips_read(:'usr',:'app',:'ver',:'room',true,true),
 atum.matrix_app_bot_chat_chips_read(:'usr',:'app',:'ver',:'room',true),'failed admission preserves read');
select is(pg_temp.counts(),array[0,0,0]::bigint[],'failed admission atomic');
rollback to injected;

-- D/E/L. No completion, failed completion, expired lease and later activity.
select is(pg_temp.consider(),'enqueued:never_set','eligible');
update atum_private.bot_api_chip_refresh_state set last_enqueued_at=now()-interval '11 minutes' where app_id=:'app';
select is(pg_temp.consider(),'skip:in_flight','cannot replace unfinished hint');
select is(jsonb_array_length(pg_temp.claim()),1,'first lease');
select ok(fenced_at is not null and fenced_binding_revision=binding_revision and fence_reason='leased','lease arms fence')
 from atum_private.bot_api_chip_refresh_state where app_id=:'app';
update atum_private.bot_api_admissions set admitted_at=now()-interval '6 minutes' where app_id=:'app';
select is(pg_temp.claim(),'[]','overlap after TTL');
select is(state,'leased','live lease survives') from atum_private.bot_api_deliveries where app_id=:'app';
select throws_ok($$select atum.bot_api_webhook_complete(app,delivery_id,'wrong',lease_fence,config_epoch,'accepted',null,null,200)
  from fixture join atum_private.bot_api_deliveries on app_id=app$$,'PT409','bot_api_lease_lost','wrong owner');
select is(pg_temp.consider(),'skip:fenced','lost response or failed completion');
update atum_private.bot_api_deliveries set lease_expires_at=now()-interval '1 second' where app_id=:'app';
select is(pg_temp.claim(),'[]','expired lease never retried');
select is(fence_reason,'lease_expired','sweep keeps fence') from atum_private.bot_api_chip_refresh_state where app_id=:'app';
select is(pg_temp.consider(),'skip:fenced','swept lease stays fenced');
select pg_temp.report(15);
select pg_temp.report(14);
select is(pg_temp.consider(),'skip:fenced','duplicate and stale reports cannot clear');
select pg_temp.report(16,'unlinked');
select ok(fenced_at is not null,'unlink keeps fence') from atum_private.bot_api_chip_refresh_state where app_id=:'app';
select pg_temp.report(17);
select is(pg_temp.consider(),'enqueued:never_set','newer linked report lifts fence');

create function pg_temp.outcome(status integer,outcome text,expected text,reason text) returns text language plpgsql as $$
declare f fixture; passed boolean; result text; item jsonb;
begin
 select * into f from fixture;
 begin
   item := pg_temp.claim()->0;
   if outcome='omitted' then
     result := atum.bot_api_webhook_complete(f.app,(item->>'delivery_id')::uuid,'owner',
       (item->>'lease_fence')::bigint,(item->>'config_epoch')::bigint,'accepted')->>'state';
   else result := pg_temp.complete(status,outcome); end if;
   passed := result=expected and exists(select from atum_private.bot_api_chip_refresh_state
      where app_id=f.app and fence_reason is not distinct from reason and (fenced_at is null)=(expected='accepted'))
     and exists(select from atum_private.bot_api_webhooks where app_id=f.app and paused_at is null and last_error is null
       and (last_2xx_at is not null)=(expected='accepted'));
   perform pg_temp.claim();
   passed := passed and exists(select from atum_private.bot_api_deliveries
      where delivery_id=(item->>'delivery_id')::uuid and state=expected);
   update atum_private.bot_api_chip_refresh_state set last_enqueued_at=now()-interval '11 minutes' where app_id=f.app;
   if expected='accepted' then passed := passed and pg_temp.consider()='enqueued:never_set';
   else
     for i in 1..3 loop
       passed := passed and pg_temp.consider()='skip:fenced';
       update atum_private.bot_api_chip_refresh_state set last_enqueued_at=now()-i*interval '1 day' where app_id=f.app;
     end loop;
   end if;
   raise exception using errcode='Z0656';
 exception when sqlstate 'Z0656' then null;
 end;
 return ok(passed,outcome||' HTTP '||coalesce(status::text,'null')||' -> '||expected||' and fence policy');
end $$;
select pg_temp.outcome(status,outcome,expected,reason) from (values
 (200,'accepted','accepted',null),(299,'accepted','accepted',null),(410,'paused','dead_letter','gone_410'),
 (404,'paused','dead_letter','delivery_failed'),(500,'retry','dead_letter','delivery_failed'),
 (503,'retry','dead_letter','delivery_failed'),(400,'retry','dead_letter','delivery_failed'),
 (null,'retry','dead_letter','delivery_failed'),(null,'quarantined','quarantined','delivery_failed'),
 (null,'accepted','dead_letter','delivery_failed'),(null,'omitted','dead_letter','delivery_failed'),
 (200,'retry','dead_letter','delivery_failed'),(300,'accepted','dead_letter','delivery_failed')
) cases(status,outcome,expected,reason);
update atum_private.bot_api_deliveries set attempt=1 where app_id=:'app' and state='pending';
select is(pg_temp.claim(),'[]','attempted hint swept');
select is((select terminal_reason from atum_private.bot_api_deliveries where app_id=:'app' order by update_id desc limit 1),
 'chip_refresh_expired','sweep attempted');
delete from atum_private.bot_api_chip_refresh_state where app_id=:'app';
delete from atum_private.bot_api_admissions where app_id=:'app';

-- B/H. Real publish and dismissal bytes. The row's expiry alone cannot detect a partial expiry.
select atum.bot_api_chat_chips_set(:'app',:'ver',:chat,
 '[{"id":"one","kind":"reply","text":"One","expires_at":4102444800000,"dismissible":true},
   {"id":"two","kind":"reply","text":"Two","expires_at":4102444800000,"dismissible":true}]',
 repeat('a',64),0,now()+interval '1 day',7);
select is(pg_temp.source(),'{"revision":1,"binding_revision":7,"source":"set"}'::jsonb,'publish source');
select is(pg_temp.consider(1),'skip:fresh','fresh set');
select is(pg_temp.consider(0),'skip:changed','publish after read');
select is(pg_temp.counts(),array[0,0,0]::bigint[],'fresh set has no hint state');
update atum_private.bot_api_chat_chips set chips=jsonb_set(chips,'{0,expires_at}','1') where app_id=:'app';
select is(pg_temp.consider(1),'enqueued:expired','partial expiry');
update atum_private.bot_api_admissions set admitted_at=now()-interval '6 minutes' where app_id=:'app';
select is(pg_temp.claim(),'[]','stale pending sweep');
select is(terminal_reason,'chip_refresh_expired','pending TTL') from atum_private.bot_api_deliveries where app_id=:'app';
update atum_private.bot_api_chat_chips set chips=jsonb_set(chips,'{1,expires_at}','1') where app_id=:'app';
update atum_private.bot_api_chip_refresh_state set last_enqueued_at=now()-interval '11 minutes' where app_id=:'app';
select is(pg_temp.consider(1),'enqueued:expired','full expiry');
select pg_temp.configure();
select atum.bot_api_chat_chips_set(:'app',:'ver',:chat,
 '[{"id":"three","kind":"reply","text":"Three","expires_at":4102444800000,"dismissible":true}]',
 repeat('b',64),1,now()+interval '1 day',7);
select atum.matrix_app_bot_chat_chips_dismiss(:'usr',:'app',:'ver',:'room',chips#>>'{0,instance_id}',2)
 from atum_private.bot_api_chat_chips where app_id=:'app';
select is(pg_temp.source(),'{"revision":3,"binding_revision":7,"source":"dismiss"}'::jsonb,'dismissal digest source');
update atum_private.bot_api_chat_chips set updated_at=now()-interval '59 minutes' where app_id=:'app';
select is(pg_temp.consider(3),'skip:fresh','empty at 59 minutes');
update atum_private.bot_api_chat_chips set updated_at=now()-interval '61 minutes' where app_id=:'app';
update atum_private.bot_api_chip_refresh_state set last_enqueued_at=now()-interval '11 minutes' where app_id=:'app';
select is(pg_temp.consider(3),'skip:cooldown','hourly empty throttle');
update atum_private.bot_api_chip_refresh_state set last_enqueued_at=now()-interval '61 minutes' where app_id=:'app';
select is(pg_temp.consider(3),'enqueued:empty','empty at 61 minutes');
select atum.bot_api_ingress_admit(:'app','client_sync',:'room','$real','message',:'room',
 '{"sender_principal_ref":"@chips_person_0656:atumplatform.com","display_name":"Alex","timestamp":1765190001,"kind":"text","text":"hello"}');
create temporary table leases as select pg_temp.claim() items;
select ok((items->0->>'exact_body')::jsonb ? 'chip_dismiss' and (items->1->>'exact_body')::jsonb ? 'message'
 and (items->2->>'exact_body')::jsonb ? 'chip_refresh' and not (items->2 ? 'read_event_ref'),
 'three independent FIFOs, hint last, no read refs') from leases;
select is(atum.bot_api_webhook_complete(:'app',(items#>>'{1,delivery_id}')::uuid,'owner',
  (items#>>'{1,lease_fence}')::bigint,(items#>>'{1,config_epoch}')::bigint,'paused',null,null,404)->>'state',
  'paused','message 404 still pauses') from leases;
select is(atum.bot_api_webhook_complete(:'app',(items#>>'{2,delivery_id}')::uuid,'owner',
  (items#>>'{2,lease_fence}')::bigint,(items#>>'{2,config_epoch}')::bigint,'accepted',null,null,204)->>'state',
  'accepted','hint completes independently') from leases;
select ok(paused_at is not null,'hint cannot unpause endpoint') from atum_private.bot_api_webhooks where app_id=:'app';
select pg_temp.configure();
select pg_temp.report(18,'unlinked');
select is(pg_temp.source(),'{"revision":0,"binding_revision":8,"source":null}'::jsonb,'invalidated row never labeled set');
select is(pg_temp.report(17)->>'stale','true','old report does not undo invalidation');
select pg_temp.report(19);
select atum.bot_api_chat_chips_set(:'app',:'ver',:chat,'[]',repeat('d',64),0,null,9);
select is(pg_temp.report(20)->>'binding_revision','9','reassertion does not invalidate a current set');
select is(pg_temp.source()->>'source','set','set survives reassertion');
select is(atum.bot_api_chat_chips_revision_source(:'app',gen_random_uuid(),:chat)->'source','null'::jsonb,'wrong version');
update atum_private.canonical_rooms set room_id='!other:test' where app_id=:'app';
select is(pg_temp.source()->'source','null'::jsonb,'changed room');
-- Version supersession exposes zero even with a stored revision and a confirmed binding.
delete from atum_private.bot_api_chip_refresh_state where app_id=:'app';
select atum.bot_api_chat_chips_set(:'app',:'ver',:chat,'[]',repeat('e',64),0,null,9);
insert into atum.app_versions(id,app_id,version,runtime_kind,runtime_base_url,protocol_version,config_digest,status,
  conformance_status,conformance_evidence_digest,conformance_checked_at,approved_at)
values('65600000-0000-4000-8000-000000000004',:'app','656.next','remote','https://neutral-chips-0656.atumplatform.com',
  2,repeat('a',64),'approved','passed',repeat('b',64),clock_timestamp(),clock_timestamp());
update atum.apps set active_version_id='65600000-0000-4000-8000-000000000004' where id=:'app';
select is(pg_temp.source()->'source','null'::jsonb,'old version no longer valid');
select is(atum_private.bot_api_chip_refresh_consider(:'usr',:'app','65600000-0000-4000-8000-000000000004','!other:test',0),
 'enqueued:never_set','superseded version exposes zero');
select * from finish();
rollback;
