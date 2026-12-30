-- Fixture for scripts/test-ses-feedback-native.sh: one queued invite in a company named for activation
-- ('SES activation test ...') and one in an ordinary company, ids kept in public.ses_stamp_probe so the harness
-- can run scripts/ses-activation-stamp.sql against both. Disposable local database only. Not a pgTAP file.
begin;
create table public.ses_stamp_probe(label text primary key,company uuid,outbox uuid);
select set_config('s.issuer','https://stamp-seed.test/'||gen_random_uuid(),false);
select set_config('s.owner',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J00000000000000000000097')->>'principal',false);
insert into atum_private.company_creation_allowlist(principal,note) values(current_setting('s.owner')::uuid,'0410 stamp seed');
create function pg_temp.seed(p_label text,p_name text,p_fp text,p_digest text) returns void language plpgsql as $$
declare v_company uuid; v_link uuid:=gen_random_uuid();
begin
  v_company:=(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
    jsonb_build_object('requestId',gen_random_uuid(),'displayName',p_name))#>>'{company,id}')::uuid;
  perform atum.company_email_invitation_create(current_setting('s.owner')::uuid,v_company,gen_random_uuid(),
    decode(repeat(p_fp,32),'hex'),1,null,v_link,repeat(p_digest,32),decode(repeat('ab',40),'hex'),decode(repeat('cd',40),'hex'),'en');
  insert into public.ses_stamp_probe select p_label,v_company,id from atum_private.company_email_invitation_outbox where invitation=v_link;
end $$;
select pg_temp.seed('activation','SES activation test 1','c1','e1');
select pg_temp.seed('real','Acme Real Team','c2','e2');
commit;
