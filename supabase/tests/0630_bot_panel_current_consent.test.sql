-- 0630: a Bot API v2 signed panel requires the person's current consent to the bot, at issue, at
-- redemption (replay included) and at activation, with or without a live app-owned binding.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(53);

\set app '00000000-0000-4000-8000-000000000002'
\set ver '63000000-0000-4000-8000-000000000010'
\set p1 '63000000-0000-4000-8000-000000000001'
\set p2 '63000000-0000-4000-8000-000000000002'
\set p3 '63000000-0000-4000-8000-000000000003'

-- Fixture: Moon as an admitted (active), catalog-listed (bound Matrix identity) Bot API panel app.
update atum_private.app_bots set state='active',issuer='https://mas.test',mas_user='MOONBOT0630',
  matrix_user='@app-moon:atumplatform.com' where app_id=:'app';
insert into atum.principals(id,kind,state) values(:'p1','human','active'),(:'p2','human','active'),(:'p3','human','active');
insert into atum.principal_identities(issuer,subject,principal) values
 ('https://mas.test','CONSENT1',:'p1'),('https://mas.test','CONSENT2',:'p2'),('https://mas.test','CONSENT3',:'p3');
-- P1 and P2 have a recorded Matrix ID (0411); P3 does not.
insert into atum_private.human_matrix_users(principal,issuer,mas_user,matrix_user) values
 (:'p1','https://mas.test','CONSENT1','@consent1:atumplatform.com'),(:'p2','https://mas.test','CONSENT2','@consent2:atumplatform.com');
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,
 conformance_evidence_digest,conformance_checked_at,approved_at)
 values(:'ver',:'app','630.synthetic','internal',2,repeat('1',64),'approved','passed',repeat('2',64),clock_timestamp(),clock_timestamp());
update atum.apps set status='active',active_version_id=:'ver',launch_policy='linked_only' where id=:'app';
select atum.bot_api_app_register(:'app');
select atum.bot_api_operator_set_mode(:'app','bot_api','0630 consent test');
select atum.configure_app_launch_eligibility(:'app',true,'0630 consent synthetic proof',false);
select atum.set_app_launch_endpoint_enabled(atum.register_bot_panel_launch(:'app',:'ver','/atum/launch/panel',array['library'],'https://app.example',true),true);
select atum.register_app_launch_signing_key('consent-key',rtrim(translate(encode(decode(repeat('a5',32),'hex'),'base64'),'+/','-_'),'='));
select atum.bot_api_token_put(:'app','CONSNT123456',repeat('e',64));

-- Suite 0400 commits launch codes into the same CI database. Give each
-- consent scenario its own stable code across issue, redemption and replay.
create function pg_temp.consent_code_hash(n integer) returns text language sql immutable as $$
 select encode(sha256(convert_to('0630:bot-panel:' || n::text, 'UTF8')), 'hex') $$;

create temporary table launch(n integer primary key,id uuid);
create function pg_temp.issue(p uuid,n integer) returns uuid language plpgsql as $$
declare v_id uuid;
begin
 v_id:=(atum.matrix_issue_app_launch_code_for_version(p,'00000000-0000-4000-8000-000000000002','63000000-0000-4000-8000-000000000010',
   'library',0,pg_temp.consent_code_hash(n),'https://atum.example','https://app.example')->>'launch_id')::uuid;
 insert into launch values(n,v_id);
 perform atum.store_app_launch_signature(c.id,c.signing_key_id,c.payload_utf8,repeat('A',86)) from atum.app_launch_codes c where c.id=v_id;
 return v_id;
end $$;
create function pg_temp.try_issue(p uuid,n integer) returns void language sql as $$
 select atum.matrix_issue_app_launch_code_for_version(p,'00000000-0000-4000-8000-000000000002','63000000-0000-4000-8000-000000000010',
   'library',0,pg_temp.consent_code_hash(n),'https://atum.example','https://app.example') $$;
