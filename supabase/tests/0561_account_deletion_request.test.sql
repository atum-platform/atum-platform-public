-- Exercise the same request authority on fresh and populated audit-shaped histories.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error';
exception when others then return sqlerrm; end $$;
create function pg_temp.nonce(p_label text) returns text language sql as $$
  select translate(rtrim(encode(sha256(convert_to(p_label,'UTF8')),'base64'),'='),'+/','-_') $$;
create function pg_temp.h(p_text text) returns text language sql as $$
  select encode(sha256(convert_to(p_text,'UTF8')),'hex') $$;
create function pg_temp.issue(p_subject text, p_nonce text) returns jsonb language plpgsql as $$
declare result jsonb;
begin
  result:=atum.account_deletion_status(current_setting('s.issuer'),p_subject,'DELCLIENT00000000000000000',pg_temp.h(p_nonce));
  -- Authentication happens in a later wall-clock second. Set only the test
  -- issuance time so these fast assertions do not need real-time sleeps.
  update atum_private.account_deletion_reauth_nonces set created_at=created_at-interval '1 second'
    where nonce_hash=pg_temp.h(p_nonce);
  return result;
end $$;
create function pg_temp.reauth(p_sub text, p_nonce text, p_auth_offset int default 0, p_exp_offset int default 3600,
  p_aud jsonb default '"DELCLIENT00000000000000000"', p_sig text default 'valid') returns jsonb language sql as $$
  select jsonb_build_object('signature',p_sig,'claims',jsonb_build_object('iss',current_setting('s.issuer'),'aud',p_aud,
    'sub',p_sub,'nonce_hash',pg_temp.h(p_nonce),'auth_time',floor(extract(epoch from clock_timestamp()))+p_auth_offset,
    'exp',floor(extract(epoch from clock_timestamp()))+p_exp_offset)) $$;
create function pg_temp.req(p_subject text, p_key text, p_digest text, p_reauth jsonb, p_token text default repeat('a',64))
returns jsonb language sql as $$
  select atum.account_deletion_request(current_setting('s.issuer'),p_subject,'DELCLIENT00000000000000000',p_key,p_digest,
    p_token,false,p_reauth,pg_temp.h('bearer-'||p_subject)) $$;
-- ── Fixture ───────────────────────────────────────────────────────────────────────────
select set_config('s.issuer','https://deletion.test/',true);
-- A: the person who deletes. Named, so 0424 assigns a handle; a Matrix user; an agent and executor; Protons.
select set_config('s.a',atum.matrix_resolve_principal_named(current_setting('s.issuer'),'01JZZZZZZZZZZZZZZZZZZZZZZA','Del Alpha')->>'principal',true);
select atum.drive_mapping_provision_begin(current_setting('s.issuer'),'01JZZZZZZZZZZZZZZZZZZZZZZA');
select atum.drive_mapping_provision_finish(current_setting('s.a')::uuid,'opencloud-dela','space-dela');
insert into atum_private.drive_mount_tokens(digest,owner,computer,incarnation,host_digest,space_id,expires_at)
  values(repeat('d',64),current_setting('s.a')::uuid,gen_random_uuid(),gen_random_uuid(),repeat('e',64),'space-dela',
    clock_timestamp()+interval '30 minutes');
select set_config('s.a_agent',atum.matrix_assign_agent(current_setting('s.a')::uuid,current_setting('s.issuer'),
  'delagent','@delagent:deletion.test')::text,true);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state)
  values('45200000-0000-4000-8000-0000000000e1',current_setting('s.a')::uuid,current_setting('s.a_agent')::uuid,
    'dela-device',gen_random_uuid(),'active');
select ledger.topup(current_setting('s.a')::uuid,5000000,'deletion-fixture-a','deletion-fixture-a');
-- B owns a company with another member; C has seller earnings; D has an unreconciled App Store purchase.
select set_config('s.b',atum.matrix_resolve_principal(current_setting('s.issuer'),'DELB')->>'principal',true);
select set_config('s.c',atum.matrix_resolve_principal(current_setting('s.issuer'),'DELC')->>'principal',true);
select set_config('s.d',atum.matrix_resolve_principal(current_setting('s.issuer'),'DELD')->>'principal',true);
select set_config('s.e',atum.matrix_resolve_principal(current_setting('s.issuer'),'DELE')->>'principal',true);
select set_config('s.m',atum.matrix_resolve_principal(current_setting('s.issuer'),'DELM')->>'principal',true);
insert into atum_private.company_creation_allowlist(principal,note) values(current_setting('s.b')::uuid,'0452 fixture')
  on conflict do nothing;
