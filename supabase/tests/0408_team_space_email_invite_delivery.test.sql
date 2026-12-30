-- 0408: email-invitation delivery state machine, mail status read and landing lookup.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
create role team_space_0408_public_probe nologin;

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error'; exception when others then return sqlstate||'/'||sqlerrm||'/'; end $$;

select set_config('s.issuer','https://email-delivery.test/'||gen_random_uuid(),true);
select set_config('s.owner',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J00000000000000000000001')->>'principal',true);
select set_config('s.existing',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J00000000000000000000003')->>'principal',true);
select set_config('s.outsider',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J00000000000000000000004')->>'principal',true);
insert into atum_private.aliases(handle,state,principal,generation,policy_version) values
  ('delivery_existing','assigned',current_setting('s.existing')::uuid,1,1);
select atum.matrix_human_user_record(current_setting('s.existing')::uuid,current_setting('s.issuer'),
  '01J00000000000000000000003','@user-00000000000000000000000000000003:atumplatform.com');
insert into atum_private.company_creation_allowlist(principal,note)
  values(current_setting('s.owner')::uuid,'0408 pgTAP');
select set_config('s.company',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Delivery Team'))#>>'{company,id}'),true);

-- Authority surface.
with expected(signature) as (values
  ('atum.company_email_invitation_deliver_claim(uuid,integer)'),
  ('atum.company_email_invitation_deliver_begin(uuid,uuid)'),
  ('atum.company_email_invitation_deliver_finish(uuid,uuid,jsonb)'),
  ('atum.company_email_invitation_status(uuid,uuid,uuid)'),
  ('atum.company_invite_link_landing(text)'),
  ('atum.company_email_invitation_create(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text)')
), roles(role_name) as (values ('anon'),('authenticated'),('team_space_0408_public_probe'),('service_role'))
select is(has_function_privilege(role_name,signature,'EXECUTE'),role_name='service_role',
  signature||' EXECUTE for '||role_name) from expected cross join roles;
select ok(not exists(select 1 from unnest(array[
  'atum.company_email_invitation_create_pre_0408(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text)',
  'atum_private.company_email_outbox_fail(uuid,text)','atum_private.company_email_outbox_cancel(uuid)',
  'atum_private.company_email_outbox_live(text,uuid,uuid)','atum_private.company_email_target_budget(bytea,integer)',
  'atum_private.company_email_invite_reconcile(integer)',
  'atum_private.company_email_invitation_known_repeat(uuid,uuid,uuid,bytea,integer,text,text,bytea)']) f
  cross join unnest(array['public','anon','authenticated','service_role']) r
  where has_function_privilege(r,f,'EXECUTE')),'internal helpers and the predecessor body are unreachable');

-- Pending (unknown address): invite row with token. Existing account: token-free notice.
select set_config('s.pend_link',gen_random_uuid()::text,true);
select set_config('s.pend_digest',repeat('a',64),true);
select atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  gen_random_uuid(),decode(repeat('21',32),'hex'),1,null,current_setting('s.pend_link')::uuid,
  current_setting('s.pend_digest'),decode(repeat('ab',40),'hex'),decode(repeat('cd',40),'hex'),'vi');
select set_config('s.exist_result',atum.company_email_invitation_create(current_setting('s.owner')::uuid,
  current_setting('s.company')::uuid,gen_random_uuid(),decode(repeat('22',32),'hex'),1,
  '@user-00000000000000000000000000000003:atumplatform.com',gen_random_uuid(),repeat('b',64),
  decode(repeat('ef',40),'hex'),decode(repeat('01',40),'hex'),'en')::text,true);
select set_config('s.exist_inv',current_setting('s.exist_result')::jsonb->>'invitationId',true);

select ok((select kind='invite' and state='queued' and token_ciphertext is not null and directory_invitation is null
  from atum_private.company_email_invitation_outbox where invitation=current_setting('s.pend_link')::uuid),
  'unknown address queues an invite row with a sealed token');
select ok((select kind='notice' and state='queued' and token_ciphertext is null and invitation is null
    and recipient_ciphertext is not null
  from atum_private.company_email_invitation_outbox where directory_invitation=current_setting('s.exist_inv')::uuid),
  'existing account queues a token-free notice row (same observable shape)');
select set_config('s.company2',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Second Team'))#>>'{company,id}'),true);
select is(pg_temp.err(format('select atum.company_email_invitation_create(%L,%L,%L,%L,1,%L,%L,%L,%L,%L,%L)',
  current_setting('s.owner'),current_setting('s.company2'),gen_random_uuid(),decode(repeat('22',32),'hex'),
  '@user-00000000000000000000000000000003:atumplatform.com',gen_random_uuid(),repeat('c',64),
  decode(repeat('02',40),'hex'),decode(repeat('03',40),'hex'),'en')),
  'PT429/email_invite_limited/','a second notice inside the hour is refused like an unknown address would be');

-- Claim: validates, leases, returns sealed material; nothing else is returned.
select throws_ok($$select atum.company_email_invitation_deliver_claim(gen_random_uuid(),0)$$,'P0001',
  'matrix_invalid','claim limit is bounded');
select set_config('s.worker',gen_random_uuid()::text,true);
select set_config('s.claim',atum.company_email_invitation_deliver_claim(current_setting('s.worker')::uuid,10)::text,true);
select is(jsonb_array_length(current_setting('s.claim')::jsonb->'items'),2,'both queued rows are leased');
select ok((select bool_and(i->>'companyName'='Delivery Team' and left(i->>'recipientCiphertext',2)=E'\\x')
  from jsonb_array_elements(current_setting('s.claim')::jsonb->'items') i),'claim carries company name and sealed recipient');
select is((select count(*) from jsonb_array_elements(current_setting('s.claim')::jsonb->'items') i
  where i->>'kind'='notice' and i->'tokenCiphertext'='null'::jsonb)::bigint,1::bigint,'notice has no token material');
select is(jsonb_array_length(atum.company_email_invitation_deliver_claim(gen_random_uuid(),10)->'items'),0,
  'leased rows are not claimed by a second worker');

-- begin is the idempotency fence: exactly once, only for the lease holder.
select set_config('s.out_pend',(select id::text from atum_private.company_email_invitation_outbox
  where invitation=current_setting('s.pend_link')::uuid),true);
select is(atum.company_email_invitation_deliver_begin(gen_random_uuid(),current_setting('s.out_pend')::uuid),false,
  'a foreign worker cannot begin');
select is(atum.company_email_invitation_deliver_begin(current_setting('s.worker')::uuid,current_setting('s.out_pend')::uuid),
  true,'the lease holder begins once');
select is(atum.company_email_invitation_deliver_begin(current_setting('s.worker')::uuid,current_setting('s.out_pend')::uuid),
  false,'a second begin is refused (no repeat send for the same attempt)');
select is(pg_temp.err(format('select atum.company_email_invitation_deliver_finish(%L,%L,%L)',
  gen_random_uuid(),current_setting('s.out_pend'),'{"result":"sent","messageId":"abc"}')),
  'PT409/delivery_lease_lost/','a foreign worker cannot finish');
select is(pg_temp.err(format('select atum.company_email_invitation_deliver_finish(%L,%L,%L)',
  current_setting('s.worker'),current_setting('s.out_pend'),'{"result":"sent","messageId":"bad id"}')),
  'P0001/matrix_invalid/','a malformed provider id is refused');

-- Status before the outcome is known.
select is(atum.company_email_invitation_status(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  current_setting('s.pend_link')::uuid)->>'mailStatus','queued','status reads queued while in flight');

select is(atum.company_email_invitation_deliver_finish(current_setting('s.worker')::uuid,current_setting('s.out_pend')::uuid,
  '{"result":"sent","messageId":"0000010a-test-message"}')->>'state','sent','sent outcome recorded');
select ok((select state='sent' and sent_at is not null and recipient_ciphertext is null and token_ciphertext is null
    and lease_owner is null and provider_message_id='0000010a-test-message'
  from atum_private.company_email_invitation_outbox where id=current_setting('s.out_pend')::uuid),
  'sent purges the sealed recipient and token');
select is(atum.company_email_invitation_status(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  current_setting('s.pend_link')::uuid)->>'mailStatus','sent','status reads sent');
select ok(not (atum.company_email_invitation_status(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  current_setting('s.pend_link')::uuid)::text ~* '(token|email|fingerprint|ciphertext|@)'),
  'status projects no address, token or fingerprint');

-- Authorization: uniform denial.
select is(pg_temp.err(format('select atum.company_email_invitation_status(%L,%L,%L)',
  current_setting('s.outsider'),current_setting('s.company'),current_setting('s.pend_link'))),
  'P0001/matrix_denied/','a non-member cannot read status');
select is(pg_temp.err(format('select atum.company_email_invitation_status(%L,%L,%L)',
  current_setting('s.owner'),current_setting('s.company'),gen_random_uuid())),
  'P0001/matrix_denied/','an unknown id is indistinguishable from a denied one');

-- Retry then exhaustion; a definite provider refusal is terminal and frees the slot.
select set_config('s.out_notice',(select id::text from atum_private.company_email_invitation_outbox
  where directory_invitation=current_setting('s.exist_inv')::uuid),true);
select atum.company_email_invitation_deliver_begin(current_setting('s.worker')::uuid,current_setting('s.out_notice')::uuid);
select is(atum.company_email_invitation_deliver_finish(current_setting('s.worker')::uuid,current_setting('s.out_notice')::uuid,
  '{"result":"retry"}')->>'state','queued','a definite transient failure stays queued');
select ok((select attempt_started_at is null and lease_owner is null and due_at>clock_timestamp()
  from atum_private.company_email_invitation_outbox where id=current_setting('s.out_notice')::uuid),
  'retry clears the attempt marker and backs off');
select is(jsonb_array_length(atum.company_email_invitation_deliver_claim(current_setting('s.worker')::uuid,10)->'items'),0,
  'a backed-off row is not claimed early');
update atum_private.company_email_invitation_outbox set due_at=clock_timestamp()-interval '1 second'
  where id=current_setting('s.out_notice')::uuid;
select is(jsonb_array_length(atum.company_email_invitation_deliver_claim(current_setting('s.worker')::uuid,10)->'items'),1,
  'it is claimed again once due');
update atum_private.company_email_invitation_outbox set attempts=5 where id=current_setting('s.out_notice')::uuid;
select atum.company_email_invitation_deliver_begin(current_setting('s.worker')::uuid,current_setting('s.out_notice')::uuid);
select is(atum.company_email_invitation_deliver_finish(current_setting('s.worker')::uuid,current_setting('s.out_notice')::uuid,
  '{"result":"retry"}')->>'state','failed','the retry budget is finite');
select is(atum.company_email_invitation_status(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  current_setting('s.exist_inv')::uuid)->>'failure','exhausted','exhaustion is readable');

-- Unknown outcome is never resent: a lease that expires after begin becomes failed.
select set_config('s.unk_link',gen_random_uuid()::text,true);
select atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  gen_random_uuid(),decode(repeat('23',32),'hex'),1,null,current_setting('s.unk_link')::uuid,repeat('d',64),
  decode(repeat('ab',40),'hex'),decode(repeat('cd',40),'hex'),'en');
select set_config('s.out_unk',(select id::text from atum_private.company_email_invitation_outbox
  where invitation=current_setting('s.unk_link')::uuid),true);
select atum.company_email_invitation_deliver_claim(current_setting('s.worker')::uuid,10);
select atum.company_email_invitation_deliver_begin(current_setting('s.worker')::uuid,current_setting('s.out_unk')::uuid);
update atum_private.company_email_invitation_outbox set lease_until=clock_timestamp()-interval '1 second'
  where id=current_setting('s.out_unk')::uuid;
select is(jsonb_array_length(atum.company_email_invitation_deliver_claim(gen_random_uuid(),10)->'items'),0,
  'an expired post-begin lease is not resent');
select ok((select state='failed' and failure_code='unconfirmed' from atum_private.company_email_invitation_outbox
  where id=current_setting('s.out_unk')::uuid),'it becomes failed/unconfirmed');
select ok((select terminal_at is not null from atum_private.company_invite_links where id=current_setting('s.unk_link')::uuid),
  'a failed invite frees the one-live-invite slot');

-- Rejected is terminal; the same address can then be invited again.
select set_config('s.rej_link',gen_random_uuid()::text,true);
select atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  gen_random_uuid(),decode(repeat('24',32),'hex'),1,null,current_setting('s.rej_link')::uuid,repeat('e',64),
  decode(repeat('ab',40),'hex'),decode(repeat('cd',40),'hex'),'en');
select set_config('s.out_rej',(select id::text from atum_private.company_email_invitation_outbox
  where invitation=current_setting('s.rej_link')::uuid),true);
select atum.company_email_invitation_deliver_claim(current_setting('s.worker')::uuid,10);
select atum.company_email_invitation_deliver_begin(current_setting('s.worker')::uuid,current_setting('s.out_rej')::uuid);
select is(atum.company_email_invitation_deliver_finish(current_setting('s.worker')::uuid,current_setting('s.out_rej')::uuid,
  '{"result":"rejected"}')->>'state','failed','a definite refusal is terminal');
select is(atum.company_email_invitation_status(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  current_setting('s.rej_link')::uuid)->>'failure','rejected','refusal is readable');
update atum_private.company_email_invitation_outbox set created_at=clock_timestamp()-interval '2 hours'
  where email_fingerprint=decode(repeat('24',32),'hex');
select isnt(atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  gen_random_uuid(),decode(repeat('24',32),'hex'),1,null,gen_random_uuid(),repeat('f',64),
  decode(repeat('ab',40),'hex'),decode(repeat('cd',40),'hex'),'en')->>'invitationId',current_setting('s.rej_link'),
  'after a failure the same address gets a fresh invitation');

-- Revoked before sending: cancelled, never leased.
select set_config('s.rev_link',gen_random_uuid()::text,true);
select atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  gen_random_uuid(),decode(repeat('25',32),'hex'),1,null,current_setting('s.rev_link')::uuid,repeat('9',64),
  decode(repeat('ab',40),'hex'),decode(repeat('cd',40),'hex'),'en');
