-- 0408 rollback fixture: COMMITTED outbox rows in every delivery state, used only by
-- scripts/test-invite-email-delivery-native.sh (disposable local database). Not a pgTAP file.
-- Rows: queued invite, sent invite, failed invite (rejected), failed invite (unconfirmed),
-- post-begin queued invite (in flight), queued notice, cancelled invite.
begin;
select set_config('s.issuer','https://rollback-seed.test/'||gen_random_uuid(),false);
select set_config('s.owner',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J00000000000000000000091')->>'principal',false);
select set_config('s.existing',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J00000000000000000000093')->>'principal',false);
insert into atum_private.aliases(handle,state,principal,generation,policy_version) values
  ('seed_existing','assigned',current_setting('s.existing')::uuid,1,1);
select atum.matrix_human_user_record(current_setting('s.existing')::uuid,current_setting('s.issuer'),
  '01J00000000000000000000093','@user-00000000000000000000000000000093:atumplatform.com');
insert into atum_private.company_creation_allowlist(principal,note) values(current_setting('s.owner')::uuid,'0408 rollback seed');
select set_config('s.company',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Seed Team'))#>>'{company,id}'),false);

create function pg_temp.invite(p_fp text,p_digest text) returns uuid language plpgsql as $$
declare v_link uuid:=gen_random_uuid();
begin
  perform atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
    gen_random_uuid(),decode(repeat(p_fp,32),'hex'),1,null,v_link,repeat(p_digest,32),
    decode(repeat('ab',40),'hex'),decode(repeat('cd',40),'hex'),'en');
  return v_link;
end $$;
select set_config('s.queued',pg_temp.invite('a1','c1')::text,false);
select set_config('s.sent',pg_temp.invite('a2','c2')::text,false);
select set_config('s.rejected',pg_temp.invite('a3','c3')::text,false);
select set_config('s.unconfirmed',pg_temp.invite('a4','c4')::text,false);
select set_config('s.inflight',pg_temp.invite('a5','c5')::text,false);
select set_config('s.cancelled',pg_temp.invite('a6','c6')::text,false);
select atum.company_email_invitation_create(current_setting('s.owner')::uuid,current_setting('s.company')::uuid,
  gen_random_uuid(),decode(repeat('a7',32),'hex'),1,'@user-00000000000000000000000000000093:atumplatform.com',
  gen_random_uuid(),repeat('c7',32),decode(repeat('ef',40),'hex'),decode(repeat('01',40),'hex'),'en');

-- Drive the real worker RPCs for the states that need them.
select set_config('s.worker',gen_random_uuid()::text,false);
update atum_private.company_email_invitation_outbox set due_at=clock_timestamp()-interval '1 second'
  where invitation in (current_setting('s.sent')::uuid,current_setting('s.rejected')::uuid,
    current_setting('s.unconfirmed')::uuid,current_setting('s.inflight')::uuid);
-- Lease only the four rows that need a lifecycle (queued/cancelled/notice stay untouched).
update atum_private.company_email_invitation_outbox set due_at=clock_timestamp()+interval '1 day'
  where invitation in (current_setting('s.queued')::uuid,current_setting('s.cancelled')::uuid)
    or directory_invitation is not null;
select atum.company_email_invitation_deliver_claim(current_setting('s.worker')::uuid,20);
create function pg_temp.outbox_of(p_link text) returns uuid language sql as $$
  select id from atum_private.company_email_invitation_outbox where invitation=p_link::uuid $$;
select atum.company_email_invitation_deliver_begin(current_setting('s.worker')::uuid,pg_temp.outbox_of(current_setting('s.sent')));
select atum.company_email_invitation_deliver_finish(current_setting('s.worker')::uuid,pg_temp.outbox_of(current_setting('s.sent')),
  '{"result":"sent","messageId":"seed-message-1"}');
select atum.company_email_invitation_deliver_begin(current_setting('s.worker')::uuid,pg_temp.outbox_of(current_setting('s.rejected')));
select atum.company_email_invitation_deliver_finish(current_setting('s.worker')::uuid,pg_temp.outbox_of(current_setting('s.rejected')),
  '{"result":"rejected"}');
select atum.company_email_invitation_deliver_begin(current_setting('s.worker')::uuid,pg_temp.outbox_of(current_setting('s.unconfirmed')));
select atum.company_email_invitation_deliver_finish(current_setting('s.worker')::uuid,pg_temp.outbox_of(current_setting('s.unconfirmed')),
  '{"result":"unconfirmed"}');
select atum.company_email_invitation_deliver_begin(current_setting('s.worker')::uuid,pg_temp.outbox_of(current_setting('s.inflight')));
update atum_private.company_email_invitation_outbox set state='cancelled',recipient_ciphertext=null,token_ciphertext=null
  where invitation=current_setting('s.cancelled')::uuid;
commit;
