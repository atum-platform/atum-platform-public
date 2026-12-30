-- 0410 rollback fixture: COMMITTED sent outbox rows, two of them carrying SES feedback, used only by
-- scripts/test-ses-feedback-native.sh (disposable local database). Not a pgTAP file.
begin;
select set_config('s.issuer','https://ses-feedback-seed.test/'||gen_random_uuid(),false);
select set_config('s.owner',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J00000000000000000000095')->>'principal',false);
insert into atum_private.company_creation_allowlist(principal,note) values(current_setting('s.owner')::uuid,'0410 rollback seed');
select set_config('s.company',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Feedback Seed Team'))#>>'{company,id}'),false);

create function pg_temp.sent(p_fp text,p_digest text,p_message text) returns void language plpgsql as $$
declare v_link uuid:=gen_random_uuid(); v_worker uuid:=gen_random_uuid(); v_out uuid;
begin
  perform atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
    gen_random_uuid(),decode(repeat(p_fp,32),'hex'),1,null,v_link,repeat(p_digest,32),
    decode(repeat('ab',40),'hex'),decode(repeat('cd',40),'hex'),'en');
  select id into v_out from atum_private.company_email_invitation_outbox where invitation=v_link;
  update atum_private.company_email_invitation_outbox set due_at=clock_timestamp()-interval '1 second' where id=v_out;
  perform atum.company_email_invitation_deliver_claim(v_worker,10);
  perform atum.company_email_invitation_deliver_begin(v_worker,v_out);
  perform atum.company_email_invitation_deliver_finish(v_worker,v_out,jsonb_build_object('result','sent','messageId',p_message));
end $$;
select pg_temp.sent('b1','d1','seed-feedback-1');
select pg_temp.sent('b2','d2','seed-feedback-2');
select pg_temp.sent('b3','d3','seed-feedback-3');
select atum.company_email_invitation_feedback_record('seed-feedback-1','complaint',now());
select atum.company_email_invitation_feedback_record('seed-feedback-2','bounce_permanent',now());
commit;
