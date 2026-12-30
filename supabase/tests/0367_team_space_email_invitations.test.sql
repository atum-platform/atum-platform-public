-- 0367: verified-email invitation ledger, admission and private unsent outbox.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
create role team_space_0367_public_probe nologin;

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error'; exception when others then return sqlstate||'/'||sqlerrm||'/'; end $$;

select set_config('s.issuer','https://email-invite.test/'||gen_random_uuid(),true);
select set_config('s.owner',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J00000000000000000000001')->>'principal',true);
select set_config('s.joiner',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J00000000000000000000002')->>'principal',true);
select set_config('s.existing',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J00000000000000000000003')->>'principal',true);
select set_config('s.outsider',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J00000000000000000000004')->>'principal',true);
insert into atum_private.aliases(handle,state,principal,generation,policy_version) values
  ('email_existing','assigned',current_setting('s.existing')::uuid,1,1);
select atum.matrix_human_user_record(current_setting('s.joiner')::uuid,current_setting('s.issuer'),
  '01J00000000000000000000002','@user-00000000000000000000000000000002:atumplatform.com');
select atum.matrix_human_user_record(current_setting('s.existing')::uuid,current_setting('s.issuer'),
  '01J00000000000000000000003','@user-00000000000000000000000000000003:atumplatform.com');
insert into atum_private.company_creation_allowlist(principal,note)
  values(current_setting('s.owner')::uuid,'0367 pgTAP');
select set_config('s.company',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Email Team'))#>>'{company,id}'),true);

select has_function('atum','company_email_invitation_authorize',array['uuid','uuid'],'authority preflight exists');
select has_function('atum','company_email_invitation_create',
  array['uuid','uuid','uuid','bytea','integer','text','uuid','text','bytea','bytea','text'],'create RPC exists');
select has_function('atum','company_email_invitation_claim',array['uuid','text','uuid','jsonb'],'claim RPC exists');
with expected(signature,service_execute) as (values
  ('atum.company_email_invitation_authorize(uuid,uuid)',true),
  ('atum.company_email_invitation_create(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text)',true),
  ('atum.company_email_invitation_claim(uuid,text,uuid,jsonb)',true),
  ('atum.company_invite_link_command(uuid,text,uuid,uuid,uuid,jsonb,text)',true),
  ('atum.company_invite_link_command_pre_0367(uuid,text,uuid,uuid,uuid,jsonb,text)',false),
  ('atum_private.company_invite_link_admit(uuid,uuid,text,boolean)',false)
), roles(role_name,role_label) as (values
  ('anon','anon'),('authenticated','authenticated'),('team_space_0367_public_probe','PUBLIC'),('service_role','service_role'))
select is(has_function_privilege(role_name,signature,'EXECUTE'),
  case when role_name='service_role' then service_execute else false end,
  signature||' EXECUTE for '||role_label) from expected cross join roles;
select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'atum_private.company_email_invitation_requests'::regclass,
  'atum_private.company_email_claim_requests'::regclass,
  'atum_private.company_email_invitation_outbox'::regclass)), 'all email-invitation tables have RLS');
select ok(not exists(select 1 from unnest(array[
  'atum_private.company_email_invitation_requests','atum_private.company_email_claim_requests',
  'atum_private.company_email_invitation_outbox']) t cross join unnest(array['public','anon','authenticated','service_role']) r
  where has_table_privilege(r,t,'SELECT') or has_table_privilege(r,t,'INSERT')),
  'no client or service role reads private email data');

select is(atum.company_email_invitation_authorize(current_setting('s.owner')::uuid,
  current_setting('s.company')::uuid),true,'active owner authorizes before MAS lookup');
select is(pg_temp.err(format('select atum.company_email_invitation_authorize(%L,%L)',
  current_setting('s.outsider'),current_setting('s.company'))),'P0001/matrix_denied/',
  'non-member cannot authorize an email lookup');

-- A verified existing account goes through normal invitation-create, but the
-- email response has no target identity/profile and no outbox row.
select set_config('s.existing_req',gen_random_uuid()::text,true);
select set_config('s.existing_result',atum.company_email_invitation_create(
  current_setting('s.owner')::uuid,current_setting('s.company')::uuid,current_setting('s.existing_req')::uuid,
  decode(repeat('11',32),'hex'),1,'@user-00000000000000000000000000000003:atumplatform.com',
  gen_random_uuid(),repeat('1',64),decode(repeat('aa',64),'hex'),decode(repeat('bb',64),'hex'),'en')::text,true);
select is(current_setting('s.existing_result')::jsonb-'replayed',
  jsonb_build_object('schemaVersion',10,'invitationId',(current_setting('s.existing_result')::jsonb->>'invitationId')::uuid,
    'state','accepted','mailStatus','accepted','expiresAt',current_setting('s.existing_result')::jsonb->'expiresAt'),
  'existing-account response is generic and identity-free');
select ok(exists(select 1 from atum_private.company_memberships where company=current_setting('s.company')::uuid
  and member=current_setting('s.existing')::uuid and state='invited'),'existing account receives the normal invitation');
-- 0408: an existing account now queues a token-free notice (never an invite/token), so the
-- inviter-visible outcome and budget are identical for known and unknown addresses.
select is((select count(*) from atum_private.company_email_invitation_outbox o
  where o.created_at>=transaction_timestamp()
    and (to_jsonb(o)->>'kind'='invite' or o.token_ciphertext is not null))::bigint,0::bigint,
  'existing account never queues acquisition mail or a token');
select is((atum.company_email_invitation_create(
  current_setting('s.owner')::uuid,current_setting('s.company')::uuid,current_setting('s.existing_req')::uuid,
  decode(repeat('11',32),'hex'),1,'@user-00000000000000000000000000000003:atumplatform.com',
  gen_random_uuid(),repeat('2',64),decode(repeat('cc',64),'hex'),decode(repeat('dd',64),'hex'),'en')->>'replayed'),
  'true','exact existing-account request replays without another invite');

-- Authoritative absence creates one encrypted, email-bound, unsent invitation.
select set_config('s.pending_req',gen_random_uuid()::text,true);
select set_config('s.pending_link',gen_random_uuid()::text,true);
select set_config('s.pending_fp','22',true);
select set_config('s.pending_result',atum.company_email_invitation_create(
  current_setting('s.owner')::uuid,current_setting('s.company')::uuid,current_setting('s.pending_req')::uuid,
  decode(repeat(current_setting('s.pending_fp'),32),'hex'),1,null,current_setting('s.pending_link')::uuid,
  repeat('2',64),decode(repeat('ab',80),'hex'),decode(repeat('cd',80),'hex'),'vi')::text,true);
select ok((select binding_kind='email' and max_uses=1 and uses=0 and claimed_at is null
  from atum_private.company_invite_links where id=current_setting('s.pending_link')::uuid),
  'absent address creates a pending single-use email binding');
select ok((select state='queued' and recipient_ciphertext is not null and token_ciphertext is not null
  from atum_private.company_email_invitation_outbox where invitation=current_setting('s.pending_link')::uuid),
  'P1 stores only an encrypted private queued payload and sends nothing');
select ok(not exists(select 1 from atum_private.company_invitation_attempts
  where id=current_setting('s.pending_link')::uuid),'pending email never fabricates an invitation target');
select is((atum.company_email_invitation_create(
  current_setting('s.owner')::uuid,current_setting('s.company')::uuid,current_setting('s.pending_req')::uuid,
  decode(repeat(current_setting('s.pending_fp'),32),'hex'),1,null,gen_random_uuid(),repeat('3',64),
  decode(repeat('ef',80),'hex'),decode(repeat('01',80),'hex'),'vi')->>'invitationId'),
  current_setting('s.pending_link'),'create replay never enqueues a second delivery');
select is((select count(*) from atum_private.company_email_invitation_outbox
  where invitation=current_setting('s.pending_link')::uuid)::bigint,1::bigint,'replay has one outbox row');

select is(pg_temp.err(format('select atum.company_invite_link_command(%L,%L,null,null,null,%L,%L)',
  current_setting('s.joiner'),'preview','{}',repeat('2',64))),
  'PT409/email_invite_claim_required/','legacy preview refuses an email-bound token');
select is(pg_temp.err(format('select atum.company_invite_link_command(%L,%L,null,null,%L,%L,%L)',
  current_setting('s.joiner'),'redeem',gen_random_uuid(),jsonb_build_object('requestId',gen_random_uuid()),repeat('2',64))),
  'PT409/email_invite_claim_required/','legacy redeem cannot bypass verified-email claim');

-- Verified sign-in claims without a link click and settles exactly once.
select set_config('s.claim_req',gen_random_uuid()::text,true);
select set_config('s.claim_result',atum.company_email_invitation_claim(current_setting('s.joiner')::uuid,
  current_setting('s.issuer'),current_setting('s.claim_req')::uuid,
  jsonb_build_array(jsonb_build_object('fingerprint',E'\\x'||repeat(current_setting('s.pending_fp'),32),'keyVersion',1)))::text,true);
select is(current_setting('s.claim_result')::jsonb#>>'{outcomes,0,state}','claimed','verified sign-in claims without link input');
select ok((select claimed_by=current_setting('s.joiner')::uuid and claimed_at is not null and uses=1
  from atum_private.company_invite_links where id=current_setting('s.pending_link')::uuid),
  'claim permanently binds the principal and settles one use');
select ok(exists(select 1 from atum_private.company_memberships where company=current_setting('s.company')::uuid
  and member=current_setting('s.joiner')::uuid and state='active'),'claim activates company membership');
select ok((select state='cancelled' and recipient_ciphertext is null and token_ciphertext is null
  from atum_private.company_email_invitation_outbox where invitation=current_setting('s.pending_link')::uuid),
  'claim cancels unsent mail and purges its plaintext-recoverable ciphertext');
select ok((atum.company_email_invitation_claim(current_setting('s.joiner')::uuid,current_setting('s.issuer'),
  current_setting('s.claim_req')::uuid,
  jsonb_build_array(jsonb_build_object('fingerprint',E'\\x'||repeat(current_setting('s.pending_fp'),32),'keyVersion',1)))
  ->>'replayed')::boolean,'claim request replays');
select is((select admission_epoch::text from atum_private.company_memberships
  where company=current_setting('s.company')::uuid and member=current_setting('s.joiner')::uuid),'1',
  'claim replay does not admit twice');

-- Active and already-invited people also settle one email invitation; neither
-- path can leave a reusable email-bound bearer.
select set_config('s.active_link',gen_random_uuid()::text,true);
select atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  gen_random_uuid(),decode(repeat('55',32),'hex'),1,null,current_setting('s.active_link')::uuid,
  repeat('5',64),decode(repeat('11',64),'hex'),decode(repeat('12',64),'hex'),'en');
select set_config('s.active_epoch',(select admission_epoch::text from atum_private.company_memberships
  where company=current_setting('s.company')::uuid and member=current_setting('s.joiner')::uuid),true);
select is((atum.company_email_invitation_claim(current_setting('s.joiner')::uuid,current_setting('s.issuer'),gen_random_uuid(),
  jsonb_build_array(jsonb_build_object('fingerprint',E'\\x'||repeat('55',32),'keyVersion',1)))#>>'{outcomes,0,state}'),
  'claimed','an already-active member settles a fresh email invitation');
select ok((select claimed_by=current_setting('s.joiner')::uuid and uses=1 from atum_private.company_invite_links
  where id=current_setting('s.active_link')::uuid),'active-member settlement is single use');
select is((select admission_epoch::text from atum_private.company_memberships
  where company=current_setting('s.company')::uuid and member=current_setting('s.joiner')::uuid),current_setting('s.active_epoch'),
  'already-active settlement does not change role or admission epoch');

select set_config('s.invited_link',gen_random_uuid()::text,true);
select atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  gen_random_uuid(),decode(repeat('56',32),'hex'),1,null,current_setting('s.invited_link')::uuid,
  repeat('6',64),decode(repeat('13',64),'hex'),decode(repeat('14',64),'hex'),'en');
select is((atum.company_email_invitation_claim(current_setting('s.existing')::uuid,current_setting('s.issuer'),gen_random_uuid(),
  jsonb_build_array(jsonb_build_object('fingerprint',E'\\x'||repeat('56',32),'keyVersion',1)))#>>'{outcomes,0,state}'),
  'claimed','an already-invited member accepts and settles through email claim');
select ok(exists(select 1 from atum_private.company_memberships where company=current_setting('s.company')::uuid
  and member=current_setting('s.existing')::uuid and state='active' and role='member'),
  'invited-member claim preserves the member role and activates once');
select ok((select claimed_by=current_setting('s.existing')::uuid and uses=1 from atum_private.company_invite_links
  where id=current_setting('s.invited_link')::uuid),'invited-member settlement is single use');

-- One live email invitation per company/fingerprint; a second request reuses it
-- without another delivery. The target send window is global across companies.
select set_config('s.dup1',gen_random_uuid()::text,true);
select set_config('s.dup2',gen_random_uuid()::text,true);
select set_config('s.dup_link',gen_random_uuid()::text,true);
select atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  current_setting('s.dup1')::uuid,decode(repeat('33',32),'hex'),1,null,current_setting('s.dup_link')::uuid,
  repeat('3',64),decode(repeat('01',64),'hex'),decode(repeat('02',64),'hex'),'en');
select is((atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  current_setting('s.dup2')::uuid,decode(repeat('33',32),'hex'),1,null,gen_random_uuid(),repeat('4',64),
  decode(repeat('03',64),'hex'),decode(repeat('04',64),'hex'),'en')->>'invitationId'),current_setting('s.dup_link'),
  'one live company/fingerprint invitation is reused');
select is((select count(*) from atum_private.company_email_invitation_outbox
  where email_fingerprint=decode(repeat('33',32),'hex'))::bigint,1::bigint,'live reuse does not enqueue twice');

-- Three sends per target in 24 hours globally, at least one hour apart. Different
-- companies do not bypass it.
select set_config('s.target_fp','44',true);
do $$
declare n integer; c uuid;
begin
  for n in 1..3 loop
    c:=(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
      jsonb_build_object('requestId',gen_random_uuid(),'displayName','Target budget '||n))#>>'{company,id}')::uuid;
    perform atum.company_email_invitation_create(current_setting('s.owner')::uuid,c,gen_random_uuid(),
      decode(repeat(current_setting('s.target_fp'),32),'hex'),1,null,gen_random_uuid(),
      lpad(to_hex(100+n),64,'0'),decode(repeat('09',64),'hex'),decode(repeat('0a',64),'hex'),'en');
    update atum_private.company_email_invitation_outbox set created_at=clock_timestamp()-make_interval(hours=>4-n)
      where email_fingerprint=decode(repeat(current_setting('s.target_fp'),32),'hex') and created_at>clock_timestamp()-interval '1 minute';
    update atum_private.company_email_invitation_requests set created_at=clock_timestamp()-interval '2 hours'
      where actor=current_setting('s.owner')::uuid and created_at>clock_timestamp()-interval '1 minute';
  end loop;
  c:=(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
    jsonb_build_object('requestId',gen_random_uuid(),'displayName','Target budget refused'))#>>'{company,id}')::uuid;
  perform set_config('s.target_company4',c::text,true);
end $$;
select is((select count(*) from atum_private.company_email_invitation_outbox
  where email_fingerprint=decode(repeat(current_setting('s.target_fp'),32),'hex'))::bigint,3::bigint,
  'three globally spaced target deliveries fill the rolling day budget');
select is(pg_temp.err(format('select atum.company_email_invitation_create(%L,%L,%L,%L,1,null,%L,%L,%L,%L,%L)',
  current_setting('s.owner'),current_setting('s.target_company4'),gen_random_uuid(),
  decode(repeat(current_setting('s.target_fp'),32),'hex'),gen_random_uuid(),repeat('d',64),
  decode(repeat('0b',64),'hex'),decode(repeat('0c',64),'hex'),'en')),
  'PT429/email_invite_limited/','a fourth target delivery in 24 hours is refused across companies');

-- Move accepted requests outside the hourly window while retaining the rolling
-- day, then prove the 20/day inviter ceiling with distinct targets.
update atum_private.company_email_invitation_requests set created_at=clock_timestamp()-interval '2 hours';
do $$
declare n integer:=0; c uuid:=current_setting('s.company')::uuid;
begin
  while (select count(*) from atum_private.company_email_invitation_requests
    where actor=current_setting('s.owner')::uuid)<20 loop
    n:=n+1;
    perform atum.company_email_invitation_create(current_setting('s.owner')::uuid,c,gen_random_uuid(),
      decode(lpad(to_hex(64+n),2,'0')||repeat('00',31),'hex'),1,null,gen_random_uuid(),
      lpad(to_hex(64+n),64,'0'),decode(repeat('05',64),'hex'),decode(repeat('06',64),'hex'),'en');
    update atum_private.company_email_invitation_requests set created_at=clock_timestamp()-interval '2 hours'
      where actor=current_setting('s.owner')::uuid and created_at>clock_timestamp()-interval '1 minute';
  end loop;
end $$;
select is((select count(*) from atum_private.company_email_invitation_requests
  where actor=current_setting('s.owner')::uuid)::bigint,20::bigint,'twenty accepted submissions fill the inviter day budget');
select is(pg_temp.err(format('select atum.company_email_invitation_create(%L,%L,%L,%L,1,null,%L,%L,%L,%L,%L)',
  current_setting('s.owner'),current_setting('s.company'),gen_random_uuid(),decode(repeat('fe',32),'hex'),gen_random_uuid(),
  repeat('f',64),decode(repeat('07',64),'hex'),decode(repeat('08',64),'hex'),'en')),
  'PT429/email_invite_limited/','the twenty-first daily submission is refused atomically');

select * from finish();
rollback;