update atum_private.company_invite_links set revoked_at=clock_timestamp() where id=current_setting('s.rev_link')::uuid;
update atum_private.company_email_invitation_outbox set due_at=clock_timestamp() where invitation=current_setting('s.rev_link')::uuid;
select atum.company_email_invitation_deliver_claim(gen_random_uuid(),10);
select ok((select state='cancelled' and recipient_ciphertext is null and token_ciphertext is null
  from atum_private.company_email_invitation_outbox where invitation=current_setting('s.rev_link')::uuid),
  'a revoked invite is cancelled at claim and its ciphertext purged');

-- Landing lookup: content-free.
select is(atum.company_invite_link_landing(current_setting('s.pend_digest'))->>'kind','email','live email-bound token');
select is(atum.company_invite_link_landing(repeat('9',64))->>'kind','unavailable','revoked token');
select is(atum.company_invite_link_landing(repeat('0',64))->>'kind','unavailable','unknown token');
select is(pg_temp.err($$select atum.company_invite_link_landing('short')$$),'P0001/matrix_invalid/','malformed digest refused');
select is((select count(*) from jsonb_object_keys(atum.company_invite_link_landing(current_setting('s.pend_digest'))))::bigint,
  2::bigint,'landing returns only schemaVersion and kind');


-- F5: validity is re-checked at begin, inside the marker transaction. Expiry, workspace
-- retirement and directory cancellation between claim and begin cancel the row; nothing is sent.
select set_config('s.v1_link',gen_random_uuid()::text,true);
select atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  gen_random_uuid(),decode(repeat('31',32),'hex'),1,null,current_setting('s.v1_link')::uuid,repeat('1',64),
  decode(repeat('ab',40),'hex'),decode(repeat('cd',40),'hex'),'en');
