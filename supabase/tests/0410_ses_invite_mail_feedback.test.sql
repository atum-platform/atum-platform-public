-- 0410: SES bounce / complaint feedback recorded on the 0408 outbox, idempotently.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
create role ses_feedback_0410_public_probe nologin;

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error'; exception when others then return sqlstate||'/'||sqlerrm||'/'; end $$;

select set_config('s.issuer','https://ses-feedback.test/'||gen_random_uuid(),true);
select set_config('s.owner',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J00000000000000000000001')->>'principal',true);
insert into atum_private.company_creation_allowlist(principal,note)
  values(current_setting('s.owner')::uuid,'0410 pgTAP');
select set_config('s.company',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Feedback Team'))#>>'{company,id}'),true);

-- Authority surface: service_role only.
select is(has_function_privilege(role_name,'atum.company_email_invitation_feedback_record(text,text,timestamptz)','EXECUTE'),
  role_name='service_role','feedback_record EXECUTE for '||role_name)
  from unnest(array['anon','authenticated','ses_feedback_0410_public_probe','service_role']) role_name;

-- Three sent invitations (three distinct provider message ids) and one that never sent.
create function pg_temp.send_one(p_n integer,p_message text) returns void language plpgsql as $$
declare v_worker uuid:=gen_random_uuid(); v_link uuid:=gen_random_uuid(); v_out uuid;
begin
  perform atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
    gen_random_uuid(),decode(repeat(lpad(to_hex(40+p_n),2,'0'),32),'hex'),1,null,v_link,
    repeat(to_hex(p_n),64),decode(repeat('ab',40),'hex'),decode(repeat('cd',40),'hex'),'en');
  select id into v_out from atum_private.company_email_invitation_outbox where invitation=v_link;
  perform set_config('s.out'||p_n,v_out::text,true);
  if p_message is not null then
    update atum_private.company_email_invitation_outbox set due_at=clock_timestamp()-interval '1 second' where id=v_out;
    perform atum.company_email_invitation_deliver_claim(v_worker,10);
    perform atum.company_email_invitation_deliver_begin(v_worker,v_out);
    perform atum.company_email_invitation_deliver_finish(v_worker,v_out,
      jsonb_build_object('result','sent','messageId',p_message));
  end if;
end $$;

-- Distinct target budget buckets are needed (3/day, 1/hour per address): each invitation uses its own
-- fingerprint above, so the four creates are independent.
select pg_temp.send_one(1,'0000010a-feedback-one');
select pg_temp.send_one(2,'0000010a-feedback-two');
select pg_temp.send_one(3,'0000010a-feedback-three');
select pg_temp.send_one(4,null);

select ok((select count(*)=3 from atum_private.company_email_invitation_outbox
  where state='sent' and provider_message_id like '0000010a-feedback-%'),'fixture: three sent rows with provider ids');

-- Validation is closed: bad ids and kinds are refused before any lookup.
select is(pg_temp.err($$select atum.company_email_invitation_feedback_record('bad id','complaint',now())$$),
  'P0001/matrix_invalid/','a malformed message id is refused');
select is(pg_temp.err($$select atum.company_email_invitation_feedback_record(null,'complaint',now())$$),
  'P0001/matrix_invalid/','a null message id is refused');
select is(pg_temp.err($$select atum.company_email_invitation_feedback_record('0000010a-feedback-one','delivery',now())$$),
  'P0001/matrix_invalid/','an unknown kind is refused');
select is(pg_temp.err($$select atum.company_email_invitation_feedback_record('0000010a-feedback-one',null,now())$$),
  'P0001/matrix_invalid/','a null kind is refused');

-- An id with no row (the finish race, or a lost send outcome) is reported, not invented.
select is(atum.company_email_invitation_feedback_record('0000010a-nobody','bounce_permanent',now()),'unmatched',
  'an unknown message id is unmatched');
select is(atum.company_email_invitation_feedback_record('X','complaint',now()),'unmatched',
  'a well-formed unknown id is unmatched, never an error');

-- Permanent bounce on row 1: recorded, state untouched, nothing personal stored.
select is(atum.company_email_invitation_feedback_record('0000010a-feedback-one','bounce_permanent',now()-interval '1 minute'),
  'recorded','a permanent bounce is recorded');
select ok((select state='sent' and feedback_kind='bounce_permanent' and feedback_at is not null
    and failure_code is null and provider_message_id='0000010a-feedback-one'
    and recipient_ciphertext is null and token_ciphertext is null
  from atum_private.company_email_invitation_outbox where id=current_setting('s.out1')::uuid),
  'the row stays sent (provider accepted) and carries the feedback');

-- Idempotent: same event again, and a weaker event after a stronger one, change nothing.
select set_config('s.at1',(select feedback_at::text from atum_private.company_email_invitation_outbox
  where id=current_setting('s.out1')::uuid),true);
select is(atum.company_email_invitation_feedback_record('0000010a-feedback-one','bounce_permanent',now()),'duplicate',
  'the same event twice is a no-op');
select is(atum.company_email_invitation_feedback_record('0000010a-feedback-one','bounce_transient',now()),'duplicate',
  'a weaker event after a stronger one is a no-op');
select is((select feedback_at::text from atum_private.company_email_invitation_outbox where id=current_setting('s.out1')::uuid),
  current_setting('s.at1'),'a duplicate does not move the recorded time');

-- A complaint outranks a bounce; recorded once; then a bounce does not downgrade it.
select is(atum.company_email_invitation_feedback_record('0000010a-feedback-one','complaint',now()),'recorded',
  'a complaint after a bounce upgrades the record');
select is(atum.company_email_invitation_feedback_record('0000010a-feedback-one','complaint',now()),'duplicate',
  'the same complaint again is a no-op');
select is(atum.company_email_invitation_feedback_record('0000010a-feedback-one','bounce_permanent',now()),'duplicate',
  'a bounce after a complaint is a no-op');
select is((select feedback_kind from atum_private.company_email_invitation_outbox where id=current_setting('s.out1')::uuid),
  'complaint','the strongest event wins');

-- Transient first, then permanent upgrades it.
select is(atum.company_email_invitation_feedback_record('0000010a-feedback-two','bounce_transient',now()),'recorded',
  'a transient bounce is recorded');
select is(atum.company_email_invitation_feedback_record('0000010a-feedback-two','bounce_permanent',now()),'recorded',
  'a permanent bounce upgrades a transient one');

-- A provider time in the future is clamped to now.
select is(atum.company_email_invitation_feedback_record('0000010a-feedback-three','complaint',now()+interval '10 days'),
  'recorded','a future provider time is accepted');
select ok((select feedback_at<=clock_timestamp() from atum_private.company_email_invitation_outbox
  where id=current_setting('s.out3')::uuid),'but clamped to the database clock');

-- Feedback never alters delivery state, status reads or the unsent row.
select ok((select count(*)=3 and bool_and(state='sent' and failure_code is null)
  from atum_private.company_email_invitation_outbox where provider_message_id like '0000010a-feedback-%'),
  'delivery state is untouched by feedback');
select ok((select state='queued' and feedback_kind is null from atum_private.company_email_invitation_outbox
  where id=current_setting('s.out4')::uuid),'an unsent row has no feedback');

-- Table guards.
select throws_ok(format($f$update atum_private.company_email_invitation_outbox set feedback_kind='complaint',feedback_at=now()
  where id=%L$f$,current_setting('s.out4')),'23514',null,'feedback cannot sit on a row with no provider id');
select throws_ok(format($f$update atum_private.company_email_invitation_outbox set feedback_kind='spam',feedback_at=now()
  where id=%L$f$,current_setting('s.out1')),'23514',null,'the kind is a closed set');
select throws_ok(format($f$update atum_private.company_email_invitation_outbox set feedback_kind=null
  where id=%L$f$,current_setting('s.out1')),'23514',null,'a kind and a time are set together');
select throws_ok(format($f$update atum_private.company_email_invitation_outbox set provider_message_id='0000010a-feedback-one'
  where id=%L$f$,current_setting('s.out2')),'23505',null,'a provider id belongs to one row');

select * from finish();
rollback;