create function pg_temp.redeem(n integer) returns text language sql as $$
 select atum.bot_panel_redeem('CONSNT123456',repeat('e',64),pg_temp.consent_code_hash(n),('63000000-0000-4000-8000-'||lpad((900+n)::text,12,'0'))::uuid,
   lpad(n::text,64,'0'),'63000000-0000-4000-8000-000000000010','https://app.example','library')->>'outcome' $$;
create function pg_temp.replay(n integer) returns jsonb language sql as $$
 select atum.bot_panel_redeem('CONSNT123456',repeat('e',64),pg_temp.consent_code_hash(n),('63000000-0000-4000-8000-'||lpad((900+n)::text,12,'0'))::uuid,
   lpad(n::text,64,'0'),'63000000-0000-4000-8000-000000000010','https://app.example','library') $$;
create function pg_temp.authorize(n integer) returns boolean language sql as $$
 select atum.bot_panel_authorize('CONSNT123456',repeat('e',64),(select id from launch where launch.n=$1)) $$;
create function pg_temp.accept(p uuid) returns void language plpgsql as $$ begin
 perform atum.app_bot_consent(p,'moon',(select disclosure_version from atum_private.app_bots where slug='moon'),'en','ios'); end $$;
create function pg_temp.withdraw(p uuid) returns void language plpgsql as $$ begin perform atum.app_bot_consent_revoke(p,'moon'); end $$;
create function pg_temp.bump_disclosure() returns void language sql as $$
 update atum_private.app_bots set disclosure_version=disclosure_version+1 where slug='moon' $$;
create function pg_temp.catalog_consent(p uuid) returns text language sql as $$
 select x->>'consent' from jsonb_array_elements(atum.app_bot_catalog(p)) x where x->>'slug'='moon' $$;
create function pg_temp.codes(p uuid) returns integer language sql as $$
 select count(*)::integer from atum.app_launch_codes where principal=p and bot_subject is not null $$;

-- 1. The predicate is private ------------------------------------------------------------------------
select ok(not has_function_privilege('service_role','atum_private.bot_panel_consent_state(uuid,uuid,timestamptz)','execute'),'predicate: service_role cannot call it');
select ok(not has_function_privilege('authenticated','atum_private.bot_panel_consent_state(uuid,uuid,timestamptz)','execute'),'predicate: authenticated cannot call it');
select ok(not has_function_privilege('anon','atum_private.bot_panel_consent_state(uuid,uuid,timestamptz)','execute'),'predicate: anon cannot call it');
select ok(not has_function_privilege('authenticated','atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text)','execute'),'issue stays service-only');
select ok(not has_function_privilege('authenticated','atum.bot_panel_launch_authorized(uuid,uuid)','execute'),'authorization stays service-only');

-- 2. No consent: refused before any write -------------------------------------------------------------
select is(pg_temp.catalog_consent(:'p1'),'required','no consent: the catalog says required');
select throws_ok($$select pg_temp.try_issue('63000000-0000-4000-8000-000000000001',1)$$,'42501','app_launch_not_linked','no consent: signed panel refused');
select is(pg_temp.codes(:'p1'),0,'no consent: no launch code written');
select is((select count(*)::integer from atum_private.bot_panel_bindings where principal=:'p1'),0,'no consent: no binding written');
select is((select count(*)::integer from atum_private.bot_panel_attempts where principal=:'p1'),0,'no consent: no link attempt written');
select is((select count(*)::integer from atum_private.bot_api_pairwise_ids where principal_ref='@consent1:atumplatform.com'),0,'no consent: no pairwise id allocated');
-- The 0411 refusal still comes first for a person with no recorded Matrix ID.
select throws_ok($$select pg_temp.try_issue('63000000-0000-4000-8000-000000000003',1)$$,'55000','bot_api_person_unrecorded','unrecorded person: still the retryable 0411 refusal');