select set_config('s.out_v1',(select id::text from atum_private.company_email_invitation_outbox
  where invitation=current_setting('s.v1_link')::uuid),true);
select set_config('s.w1',gen_random_uuid()::text,true);
select atum.company_email_invitation_deliver_claim(current_setting('s.w1')::uuid,10);
select pg_sleep(0.02);
update atum_private.company_invite_links set expires_at=created_at+interval '1 millisecond'
  where id=current_setting('s.v1_link')::uuid;
select is(atum.company_email_invitation_deliver_begin(current_setting('s.w1')::uuid,current_setting('s.out_v1')::uuid),false,
  'begin refuses an invitation that expired after claim');
select ok((select state='cancelled' and attempt_started_at is null and recipient_ciphertext is null and token_ciphertext is null
  from atum_private.company_email_invitation_outbox where id=current_setting('s.out_v1')::uuid),
  'it is cancelled and purged, with no marker written');

select set_config('s.v2_link',gen_random_uuid()::text,true);
select atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company2')::uuid,
  gen_random_uuid(),decode(repeat('32',32),'hex'),1,null,current_setting('s.v2_link')::uuid,repeat('2',64),
  decode(repeat('ab',40),'hex'),decode(repeat('cd',40),'hex'),'en');
select set_config('s.out_v2',(select id::text from atum_private.company_email_invitation_outbox
  where invitation=current_setting('s.v2_link')::uuid),true);
