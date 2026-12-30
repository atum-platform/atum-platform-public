-- 0409 concurrency fixture: COMMITTED rows for the two-session tests in scripts/test-company-direct-add-concurrency.sh
-- (disposable local database only). Not a pgTAP file.
begin;
create table public.conc0409(k text primary key,v text not null);
create table public.conc0409_log(seq bigserial primary key,k text not null,t timestamptz not null default clock_timestamp());
create function pg_temp.put(p_k text,p_v text) returns void language sql as $$ insert into public.conc0409 values(p_k,p_v) $$;
select set_config('s.issuer','https://conc-add.test/'||gen_random_uuid(),false);
create function pg_temp.person(p_name text) returns text language plpgsql as $$
declare v_id text;
begin
  v_id:=atum.matrix_resolve_principal(current_setting('s.issuer'),p_name)->>'principal';
  perform atum.matrix_human_user_record(v_id::uuid,current_setting('s.issuer'),p_name,'@'||p_name||':conc.test');
  return v_id;
end $$;
select pg_temp.put('owner',pg_temp.person('owner'));
select pg_temp.put('admin',pg_temp.person('adminp'));
select pg_temp.put('owner2',pg_temp.person('ownertwo'));
select pg_temp.put('t1',pg_temp.person('tone')); select pg_temp.put('t2',pg_temp.person('ttwo'));
select pg_temp.put('t3',pg_temp.person('tthree')); select pg_temp.put('t4',pg_temp.person('tfour'));
select pg_temp.put('t5',pg_temp.person('tfive')); select pg_temp.put('revoking',pg_temp.person('revoking'));
select pg_temp.put('t6',pg_temp.person('tsix')); select pg_temp.put('t7',pg_temp.person('tseven'));
select pg_temp.put('t8',pg_temp.person('teight')); select pg_temp.put('t9',pg_temp.person('tnine'));
-- Handles for the legacy verified-target email branch (it invites through the handle).
insert into atum_private.aliases(handle,state,principal,generation,policy_version)
  select 'conc_'||n,'assigned',(select v::uuid from public.conc0409 where k=n),1,1
  from (values ('t6'),('t7')) as x(n);
insert into atum_private.company_creation_allowlist(principal,note)
  select v::uuid,'0409 concurrency' from public.conc0409 where k in ('owner','owner2');
select pg_temp.put('company',atum.company_workspace_command_v11((select v from public.conc0409 where k='owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Conc C'))#>>'{company,id}');
select pg_temp.put('company_d',atum.company_workspace_command_v11((select v from public.conc0409 where k='owner2')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Conc D'))#>>'{company,id}');
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
  select (select v::uuid from public.conc0409 where k='company'),(select v::uuid from public.conc0409 where k='admin'),'admin','active',
    (select v::uuid from public.conc0409 where k='owner'),clock_timestamp(),1;
insert into atum_private.company_memberships(company,member,role,state,invited_by,admission_epoch)
  select (select v::uuid from public.conc0409 where k='company'),(select v::uuid from public.conc0409 where k='revoking'),'member','revoking',
    (select v::uuid from public.conc0409 where k='owner'),1;
select atum_private.company_member_ref((select v::uuid from public.conc0409 where k='company'),(select v::uuid from public.conc0409 where k='admin'));
commit;
