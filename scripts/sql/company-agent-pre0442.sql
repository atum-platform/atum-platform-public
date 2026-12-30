-- A genuinely bound legacy company agent must survive apply/down/reapply unchanged.
do $$
declare owner_id uuid; company_id uuid; controller_id uuid:=gen_random_uuid();
  identity_job atum_private.company_ai_identity_jobs;
begin
  owner_id:=(atum.matrix_resolve_principal('https://fp-upgrade.test','seed-owner')->>'principal')::uuid;
  company_id:=(atum.company_workspace_command_v11(owner_id,'create',null,
    jsonb_build_object('requestId',gen_random_uuid(),'displayName','Seeded legacy company'))#>>'{company,id}')::uuid;
  insert into atum_private.cloud_controllers(id) values(controller_id);
  insert into atum_private.cloud_controller_credentials(controller,digest) values(controller_id,repeat('f',64));
  perform atum.company_ai_assignment_work(controller_id,repeat('f',64),null);
  select * into strict identity_job from atum_private.company_ai_identity_jobs where company=company_id;
  perform atum.company_ai_identity_bound(controller_id,repeat('f',64),company_id,
    identity_job.agent,identity_job.executor,'https://fp-upgrade.test','FPSEED','@fp-seed:matrix.invalid');
end $$;
create table public.fp_legacy_before as select to_jsonb(a) row from atum_private.company_ai_agents a;
do $$ begin
 if not exists(select 1 from public.fp_legacy_before) then raise exception '0442 fixture is empty';end if;
end $$;