select atum.company_email_invitation_deliver_claim(current_setting('s.w1')::uuid,10);
update atum_private.company_workspaces set retired_at=clock_timestamp() where principal=current_setting('s.company2')::uuid;
select is(atum.company_email_invitation_deliver_begin(current_setting('s.w1')::uuid,current_setting('s.out_v2')::uuid),false,
  'begin refuses an invitation whose workspace retired after claim');
select is((select state from atum_private.company_email_invitation_outbox where id=current_setting('s.out_v2')::uuid),
  'cancelled','the retired workspace row is cancelled');
update atum_private.company_workspaces set retired_at=null where principal=current_setting('s.company2')::uuid;

-- F2 pairs. Unknown address (fp 21, pending link) and existing account (fp 22) are driven through the
-- same fresh-request sequences and must look the same: success, same invitation, no extra mail row.
-- The inviter window (10/hour, 20/day) is not under test here: age the earlier requests out of it.
update atum_private.company_email_invitation_requests set created_at=clock_timestamp()-interval '30 hours'
  where actor=current_setting('s.owner')::uuid;
create function pg_temp.shape(p jsonb) returns text language sql as $f$
  select string_agg(k,',' order by k)||'/'||(p->>'state')||'/'||(p->>'mailStatus')||'/'||(p->>'replayed') from jsonb_object_keys(p) k
$f$;
select set_config('s.n_requests_before',(select count(*) from atum_private.company_email_invitation_requests
  where actor=current_setting('s.owner')::uuid)::text,true);
select set_config('s.r_unknown',atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  gen_random_uuid(),decode(repeat('21',32),'hex'),1,null,gen_random_uuid(),repeat('7',64),
  decode(repeat('ab',40),'hex'),decode(repeat('cd',40),'hex'),'vi')::text,true);
select set_config('s.n_out_before',(select count(*) from atum_private.company_email_invitation_outbox
  where directory_invitation=current_setting('s.exist_inv')::uuid)::text,true);
-- existing: its first notice is failed/exhausted at this point and the hour budget is still hot.
select is(pg_temp.err(format('select atum.company_email_invitation_create(%L,%L,%L,%L,1,%L,%L,%L,%L,%L,%L)',
  current_setting('s.owner'),current_setting('s.company'),gen_random_uuid(),decode(repeat('22',32),'hex'),
  '@user-00000000000000000000000000000003:atumplatform.com',gen_random_uuid(),repeat('8',64),
  decode(repeat('ef',40),'hex'),decode(repeat('01',40),'hex'),'en')),
  'PT429/email_invite_limited/','failed-send recovery for an existing account pays the same target budget as an unknown address');
update atum_private.company_email_invitation_outbox set created_at=clock_timestamp()-interval '2 hours'
  where email_fingerprint=decode(repeat('22',32),'hex');
select set_config('s.r_known',atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  gen_random_uuid(),decode(repeat('22',32),'hex'),1,'@user-00000000000000000000000000000003:atumplatform.com',
  gen_random_uuid(),repeat('8',64),decode(repeat('ef',40),'hex'),decode(repeat('01',40),'hex'),'en')::text,true);
select is(current_setting('s.r_known')::jsonb->>'invitationId',current_setting('s.exist_inv'),
  'a repeat for an existing account reuses its pending invitation instead of refusing');
select is(pg_temp.shape(current_setting('s.r_known')::jsonb),pg_temp.shape(current_setting('s.r_unknown')::jsonb),
  'repeat responses have the same shape for known and unknown addresses');
select is(current_setting('s.r_unknown')::jsonb->>'invitationId',current_setting('s.pend_link'),
  'the unknown-address repeat also reuses its invitation');
select is((select count(*) from atum_private.company_email_invitation_outbox
  where directory_invitation=current_setting('s.exist_inv')::uuid)::bigint,current_setting('s.n_out_before')::bigint+1,
  'failed-send recovery queued exactly one new notice generation');