-- 3. Accepted consent, never-linked specialist: issued, redeemed and activated ----------------------
select pg_temp.accept(:'p1');
select is(pg_temp.catalog_consent(:'p1'),'accepted','accepted: the catalog says accepted');
select lives_ok($$select pg_temp.issue('63000000-0000-4000-8000-000000000001',1)$$,'accepted consent, never linked: signed panel issued');
select ok((select linked is null from atum_private.bot_panel_bindings where app_id=:'app' and principal=:'p1'),'the independent specialist has never linked (binding linked is null)');
select is((select array_agg(k order by k) from atum.app_launch_codes c, jsonb_object_keys(c.payload_utf8::jsonb) k where c.id=(select id from launch where n=1)),
 array['app_id','app_version_id','audience','embed','expires_at','issued_at','issuer','key_id','launch','operation','profile','protocol_version','purpose','subject','surface'],
 'signed payload shape unchanged');
select is((select bot_subject from atum.app_launch_codes where id=(select id from launch where n=1)),
 jsonb_build_object('kind','bot_api','bot_id',:'app'::uuid,'user_id',atum.bot_api_pairwise_id(:'app','person','@consent1:atumplatform.com'),'binding_revision',0),
 'signed subject unchanged: chat user id and binding revision');
select is(pg_temp.redeem(1),'redeemed','accepted consent: redeemed');
select ok(pg_temp.authorize(1),'accepted consent: activation authorized');

-- 4. Withdrawn after redemption (never-linked binding) ------------------------------------------------
select pg_temp.withdraw(:'p1');
select is(pg_temp.catalog_consent(:'p1'),'required','withdrawn: the catalog says required');
select ok(not pg_temp.authorize(1),'withdrawn after redemption: activation refused');
select is(pg_temp.replay(1)->>'outcome','invalid','withdrawn after redemption: even the identical replay is refused');

-- 5. Withdrawn before issue ---------------------------------------------------------------------------
select throws_ok($$select pg_temp.try_issue('63000000-0000-4000-8000-000000000001',2)$$,'42501','app_launch_not_linked','withdrawn before issue: refused');
select is(pg_temp.codes(:'p1'),1,'withdrawn before issue: no code written');

-- 6. Withdrawn between issue and redemption -----------------------------------------------------------
select pg_temp.accept(:'p1');
select lives_ok($$select pg_temp.issue('63000000-0000-4000-8000-000000000001',3)$$,'re-accepted: issued');
select pg_temp.withdraw(:'p1');
select is(pg_temp.redeem(3),'invalid','withdrawn between issue and redemption: redemption refused');
select ok(not pg_temp.authorize(3),'withdrawn between issue and redemption: activation refused');
select isnt((select state from atum.app_launch_codes where id=(select id from launch where n=3)),'redeemed','withdrawn between issue and redemption: code never redeemed');

-- 7. Withdrawn and re-accepted between issue and redemption: the older launch stays dead ----------------
select pg_temp.accept(:'p1');
select lives_ok($$select pg_temp.issue('63000000-0000-4000-8000-000000000001',4)$$,'issued under consent');
select pg_sleep(0.003);
select pg_temp.withdraw(:'p1');
select pg_temp.accept(:'p1');
select is(pg_temp.catalog_consent(:'p1'),'accepted','re-accepted: consent is current again');
select is(pg_temp.redeem(4),'invalid','re-accepted after issue: the older launch is not revived');
select lives_ok($$select pg_temp.issue('63000000-0000-4000-8000-000000000001',5)$$,'re-accepted: a new launch is issued');
select is(pg_temp.redeem(5),'redeemed','re-accepted: the new launch redeems');

-- 8. Stale disclosure before issue --------------------------------------------------------------------
select pg_temp.bump_disclosure();
select is(pg_temp.catalog_consent(:'p1'),'required','new disclosure: the catalog says required');
select throws_ok($$select pg_temp.try_issue('63000000-0000-4000-8000-000000000001',6)$$,'42501','app_launch_not_linked','stale disclosure before issue: refused');
select ok(not pg_temp.authorize(5),'stale disclosure: an activated launch is refused');