select set_config('s.company',(atum.company_workspace_command_v11(current_setting('s.b')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Deletion Co'))#>>'{company,id}'),true);
select atum.company_workspace_command(current_setting('s.b')::uuid,'invite',current_setting('s.company')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'memberPrincipal',current_setting('s.m'),'role','member'));
select atum.company_workspace_command_v11(current_setting('s.m')::uuid,'accept',current_setting('s.company')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'invitationId',(select invitation from atum_private.company_memberships
    where company=current_setting('s.company')::uuid and member=current_setting('s.m')::uuid)));
select ledger.topup(current_setting('s.e')::uuid,3000000,'deletion-fixture-buyer','deletion-fixture-buyer');
create temporary table s_hold on commit drop as
  select ledger.hold(current_setting('s.e')::uuid,1000000,'purchase','deletion-fixture-hold') r;
select ledger.settle_purchase((select (r->>'hold')::uuid from s_hold),current_setting('s.c')::uuid,
  'deletion-fixture-order','deletion-fixture-settle');
do $$ begin
  if to_regclass('atum_private.apple_transactions') is not null then
    insert into atum_private.apple_transactions(environment,transaction_id,owner,state)
      values('sandbox','45200001',current_setting('s.d')::uuid,'received');
  end if;
end $$;

-- ── Shape and privileges ──────────────────────────────────────────────────────────────
select ok(exists(select 1 from pg_constraint where conrelid='atum.principals'::regclass and conname='principals_state_check'
  and pg_get_constraintdef(oid) like '%deleting%deleted%' and convalidated), 'principal states gain deleting and deleted');
select ok((select bool_and(c.relrowsecurity) from pg_class c where c.oid=any(array[
  'atum_private.account_deletion_requests'::regclass,'atum_private.account_deletion_steps'::regclass,
  'atum_private.account_deletion_events'::regclass,'atum_private.account_deletion_reauth_nonces'::regclass])),
  'RLS is enabled on all four deletion tables');
select ok(not exists(select 1 from unnest(array['account_deletion_requests','account_deletion_steps','account_deletion_events',
    'account_deletion_reauth_nonces']) t, unnest(array['anon','authenticated','service_role','atum_drive_ingress','ledger_service']) r
  where has_table_privilege(r,'atum_private.'||t,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')),
  'no client role, service_role included, reads or writes the deletion tables');
select ok((select bool_and(has_function_privilege('service_role',f,'execute')
    and not has_function_privilege('anon',f,'execute') and not has_function_privilege('authenticated',f,'execute')
    and not has_function_privilege('atum_drive_ingress',f,'execute')
    and not has_function_privilege('ledger_service',f,'execute'))
  from unnest(array['atum.account_deletion_status(text,text,text,text)',
    'atum.account_deletion_request(text,text,text,text,text,text,boolean,jsonb,text)','atum.account_deletion_progress(uuid)',
    'atum.account_deletion_recover(text,text,text,text)','atum.account_deletion_confirm_lock(uuid,text)']) f),
  'only service_role calls the route RPCs');
select ok(not has_function_privilege('service_role','atum_private.account_deletion_operator_queue()','execute'),
  'only the trusted operator can read the queue');
select ok((select bool_and(prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}') from pg_proc
  where pronamespace in ('atum'::regnamespace,'atum_private'::regnamespace) and proname in ('account_deletion_blockers','account_deletion_protons','account_deletion_principal',
      'account_deletion_principal_guard','account_deletion_company_admission_guard',
      'account_deletion_company_owner_guard','account_deletion_status','account_deletion_request',
      'account_deletion_recover','account_deletion_confirm_lock','account_deletion_progress',
      'account_deletion_operator_queue')),
  'every D1 deletion authority is security definer with a pinned search_path');

-- ── The state guard ───────────────────────────────────────────────────────────────────
select is(pg_temp.err($$update atum.principals set state='deleting' where id=current_setting('s.e')::uuid$$),
  'account_deletion_state_denied','a direct update cannot fence a principal');
select is(pg_temp.err($$insert into atum.principals(kind,state) values('human','deleted')$$),
  'account_deletion_state_denied','no principal is born deleting or deleted');

-- ── Status ────────────────────────────────────────────────────────────────────────────
create temporary table s_status on commit drop as select pg_temp.issue('01JZZZZZZZZZZZZZZZZZZZZZZA',pg_temp.nonce('a1')) r;
select is((select r->>'state' from s_status),'none','A can delete');
select is((select r->'blockers' from s_status),'[]'::jsonb,'A has no blocker');
select is((select r->'protons' from s_status),'{"availableMicroProtons": 5000000, "refundEligible": true}'::jsonb,
  'the disclosure states the Protons and that paid ones may be refunded first');
select ok((select (r->>'reauthNonceExpiresAt')::bigint between atum_private.account_deletion_ms(clock_timestamp()+interval '9 minutes')
  and atum_private.account_deletion_ms(clock_timestamp()+interval '10 minutes') from s_status),'the nonce lives ten minutes');
select is((select count(*)::int from atum_private.account_deletion_reauth_nonces where nonce_hash=pg_temp.h(pg_temp.nonce('a1'))
  and principal=current_setting('s.a')::uuid and subject='01JZZZZZZZZZZZZZZZZZZZZZZA' and consumed_at is null),1,'only the nonce hash is stored, bound to A');
select is((pg_temp.issue('DELB',pg_temp.nonce('b1')))->'blockers','["company_owner_with_members"]','a company owner with members is blocked');
select is((pg_temp.issue('DELB',pg_temp.nonce('b1x')))->>'state','blocked','and the status says so');
select is((pg_temp.issue('DELC',pg_temp.nonce('c1')))->'blockers','["seller_payout_pending"]','OPEN-5: a seller with earnings is blocked');
select is((pg_temp.issue('DELD',pg_temp.nonce('d1')))->'blockers',
  case when to_regclass('atum_private.apple_transactions') is null then '[]'::jsonb
    else '["purchase_reconciliation_pending"]'::jsonb end,
  'an unreconciled Apple purchase blocks where Apple purchase authority is installed');
insert into atum_private.matrix_proton_topup_orders(owner,idempotency_key,pack_id,amount_vnd,
  paid_micro_protons,bonus_micro_protons,checkout_origin)
  select current_setting('s.d')::uuid,gen_random_uuid(),id,amount_vnd,
  paid_micro_protons,bonus_micro_protons,'https://deletion.test'
from atum_private.matrix_proton_topup_packs where id='protons-100k';
select is((pg_temp.issue('DELD',pg_temp.nonce('d2')))->'blockers','["purchase_reconciliation_pending"]',
  'an open PayOS order blocks in both schema histories');
select is(pg_temp.err($$select pg_temp.issue('NOBODY',pg_temp.nonce('x'))$$),'matrix_denied','an unknown identity gets nothing');
select is(pg_temp.err($$select atum.account_deletion_status(current_setting('s.issuer'),'01JZZZZZZZZZZZZZZZZZZZZZZA','DELCLIENT00000000000000000','not-a-hash')$$),'matrix_invalid',
  'a malformed nonce hash is invalid');
select pg_temp.issue('01JZZZZZZZZZZZZZZZZZZZZZZA',pg_temp.nonce('a-extra-'||g)) from generate_series(1,6) g;
select is((select count(*)::int from atum_private.account_deletion_reauth_nonces where principal=current_setting('s.a')::uuid
  and consumed_at is null),5,'at most five open nonces per principal');
select pg_temp.issue('01JZZZZZZZZZZZZZZZZZZZZZZA',pg_temp.nonce('a1'));

-- ── Reauthentication refusals: none consumes the nonce ────────────────────────────────
select is(pg_temp.req('01JZZZZZZZZZZZZZZZZZZZZZZA','k1',repeat('1',64),pg_temp.reauth('01JZZZZZZZZZZZZZZZZZZZZZZA',pg_temp.nonce('a1'),p_sig=>'unavailable'))->>'outcome',
  'deletion_unavailable','JWKS unavailable changes nothing');
select is(pg_temp.req('01JZZZZZZZZZZZZZZZZZZZZZZA','k1',repeat('1',64),pg_temp.reauth('01JZZZZZZZZZZZZZZZZZZZZZZA',pg_temp.nonce('a1'),p_sig=>'invalid'))->>'outcome',
  'reauth_required','a bad signature needs reauthentication');
select is(pg_temp.req('01JZZZZZZZZZZZZZZZZZZZZZZA','k1',repeat('1',64),'{"signature":"valid","claims":null}')->>'outcome',
  'reauth_required','no ID token needs reauthentication');
select is(pg_temp.req('01JZZZZZZZZZZZZZZZZZZZZZZA','k1',repeat('1',64),pg_temp.reauth('DELE',pg_temp.nonce('a1')))->>'outcome',
  'reauth_subject_mismatch','another subject is a 403');
select is(pg_temp.req('01JZZZZZZZZZZZZZZZZZZZZZZA','k1',repeat('1',64),pg_temp.reauth('01JZZZZZZZZZZZZZZZZZZZZZZA',pg_temp.nonce('a1'),p_aud=>'"MATRIXCLIENT00000000000000"'))->>'outcome',
  'reauth_required','a Matrix client ID token fails the aud check');
select is(pg_temp.req('01JZZZZZZZZZZZZZZZZZZZZZZA','k1',repeat('1',64),pg_temp.reauth('01JZZZZZZZZZZZZZZZZZZZZZZA',pg_temp.nonce('a1'),p_aud=>'["DELCLIENT00000000000000000","X"]'))->>'outcome',
  'reauth_required','an audience naming another client fails');
select is(pg_temp.req('01JZZZZZZZZZZZZZZZZZZZZZZA','k1',repeat('1',64),pg_temp.reauth('01JZZZZZZZZZZZZZZZZZZZZZZA',pg_temp.nonce('a1'),-301))->>'outcome',
  'reauth_required','a sign-in older than 300 seconds is stale');
select is(pg_temp.req('01JZZZZZZZZZZZZZZZZZZZZZZA','k1',repeat('1',64),pg_temp.reauth('01JZZZZZZZZZZZZZZZZZZZZZZA',pg_temp.nonce('a1'),30))->>'outcome',
  'reauth_required','a sign-in from the future is refused');
select is(pg_temp.req('01JZZZZZZZZZZZZZZZZZZZZZZA','k1',repeat('1',64),pg_temp.reauth('01JZZZZZZZZZZZZZZZZZZZZZZA',pg_temp.nonce('a1'),-10,0))->>'outcome',
  'reauth_required','an expired ID token is refused');
select is(pg_temp.req('01JZZZZZZZZZZZZZZZZZZZZZZA','k1',repeat('1',64),pg_temp.reauth('01JZZZZZZZZZZZZZZZZZZZZZZA',pg_temp.nonce('never-issued')))->>'outcome',
  'reauth_required','a nonce never issued is refused');
select pg_temp.issue('DELE',pg_temp.nonce('e1'));
select is(pg_temp.req('01JZZZZZZZZZZZZZZZZZZZZZZA','k1',repeat('1',64),pg_temp.reauth('01JZZZZZZZZZZZZZZZZZZZZZZA',pg_temp.nonce('e1')))->>'outcome',
  'reauth_required','a nonce issued to another principal is refused');
select pg_temp.issue('01JZZZZZZZZZZZZZZZZZZZZZZA',pg_temp.nonce('a-old'));
update atum_private.account_deletion_reauth_nonces set expires_at=clock_timestamp()-interval '1 second'
  where nonce_hash=pg_temp.h(pg_temp.nonce('a-old'));
select is(pg_temp.req('01JZZZZZZZZZZZZZZZZZZZZZZA','k1',repeat('1',64),pg_temp.reauth('01JZZZZZZZZZZZZZZZZZZZZZZA',pg_temp.nonce('a-old')))->>'outcome',
  'reauth_required','an expired nonce is refused');
select is(pg_temp.req('01JZZZZZZZZZZZZZZZZZZZZZZA','k1',repeat('1',64),
  pg_temp.reauth('01JZZZZZZZZZZZZZZZZZZZZZZA',pg_temp.nonce('a1')) #- '{claims,aud}')->>'outcome',
  'reauth_required','a signed token without an audience does not pass SQL null checks');
select is(pg_temp.req('01JZZZZZZZZZZZZZZZZZZZZZZA','k1',repeat('1',64),
  pg_temp.reauth('01JZZZZZZZZZZZZZZZZZZZZZZA',pg_temp.nonce('a1'),-60))->>'outcome',
  'reauth_required','a sign-in before nonce issuance is refused within the five-minute window');
select atum.account_deletion_status(current_setting('s.issuer'),'DELE','OTHERCLIENT',pg_temp.h(pg_temp.nonce('wrong-client')));
select is(pg_temp.req('DELE','e1',repeat('1',64),pg_temp.reauth('DELE',pg_temp.nonce('wrong-client')))->>'outcome',
  'reauth_required','a nonce issued to another domain client cannot be used');
select is((select consumed_at from atum_private.account_deletion_reauth_nonces where nonce_hash=pg_temp.h(pg_temp.nonce('a1'))),
  null,'no refusal so far consumed the nonce');
select is((select count(*)::int from atum_private.account_deletion_requests),0,'and nothing was fenced');
select is(pg_temp.err($$select pg_temp.req('01JZZZZZZZZZZZZZZZZZZZZZZA','bad key!',repeat('1',64),pg_temp.reauth('01JZZZZZZZZZZZZZZZZZZZZZZA',pg_temp.nonce('a1')))$$),
  'matrix_invalid','a malformed idempotency key is invalid');

-- ── Blocked: the nonce is consumed, and the same ID token never works again ───────────
select is(pg_temp.req('DELB','kb',repeat('2',64),pg_temp.reauth('DELB',pg_temp.nonce('b1')))->'blockers',
  '["company_owner_with_members"]','a blocked request names its blocker');
select is(pg_temp.req('DELB','kb',repeat('2',64),pg_temp.reauth('DELB',pg_temp.nonce('b1')))->>'outcome',
  'reauth_required','its consumed nonce answers reauth_required, even with the same key');
select is((select state from atum.principals where id=current_setting('s.b')::uuid),'active','a blocked person stays active');

-- ── The fence ─────────────────────────────────────────────────────────────────────────
create temporary table s_accepted on commit drop as
  select pg_temp.req('01JZZZZZZZZZZZZZZZZZZZZZZA','k1',repeat('1',64),pg_temp.reauth('01JZZZZZZZZZZZZZZZZZZZZZZA',pg_temp.nonce('a1')),repeat('b',64)) r;
select is((select r->>'outcome' from s_accepted),'accepted','a fresh reauthentication is accepted');
select set_config('s.request',(select r->>'requestId' from s_accepted),true);
select is((select state from atum.principals where id=current_setting('s.a')::uuid),'deleting','A is fenced');
select ok((select (r->>'completesBy')::bigint <= atum_private.account_deletion_ms(clock_timestamp()+interval '30 days') from s_accepted),
  'completesBy is at most 30 days away');
select is((select array_agg(system order by ordinal) from atum_private.account_deletion_steps where request=current_setting('s.request')::uuid),
  array['turns_and_cloud','apps_and_agents','drive','knowledge','storage','commerce','apple_and_google','matrix','telemetry','principal'],
  'the ten steps, in the contract order');
select is((select count(*)::int from atum_private.account_deletion_steps where request=current_setting('s.request')::uuid and state='pending'),
  10,'every step starts pending');
select is((select state from atum_private.account_deletion_requests where id=current_setting('s.request')::uuid),'fenced',
  'the request starts fenced');
select ok((select consumed_at is not null from atum_private.account_deletion_reauth_nonces where nonce_hash=pg_temp.h(pg_temp.nonce('a1'))),
  'the accepted request consumed its nonce');
select ok((select n.consumed_at<=r.requested_at from atum_private.account_deletion_reauth_nonces n,
    atum_private.account_deletion_requests r where n.nonce_hash=pg_temp.h(pg_temp.nonce('a1')) and r.id=current_setting('s.request')::uuid),
  'the facts were checked (and the nonce consumed) no later than the fence''s acceptance time');
select is((select state from atum.matrix_executors where id='45200000-0000-4000-8000-0000000000e1'),'revoking',
  'fencing withdraws the executors');
select is(pg_temp.err($$select atum.matrix_resolve_principal(current_setting('s.issuer'),'01JZZZZZZZZZZZZZZZZZZZZZZA')$$),'matrix_denied',
  'every domain route''s resolver refuses the fenced principal');
select is(pg_temp.err($$select atum.matrix_resolve_principal_named(current_setting('s.issuer'),'01JZZZZZZZZZZZZZZZZZZZZZZA','Del Alpha')$$),'matrix_denied',
  'the named resolver refuses it too');
select is(atum.matrix_identity_handle(current_setting('s.issuer'),'01JZZZZZZZZZZZZZZZZZZZZZZA'),null,'the fast identity read returns nothing');
select is(pg_temp.err($$update atum.principals set state='active' where id=current_setting('s.a')::uuid$$),
  'account_deletion_state_denied','a fenced principal cannot be restored');

select is(atum.drive_ingress_subject_check(current_setting('s.issuer'),'01JZZZZZZZZZZZZZZZZZZZZZZA')->>'state',
  'deleting','Drive bearer admission sees the deleting principal even with an active Drive mapping');
select is(pg_temp.err($$select atum.drive_mapping_provision_begin(current_setting('s.issuer'),
  '01JZZZZZZZZZZZZZZZZZZZZZZA')$$),'matrix_denied','Drive cannot start provisioning for the fenced subject');
select ok((select revoked_at is not null from atum_private.drive_mount_tokens where digest=repeat('d',64)),
  'the principal transition revokes issued Drive mount tokens');
select is(atum.drive_mount_token_verify(repeat('d',64)),null,'a revoked Drive mount token cannot authorize ingress');
select is((select state from atum.principals where id=current_setting('s.e')::uuid),'active',
  'another principal is unaffected by the fence');
select is((select state from atum_private.account_deletion_operator_queue() where request=current_setting('s.request')::uuid),
  'fenced','the trusted queue can see the accepted request');
select ok((select not mas_lock_confirmed and requested_at < completes_by and (steps->>'principal')='pending'
  from atum_private.account_deletion_operator_queue() where request=current_setting('s.request')::uuid),
  'the queue has the request age, unconfirmed lock and pending steps');

-- ── Replays and conflicts (section 3.3) ───────────────────────────────────────────────
create temporary table s_replay on commit drop as
  select pg_temp.req('01JZZZZZZZZZZZZZZZZZZZZZZA','k1',repeat('1',64),'{"signature":"unavailable"}',repeat('c',64)) r;
select is((select r->>'outcome' from s_replay),'replayed','the same key and body replay, without the reauthentication');
select is((select r->>'requestId' from s_replay),current_setting('s.request'),'with the same requestId');
select is((select r->>'completesBy' from s_replay),(select r->>'completesBy' from s_accepted),'and the same completesBy');
select is((select status_token_hash from atum_private.account_deletion_requests where id=current_setting('s.request')::uuid),
  repeat('c',64),'a replay replaces the status-token hash');
select is(pg_temp.req('01JZZZZZZZZZZZZZZZZZZZZZZA','k1',repeat('9',64),'{"signature":"valid","claims":null}')->>'outcome','request_conflict',
  'the same key with another body conflicts');
select is(pg_temp.req('01JZZZZZZZZZZZZZZZZZZZZZZA','k2',repeat('1',64),'{"signature":"valid","claims":null}'),
  jsonb_build_object('outcome','already_requested','requestId',current_setting('s.request')),
  'a new key names the caller''s own request');
select is((pg_temp.issue('01JZZZZZZZZZZZZZZZZZZZZZZA',pg_temp.nonce('a2')))->>'state','in_progress','the deleting person''s status reads in_progress');

-- ── Progress (public read) ────────────────────────────────────────────────────────────
select is((select atum.account_deletion_progress(current_setting('s.request')::uuid)->>'tokenHash'),repeat('c',64),
  'progress returns the stored hash for the Shell to compare');
select is((select jsonb_array_length(atum.account_deletion_progress(current_setting('s.request')::uuid)->'steps')),10,
  'progress lists ten steps');
select is(atum.account_deletion_progress(gen_random_uuid()),null,'an unknown request reads as nothing');

-- Signed-out recovery has no identity override and needs both original proofs.
select is(atum.account_deletion_recover(repeat('0',64),'k1',repeat('1',64),repeat('a',64)),null,
  'a different bearer cannot recover the receipt');
select is(atum.account_deletion_recover(pg_temp.h('bearer-01JZZZZZZZZZZZZZZZZZZZZZZA'),'k1',repeat('9',64),repeat('a',64)),null,
  'the original bearer without the same request body cannot recover the receipt');
select ok(atum.account_deletion_confirm_lock(current_setting('s.request')::uuid,repeat('b',64)),
  'confirming the MAS lock advances the request');
select ok(atum.account_deletion_confirm_lock(current_setting('s.request')::uuid,repeat('b',64)),
  'retrying the lock confirmation is idempotent');
select is((select count(*)::int from atum_private.account_deletion_events where request=current_setting('s.request')::uuid
  and event='mas_lock_confirmed'),1,'MAS lock confirmation has exactly one audit event');
select is(atum.account_deletion_recover(pg_temp.h('bearer-01JZZZZZZZZZZZZZZZZZZZZZZA'),'k1',repeat('1',64),repeat('a',64))->>'requestId',
  current_setting('s.request'),'the original bearer and body recover only their receipt');

select * from finish();
rollback;