select is((select max(delivery_generation) from atum_private.company_email_invitation_outbox
  where directory_invitation=current_setting('s.exist_inv')::uuid),2,'it is generation 2');
select set_config('s.n_out_mid',(select count(*) from atum_private.company_email_invitation_outbox)::text,true);
select is(atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  gen_random_uuid(),decode(repeat('22',32),'hex'),1,'@user-00000000000000000000000000000003:atumplatform.com',
  gen_random_uuid(),repeat('8',64),decode(repeat('ef',40),'hex'),decode(repeat('01',40),'hex'),'en')->>'invitationId',
  current_setting('s.exist_inv'),'a further repeat while the notice is queued is acknowledged');
select is((select count(*) from atum_private.company_email_invitation_outbox)::text,current_setting('s.n_out_mid'),
  'and queues no further mail, exactly like the unknown-address repeat');
select is((select count(*) from atum_private.company_email_invitation_requests
  where actor=current_setting('s.owner')::uuid)::bigint,
  current_setting('s.n_requests_before')::bigint+3,'every repeat consumes the same inviter request budget on both branches');

-- Already a member (or roster full): acknowledged with no mail, never a refusal that names the account.
update atum_private.company_invitation_attempts set state='accepted',completed_at=clock_timestamp()
  where id=current_setting('s.exist_inv')::uuid;
update atum_private.company_memberships set state='active'
  where company=current_setting('s.company')::uuid and invitation=current_setting('s.exist_inv')::uuid;
select set_config('s.r_member',atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  gen_random_uuid(),decode(repeat('22',32),'hex'),1,'@user-00000000000000000000000000000003:atumplatform.com',
  gen_random_uuid(),repeat('8',64),decode(repeat('ef',40),'hex'),decode(repeat('01',40),'hex'),'en')::text,true);
select is(pg_temp.shape(current_setting('s.r_member')::jsonb),pg_temp.shape(current_setting('s.r_unknown')::jsonb),
  'an existing member gets the same success shape as an unknown address');
select is((select count(*) from atum_private.company_email_invitation_outbox)::text,current_setting('s.n_out_mid'),
  'and no mail');
select is(current_setting('s.r_member')::jsonb->>'invitationId',current_setting('s.exist_inv'),
  'it is answered with the invitation already on file for that account');
-- Nothing on file at all (the owner is already a member and has no invitation): acknowledged, no mail, reads cancelled.
insert into atum_private.aliases(handle,state,principal,generation,policy_version) values
  ('delivery_owner','assigned',current_setting('s.owner')::uuid,1,1);
select atum.matrix_human_user_record(current_setting('s.owner')::uuid,current_setting('s.issuer'),
  '01J00000000000000000000001','@user-00000000000000000000000000000001:atumplatform.com');
select set_config('s.r_none',atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  gen_random_uuid(),decode(repeat('34',32),'hex'),1,'@user-00000000000000000000000000000001:atumplatform.com',
  gen_random_uuid(),repeat('9',64),decode(repeat('ef',40),'hex'),decode(repeat('01',40),'hex'),'en')::text,true);
select is(pg_temp.shape(current_setting('s.r_none')::jsonb),pg_temp.shape(current_setting('s.r_unknown')::jsonb),
  'an address with nothing to reuse is still acknowledged with the same shape');
select is((select count(*) from atum_private.company_email_invitation_outbox)::text,current_setting('s.n_out_mid'),
  'and queues no mail');
select is(atum.company_email_invitation_status(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  (current_setting('s.r_none')::jsonb->>'invitationId')::uuid)->>'mailStatus','cancelled',
  'its status reads cancelled (nothing to deliver)');

-- F5 (directory cancellation): a notice whose directory invitation is cancelled between claim and begin is
-- cancelled at begin, the marker is never written.
create function pg_temp.mkuser(n integer) returns text language plpgsql as $$
declare v_ulid text:='01K'||lpad(n::text,23,'0'); v_user text:='@user-'||lpad(n::text,32,'0')||':atumplatform.com'; v_p uuid;
begin
  v_p:=(atum.matrix_resolve_principal(current_setting('s.issuer'),v_ulid)->>'principal')::uuid;
  insert into atum_private.aliases(handle,state,principal,generation,policy_version)
    values('probe_user_'||n,'assigned',v_p,1,1);
  perform atum.matrix_human_user_record(v_p,current_setting('s.issuer'),v_ulid,v_user);
  return v_user;
end $$;
create function pg_temp.age_budgets() returns void language sql as $$
  update atum_private.company_email_invitation_requests set created_at=clock_timestamp()-interval '30 hours'
    where actor=current_setting('s.owner')::uuid;
  update atum_private.company_email_invitation_outbox set created_at=clock_timestamp()-interval '30 hours'
    where created_at>clock_timestamp()-interval '29 hours'
$$;
create function pg_temp.create_mail(p_company uuid,p_fp text,p_target text) returns jsonb language plpgsql as $$
begin
  return atum.company_email_invitation_create(current_setting('s.owner')::uuid,p_company,gen_random_uuid(),
    decode(repeat(p_fp,32),'hex'),1,p_target,gen_random_uuid(),encode(sha256(gen_random_uuid()::text::bytea),'hex'),
    decode(repeat('ab',40),'hex'),decode(repeat('cd',40),'hex'),'en');