-- 9. Stale disclosure between issue and redemption ----------------------------------------------------
select pg_temp.accept(:'p1');
select lives_ok($$select pg_temp.issue('63000000-0000-4000-8000-000000000001',7)$$,'current disclosure accepted: issued');
select pg_temp.bump_disclosure();
select is(pg_temp.redeem(7),'invalid','stale disclosure between issue and redemption: redemption refused');
select ok(not pg_temp.authorize(7),'stale disclosure between issue and redemption: activation refused');

-- 10. Live binding: the app-owned link never substitutes for consent -----------------------------------
select pg_temp.accept(:'p1');
select atum.matrix_bot_panel_status(:'p1',:'app');
select is(atum.bot_panel_complete_link('CONSNT123456',repeat('e',64),
 atum.bot_panel_link_attempt('CONSNT123456',repeat('e',64),atum.bot_api_pairwise_id(:'app','person','@consent1:atumplatform.com'))
  ||'{"profile":"atum.bot-link-completion/1","state":"linked"}'::jsonb)->>'state','linked','the specialist links through the real completion path');
select ok((select linked from atum_private.bot_panel_bindings where app_id=:'app' and principal=:'p1'),'binding is live (linked)');
select lives_ok($$select pg_temp.issue('63000000-0000-4000-8000-000000000001',8)$$,'live binding with consent: issued');
select is(pg_temp.redeem(8),'redeemed','live binding with consent: redeemed');
select pg_temp.withdraw(:'p1');
select ok(not pg_temp.authorize(8),'live binding, withdrawn after redemption: activation refused');
select is(pg_temp.replay(8)->>'outcome','invalid','live binding, withdrawn: identical replay refused');
select throws_ok($$select pg_temp.try_issue('63000000-0000-4000-8000-000000000001',9)$$,'42501','app_launch_not_linked','live binding, withdrawn: issue refused');
select pg_temp.accept(:'p1');
select lives_ok($$select pg_temp.issue('63000000-0000-4000-8000-000000000001',10)$$,'live binding, re-accepted: issued');
select pg_temp.bump_disclosure();
select is(pg_temp.redeem(10),'invalid','live binding, stale disclosure between issue and redemption: refused');

-- 11. Membership: the panel admits exactly whom Bot API chat admits ------------------------------------
select pg_temp.accept(:'p1');
update atum_private.app_bots set state='acceptance',acceptance_principals=array[:'p2'::uuid] where slug='moon';
select throws_ok($$select pg_temp.try_issue('63000000-0000-4000-8000-000000000001',11)$$,'42501','app_launch_app_unavailable','outside the acceptance cohort: refused as unavailable');
select pg_temp.accept(:'p2');
select lives_ok($$select pg_temp.issue('63000000-0000-4000-8000-000000000002',12)$$,'inside the acceptance cohort: issued');
update atum_private.app_bots set acceptance_principals='{}' where slug='moon';
select is(pg_temp.redeem(12),'invalid','removed from the cohort between issue and redemption: refused');
update atum_private.app_bots set state='paused' where slug='moon';
select throws_ok($$select pg_temp.try_issue('63000000-0000-4000-8000-000000000001',13)$$,'42501','app_launch_app_unavailable','paused bot: refused as unavailable');

-- 12. Catalog: a bot with no bound Matrix identity is not listed, so it cannot issue ---------------------
update atum_private.app_bots set state='active',issuer=null,mas_user=null,matrix_user=null where slug='moon';
select throws_ok($$select pg_temp.try_issue('63000000-0000-4000-8000-000000000001',14)$$,'42501','app_launch_app_unavailable','unlisted bot: refused as unavailable');

select * from finish();
rollback;
