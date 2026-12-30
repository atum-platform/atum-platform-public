-- 0408 concurrency fixture: COMMITTED rows for the two-session tests in
-- scripts/test-invite-email-delivery-native.sh (disposable local database only). Not a pgTAP file.
-- Every scenario is leased to one worker so the sessions can call begin/finish directly.
--   a  notice,  company C : begin holds the company lock; a directory cancel must wait for it
--   b  notice,  company C : a directory cancel holds the company lock; begin must wait and then refuse
--   c  invite,  company C : a link revoke holds the company lock; begin must wait and then refuse
--   d  invite,  company D : a workspace retirement holds the row; begin must wait and then refuse
--   e  invite,  company C : the link is locked by a transaction that rolls back after finish(rejected)
--   f  invite,  company C : same as e, repaired by the claim sweep instead of a fresh create
begin;
create table public.conc0408(k text primary key,v text not null);
create table public.conc0408_log(seq bigserial primary key,k text not null,t timestamptz not null default clock_timestamp());
create function pg_temp.put(p_k text,p_v text) returns void language sql as $$ insert into public.conc0408 values(p_k,p_v) $$;

select set_config('s.issuer','https://concurrency.test/'||gen_random_uuid(),false);
select set_config('s.owner',atum.matrix_resolve_principal(current_setting('s.issuer'),'01J000000000000000000000C1')->>'principal',false);
select pg_temp.put('owner',current_setting('s.owner'));
insert into atum_private.company_creation_allowlist(principal,note) values(current_setting('s.owner')::uuid,'0408 concurrency');
select pg_temp.put('company',atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Concurrency C'))#>>'{company,id}');
select pg_temp.put('company_d',atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Concurrency D'))#>>'{company,id}');

create function pg_temp.mkuser(n integer) returns text language plpgsql as $$
declare v_ulid text:='01M'||lpad(n::text,23,'0'); v_user text:='@user-'||lpad((n+700)::text,32,'0')||':atumplatform.com'; v_p uuid;
begin
  v_p:=(atum.matrix_resolve_principal(current_setting('s.issuer'),v_ulid)->>'principal')::uuid;
  insert into atum_private.aliases(handle,state,principal,generation,policy_version)
    values('conc_user_'||n,'assigned',v_p,1,1);
  perform atum.matrix_human_user_record(v_p,current_setting('s.issuer'),v_ulid,v_user);
  return v_user;
end $$;
create function pg_temp.invite(p_company text,p_fp text,p_target text) returns uuid language plpgsql as $$
declare v_link uuid:=gen_random_uuid(); v_res jsonb;
begin
  v_res:=atum.company_email_invitation_create(current_setting('s.owner')::uuid,p_company::uuid,gen_random_uuid(),
    decode(repeat(p_fp,32),'hex'),1,p_target,v_link,encode(sha256(v_link::text::bytea),'hex'),
    decode(repeat('ab',40),'hex'),decode(repeat('cd',40),'hex'),'en');
  return (v_res->>'invitationId')::uuid;
end $$;
create function pg_temp.outbox(p_subject uuid) returns uuid language sql as $$
  select id from atum_private.company_email_invitation_outbox where invitation=p_subject or directory_invitation=p_subject
    order by delivery_generation desc limit 1 $$;

select pg_temp.put('a_subject',pg_temp.invite(c.v,'c1',pg_temp.mkuser(1))::text) from public.conc0408 c where c.k='company';
select pg_temp.put('b_subject',pg_temp.invite(c.v,'c2',pg_temp.mkuser(2))::text) from public.conc0408 c where c.k='company';
select pg_temp.put('c_subject',pg_temp.invite(c.v,'c3',null)::text) from public.conc0408 c where c.k='company';
select pg_temp.put('d_subject',pg_temp.invite(c.v,'c4',null)::text) from public.conc0408 c where c.k='company_d';
select pg_temp.put('e_subject',pg_temp.invite(c.v,'c5',null)::text) from public.conc0408 c where c.k='company';
select pg_temp.put('f_subject',pg_temp.invite(c.v,'c6',null)::text) from public.conc0408 c where c.k='company';
select pg_temp.put(split_part(s.k,'_',1)||'_outbox',pg_temp.outbox(s.v::uuid)::text) from public.conc0408 s where s.k like '%\_subject';

select pg_temp.put('worker',gen_random_uuid()::text);
-- Lease exactly the scenario rows: push every other due row out of reach for the duration of this claim.
update atum_private.company_email_invitation_outbox set due_at=clock_timestamp()+interval '1 day'
  where id not in (select v::uuid from public.conc0408 where k like '%\_outbox') and state='queued';
select atum.company_email_invitation_deliver_claim(v::uuid,20) from public.conc0408 where k='worker';
commit;