end $$;
select pg_temp.age_budgets();
select set_config('s.cx_user',pg_temp.mkuser(31),true);
select set_config('s.cx',pg_temp.create_mail(current_setting('s.company')::uuid,'41',current_setting('s.cx_user'))::text,true);
select set_config('s.cx_out',(select id::text from atum_private.company_email_invitation_outbox
  where directory_invitation=(current_setting('s.cx')::jsonb->>'invitationId')::uuid),true);
select atum.company_email_invitation_deliver_claim(current_setting('s.w1')::uuid,10);
select atum.company_admin_command(current_setting('s.owner')::uuid,'invitation-cancel',current_setting('s.company')::uuid,
  (current_setting('s.cx')::jsonb->>'invitationId')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'action','cancel'));
select is(atum.company_email_invitation_deliver_begin(current_setting('s.w1')::uuid,current_setting('s.cx_out')::uuid),false,
  'begin refuses a notice whose directory invitation was cancelled after claim');
select ok((select state='cancelled' and attempt_started_at is null and recipient_ciphertext is null
  from atum_private.company_email_invitation_outbox where id=current_setting('s.cx_out')::uuid),
  'it is cancelled and purged, with no marker written');

-- F2 pair 1: a target at its membership capacity in OTHER companies. The 0406 body refuses it, but the
-- request must look exactly like an unknown address's: same response shape, mail status, outbox row kind,
-- and the same effect on the live-link cap.
create function pg_temp.observe(p_company uuid,p_fp text,p_target text) returns jsonb language plpgsql as $$
declare v_links int; v_out int; v_res jsonb; v_inv uuid; v_fp bytea:=decode(repeat(p_fp,32),'hex');
begin
  select count(*) into v_links from atum_private.company_invite_links
    where company=p_company and revoked_at is null and terminal_at is null and expires_at>clock_timestamp() and uses<max_uses;
  select count(*) into v_out from atum_private.company_email_invitation_outbox where email_fingerprint=v_fp;
  v_res:=pg_temp.create_mail(p_company,p_fp,p_target);
  v_inv:=(v_res->>'invitationId')::uuid;
  return jsonb_build_object('shape',pg_temp.shape(v_res),
    'status',atum.company_email_invitation_status(current_setting('s.owner')::uuid,p_company,v_inv)->>'mailStatus',
    'requestKind',(select target_kind from atum_private.company_email_invitation_requests where invitation=v_inv order by created_at desc limit 1),
    'outboxKinds',(select jsonb_agg(kind order by kind) from atum_private.company_email_invitation_outbox where email_fingerprint=v_fp),
    'newOutbox',(select count(*) from atum_private.company_email_invitation_outbox where email_fingerprint=v_fp)-v_out,
    'newLinks',(select count(*) from atum_private.company_invite_links
      where company=p_company and revoked_at is null and terminal_at is null and expires_at>clock_timestamp() and uses<max_uses)-v_links);
end $$;
select pg_temp.age_budgets();
select set_config('s.cap_user',pg_temp.mkuser(32),true);
do $$ declare i integer; v_c uuid; begin
  for i in 1..10 loop
    insert into atum.principals(kind) values('organization') returning id into v_c;
    insert into atum_private.company_workspaces(principal,issuer,display_name,created_by)
      values(v_c,current_setting('s.issuer'),'Elsewhere '||i,current_setting('s.outsider')::uuid);
    insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
      select v_c,h.principal,'member','active',current_setting('s.outsider')::uuid,clock_timestamp(),1
      from atum_private.human_matrix_users h where h.matrix_user=current_setting('s.cap_user');
  end loop;
end $$;
select is((select count(*) from atum_private.company_memberships m join atum_private.human_matrix_users h on h.principal=m.member
  where h.matrix_user=current_setting('s.cap_user') and m.state='active')::bigint,10::bigint,'fixture: the target holds 10 memberships elsewhere');
select is(pg_temp.err(format($f$select atum.company_admin_command(%L,'invitation-create',%L,null,jsonb_build_object('requestId',%L,'memberHandle','probe_user_32','role','member'))$f$,
  current_setting('s.owner'),current_setting('s.company'),gen_random_uuid())),'P0001/invitation_unavailable/',
  'fixture: the 0406 body does refuse this target (that refusal is what must not be visible)');
select set_config('s.o_unknown',pg_temp.observe(current_setting('s.company')::uuid,'42',null)::text,true);
select set_config('s.o_cap',pg_temp.observe(current_setting('s.company')::uuid,'43',current_setting('s.cap_user'))::text,true);
select is(current_setting('s.o_cap')::jsonb,current_setting('s.o_unknown')::jsonb,
  'a target at capacity elsewhere is indistinguishable from an unknown address (response, status, outbox kind, link cap)');
select is(current_setting('s.o_cap')::jsonb->>'status','queued','and its status reads queued, not cancelled');
select is(current_setting('s.o_cap')::jsonb->'outboxKinds','["invite"]'::jsonb,'and it queued an invite mail, not a notice');

