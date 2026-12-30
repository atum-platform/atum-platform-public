\set ON_ERROR_STOP on
do $preflight$
declare collisions bigint;
begin
  if to_regclass('atum_private.company_ai_agents') is null
    or to_regclass('atum_private.company_funding_reservations') is null
    or to_regclass('atum.cloud_admission_reservations') is null
    or to_regclass('atum_private.cloud_model_grants') is null
    or to_regprocedure('atum.company_ai_controller(uuid,text,uuid,text,jsonb)') is null
    or to_regprocedure('atum.company_wallet_v2(uuid,uuid)') is null then
    raise exception '0323 preflight: required 0321/0322 execution predecessors are absent';
  end if;
  if to_regclass('atum_private.company_ai_runs') is not null
    or to_regprocedure('atum.company_ai_intake(uuid,text,jsonb,jsonb)') is not null
    or exists(select 1 from information_schema.columns where table_schema='atum'
      and table_name='cloud_admission_reservations' and column_name='company_task') then
    raise exception '0323 preflight: already applied or partial state';
  end if;
  select count(*) into collisions from atum_private.company_funding_reservations r
    join atum.cloud_admission_reservations a on a.id=r.id;
  if collisions<>0 then
    raise exception '0323 preflight: % legacy company/admission identifiers collide',collisions;
  end if;
  if exists(select 1 from atum.cloud_admission_reservations where funding not in ('trial','wallet'))
    or exists(select 1 from atum_private.cloud_model_grants where funding not in ('trial','wallet')) then
    raise exception '0323 preflight: an unknown funding discriminator already exists';
  end if;
end
$preflight$;
select 'CLOUD_COMPANY_AI_EXECUTION_PREFLIGHT_OK migration=0323 collisions=0';
