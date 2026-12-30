-- Roll back P3 only before it has admitted or recorded P3 work. Once a combined
-- hold or compute line exists, the historical money evidence is retained and the
-- emergency kill switch is the safe operational rollback.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regclass('atum_private.cloud_compute_billing_predecessors') is null
    or to_regclass('atum_private.cloud_compute_billing_settings') is null
    or to_regprocedure('atum_private.cloud_compute_record(atum.cloud_admission_reservations,integer,uuid,jsonb)') is null
    or (select count(*) from atum_private.cloud_compute_billing_predecessors)<>11 then
    raise exception '0394 rollback refused: migration is not fully applied';end if;
  if exists(select 1 from atum.cloud_admission_reservations where compute_billing_version=1)
    or exists(select 1 from ledger.usage_lines where category='cloud_compute') then
    raise exception '0394 rollback refused: compute admissions or usage evidence exist';end if;
end $guard$;

do $restore_functions$
declare v_name text;v_definition text;
begin
  for v_name,v_definition in
    select object_name,definition from atum_private.cloud_compute_billing_predecessors
    where object_name like '%(%)' order by object_name
  loop execute v_definition;end loop;
end $restore_functions$;

drop function atum_private.cloud_compute_record(atum.cloud_admission_reservations,integer,uuid,jsonb);

do $restore_constraints$
declare v_definition text;
begin
  select definition into v_definition from atum_private.cloud_compute_billing_predecessors
    where object_name='atum.cloud_admission_reservations.compute_funding';
  alter table atum.cloud_admission_reservations drop constraint cloud_admission_reservations_compute_funding_0394;
  execute 'alter table atum.cloud_admission_reservations add constraint cloud_admission_reservations_compute_funding_check '
    ||v_definition;
  select definition into v_definition from atum_private.cloud_compute_billing_predecessors
    where object_name='atum_private.company_funding_reservations.shape';
  alter table atum_private.company_funding_reservations drop constraint company_funding_reservations_shape_0394;
  execute 'alter table atum_private.company_funding_reservations add constraint company_funding_reservations_shape_0323 '
    ||v_definition;
end $restore_constraints$;

alter table atum.cloud_admission_reservations
  drop constraint cloud_admission_reservations_compute_billing_0394,
  drop column compute_billing_version,
  drop column compute_rate_revision,
  drop column compute_ceiling_micro_protons;

alter table ledger.usage_rates disable trigger usage_rate_guard;
delete from ledger.usage_rates where revision='cloud_compute@20261102.1';
alter table ledger.usage_rates enable trigger usage_rate_guard;

drop table atum_private.cloud_compute_billing_settings;
drop table atum_private.cloud_compute_billing_predecessors;

commit;