-- F2 pair 2: this company's roster is full (100). Known and unknown addresses are both accepted and queue mail.
select pg_temp.age_budgets();
select set_config('s.full_company',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Full Team'))#>>'{company,id}'),true);
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
  select current_setting('s.full_company')::uuid,
    (atum.matrix_resolve_principal(current_setting('s.issuer'),'01L'||lpad(g::text,23,'0'))->>'principal')::uuid,
    'member','active',current_setting('s.owner')::uuid,clock_timestamp(),1
  from generate_series(1,99) g;
select ok((select count(*) from atum_private.company_memberships where company=current_setting('s.full_company')::uuid
  and state in ('active','invited','revoking'))>=100,'fixture: the inviter roster is full');
select set_config('s.full_user',pg_temp.mkuser(33),true);
select set_config('s.o_unknown_full',pg_temp.observe(current_setting('s.full_company')::uuid,'44',null)::text,true);
select set_config('s.o_known_full',pg_temp.observe(current_setting('s.full_company')::uuid,'45',current_setting('s.full_user'))::text,true);
select is(current_setting('s.o_known_full')::jsonb,current_setting('s.o_unknown_full')::jsonb,
  'on a full roster a known non-member address is indistinguishable from an unknown one');
select is(current_setting('s.o_known_full')::jsonb->>'status','queued','and queues mail');
-- Accepted residual (coordinator): a target already IN the inviter's own company may read cancelled.
select set_config('s.o_member',pg_temp.observe(current_setting('s.full_company')::uuid,'46',
  (select h.matrix_user from atum_private.company_memberships m join atum_private.human_matrix_users h on h.principal=m.member
    where m.company=current_setting('s.full_company')::uuid and m.member=current_setting('s.owner')::uuid))::text,true);
select is(current_setting('s.o_member')::jsonb->>'status','cancelled','residual: an own-company member is acknowledged with no mail');

-- F2 pair 3: failed-send recovery at the 20-live-link cap behaves the same for known and unknown targets.
select pg_temp.age_budgets();
select set_config('s.rc_company',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Recovery Team'))#>>'{company,id}'),true);
select set_config('s.rc_user',pg_temp.mkuser(34),true);
select set_config('s.rc_known',pg_temp.create_mail(current_setting('s.rc_company')::uuid,'51',current_setting('s.rc_user'))::text,true);
select set_config('s.rc_unknown',pg_temp.create_mail(current_setting('s.rc_company')::uuid,'52',null)::text,true);
select set_config('s.w2',gen_random_uuid()::text,true);
select atum.company_email_invitation_deliver_claim(current_setting('s.w2')::uuid,20);
do $$ declare r record; begin
  for r in select id from atum_private.company_email_invitation_outbox where email_fingerprint in (decode(repeat('51',32),'hex'),decode(repeat('52',32),'hex')) loop
    perform atum.company_email_invitation_deliver_begin(current_setting('s.w2')::uuid,r.id);
    perform atum.company_email_invitation_deliver_finish(current_setting('s.w2')::uuid,r.id,'{"result":"rejected"}');
  end loop;
end $$;
select is((select count(*) from atum_private.company_email_invitation_outbox where state='failed'
  and email_fingerprint in (decode(repeat('51',32),'hex'),decode(repeat('52',32),'hex')))::bigint,2::bigint,'fixture: both sends failed');
select pg_temp.age_budgets();
insert into atum_private.company_invite_links(id,company,token_digest,created_by,expires_at,max_uses)
  select gen_random_uuid(),current_setting('s.rc_company')::uuid,encode(sha256(gen_random_uuid()::text::bytea),'hex'),
    current_setting('s.owner')::uuid,clock_timestamp()+interval '1 day',5 from generate_series(1,20);
select is(pg_temp.err(format('select atum.company_email_invitation_create(%L,%L,%L,%L,1,%L,%L,%L,%L,%L,%L)',
  current_setting('s.owner'),current_setting('s.rc_company'),gen_random_uuid(),decode(repeat('52',32),'hex'),null::text,
  gen_random_uuid(),encode(sha256(gen_random_uuid()::text::bytea),'hex'),decode(repeat('ab',40),'hex'),decode(repeat('cd',40),'hex'),'en')),
  'PT409/invite_link_limit_reached/','unknown address: failed-send recovery at the live-link cap is refused');
select is(pg_temp.err(format('select atum.company_email_invitation_create(%L,%L,%L,%L,1,%L,%L,%L,%L,%L,%L)',
  current_setting('s.owner'),current_setting('s.rc_company'),gen_random_uuid(),decode(repeat('51',32),'hex'),current_setting('s.rc_user'),
  gen_random_uuid(),encode(sha256(gen_random_uuid()::text::bytea),'hex'),decode(repeat('ef',40),'hex'),decode(repeat('01',40),'hex'),'en')),
  'PT409/invite_link_limit_reached/','known address: the same refusal, with the same error');
update atum_private.company_invite_links set revoked_at=clock_timestamp()
  where id in (select id from atum_private.company_invite_links where company=current_setting('s.rc_company')::uuid
    and binding_kind='share' and revoked_at is null limit 2);
select pg_temp.age_budgets();
select set_config('s.o_rc_unknown',pg_temp.observe(current_setting('s.rc_company')::uuid,'52',null)::text,true);
select set_config('s.o_rc_known',pg_temp.observe(current_setting('s.rc_company')::uuid,'51',current_setting('s.rc_user'))::text,true);
-- A notice reuses its directory invitation (no link row), so it takes no link slot; an unknown address's
-- replacement is a new link. That per-success difference predates this fix and is documented as residual.
select is((current_setting('s.o_rc_known')::jsonb-'outboxKinds'-'newLinks'-'requestKind'),
  (current_setting('s.o_rc_unknown')::jsonb-'outboxKinds'-'newLinks'-'requestKind'),
  'with a free slot both recover identically (response shape, status, one new mail)');
select is(current_setting('s.o_rc_known')::jsonb->>'newOutbox',current_setting('s.o_rc_unknown')::jsonb->>'newOutbox','and queue the same amount of mail');

-- R2-N1: a failed invite whose link termination was skipped (the link was locked by a transaction that later
-- rolled back) is repaired durably. Simulated single-session by leaving the link live under a failed outbox row;
-- the two-session interleaving itself is exercised by scripts/test-invite-email-delivery-native.sh.
select pg_temp.age_budgets();
select set_config('s.rn_link',gen_random_uuid()::text,true);
select atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  gen_random_uuid(),decode(repeat('61',32),'hex'),1,null,current_setting('s.rn_link')::uuid,repeat('6',64),
  decode(repeat('ab',40),'hex'),decode(repeat('cd',40),'hex'),'en');
update atum_private.company_email_invitation_outbox set state='failed',failure_code='rejected',recipient_ciphertext=null,
  token_ciphertext=null,lease_owner=null,lease_until=null where invitation=current_setting('s.rn_link')::uuid;
select ok((select terminal_at is null and revoked_at is null from atum_private.company_invite_links
  where id=current_setting('s.rn_link')::uuid),'fixture: link live under a failed mail row');
select atum.company_email_invitation_deliver_claim(gen_random_uuid(),1);
select ok((select terminal_at is not null from atum_private.company_invite_links where id=current_setting('s.rn_link')::uuid),
  'the claim sweep terminates a live email link whose mail has failed');
update atum_private.company_invite_links set terminal_at=null where id=current_setting('s.rn_link')::uuid;
select is(pg_temp.err(format('select atum.company_email_invitation_create(%L,%L,%L,%L,1,null,%L,%L,%L,%L,%L)',
  current_setting('s.owner'),current_setting('s.company'),gen_random_uuid(),decode(repeat('61',32),'hex'),
  gen_random_uuid(),repeat('8',64),decode(repeat('ab',40),'hex'),decode(repeat('cd',40),'hex'),'en')),
  'PT429/email_invite_limited/','a replacement for the stale link still pays the target budget (the failed mail is recent)');
select ok((select terminal_at is null from atum_private.company_invite_links where id=current_setting('s.rn_link')::uuid),
  'and the refusal rolls back, leaving the link as it was');
update atum_private.company_email_invitation_outbox set created_at=clock_timestamp()-interval '2 hours'
  where invitation=current_setting('s.rn_link')::uuid;
select set_config('s.rn_new',atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  gen_random_uuid(),decode(repeat('61',32),'hex'),1,null,gen_random_uuid(),repeat('7',64),
  decode(repeat('ab',40),'hex'),decode(repeat('cd',40),'hex'),'en')->>'invitationId',true);
select isnt(current_setting('s.rn_new'),current_setting('s.rn_link'),
  'once the budget allows, create replaces a live link that is still carrying failed mail (no wait for the sweep)');
select ok((select terminal_at is not null from atum_private.company_invite_links where id=current_setting('s.rn_link')::uuid),
  'and terminates the stale link');
select ok((select state='queued' and kind='invite' from atum_private.company_email_invitation_outbox
  where invitation=current_setting('s.rn_new')::uuid),'and queues replacement mail');

-- F4: a worker that cannot open the sealed values defers; nothing is lost.
select set_config('s.d_link',gen_random_uuid()::text,true);
select atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  gen_random_uuid(),decode(repeat('33',32),'hex'),1,null,current_setting('s.d_link')::uuid,repeat('3',64),
  decode(repeat('ab',40),'hex'),decode(repeat('cd',40),'hex'),'en');
select set_config('s.out_d',(select id::text from atum_private.company_email_invitation_outbox
  where invitation=current_setting('s.d_link')::uuid),true);
select atum.company_email_invitation_deliver_claim(current_setting('s.w1')::uuid,10);
select is((select attempts from atum_private.company_email_invitation_outbox where id=current_setting('s.out_d')::uuid),1,
  'claim counts an attempt');
select is(atum.company_email_invitation_deliver_finish(current_setting('s.w1')::uuid,current_setting('s.out_d')::uuid,
  '{"result":"defer"}')->>'state','queued','defer keeps the row queued');
select ok((select attempts=0 and lease_owner is null and attempt_started_at is null and due_at>clock_timestamp()
    and recipient_ciphertext is not null and token_ciphertext is not null
  from atum_private.company_email_invitation_outbox where id=current_setting('s.out_d')::uuid),
  'defer returns the claim, keeps the ciphertext and looks again later');
update atum_private.company_email_invitation_outbox set due_at=clock_timestamp()-interval '1 second'
  where id=current_setting('s.out_d')::uuid;
select atum.company_email_invitation_deliver_claim(current_setting('s.w1')::uuid,10);
select atum.company_email_invitation_deliver_begin(current_setting('s.w1')::uuid,current_setting('s.out_d')::uuid);
select atum.company_email_invitation_deliver_finish(current_setting('s.w1')::uuid,current_setting('s.out_d')::uuid,'{"result":"defer"}');
select ok((select attempt_started_at is not null and lease_owner=current_setting('s.w1')::uuid
  from atum_private.company_email_invitation_outbox where id=current_setting('s.out_d')::uuid),
  'defer after the provider boundary is ignored (never reopens a possible send)');

select * from finish();
rollback;
