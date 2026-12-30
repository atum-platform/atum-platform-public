-- Roll back 0368 only before a welcome/2 company exists. Random channels are
-- ordinary user-visible channels and are intentionally preserved; reapply
-- recognizes them by name and restores their private onboarding marker.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regclass('atum_private.company_onboarding_welcomes') is null
    or to_regprocedure('atum_private.company_board_welcome_seed_pre_0368(uuid)') is null
    or to_regprocedure('atum_private.company_channel_default_admission_pre_0368()') is null
    or to_regprocedure('atum.company_channel_command_pre_0278_pre_0368(uuid,text,uuid,uuid,jsonb)') is null
    or not exists(select 1 from information_schema.columns where table_schema='atum_private'
      and table_name='company_workspaces' and column_name='onboarding_seed_version')
    or not exists(select 1 from information_schema.columns where table_schema='atum_private'
      and table_name='company_workspaces' and column_name='onboarding_locale')
  then raise exception '0368 rollback refused: migration is absent or partial';end if;
  if exists(select 1 from atum_private.company_workspaces where onboarding_seed_version=2)
    or exists(select 1 from atum_private.company_onboarding_welcomes)
  then raise exception '0368 rollback refused: durable welcome/2 company state exists';end if;
end
$guard$;

drop trigger company_onboarding_welcome_suppress on atum_private.company_ai_agents;
drop trigger company_onboarding_channel_insert on atum_private.company_channels;
drop trigger company_onboarding_before_insert on atum_private.company_workspaces;
drop trigger company_board_welcome_seed on atum_private.company_boards;
drop trigger company_channel_default_admission on atum_private.company_memberships;
drop trigger company_channel_new_default_admission on atum_private.company_channels;

drop function atum.company_onboarding_welcome_commit(uuid,text,jsonb);
drop function atum.company_onboarding_welcome_work(uuid,text,uuid);
drop function atum_private.company_onboarding_welcome_suppress();
drop function atum_private.company_onboarding_welcome_ready(uuid);
drop function atum_private.company_onboarding_channel_insert();
drop table atum_private.company_onboarding_welcomes;

drop function atum_private.company_board_welcome_seed(uuid);
drop function atum_private.company_board_welcome_copy(text,text);
drop function atum_private.company_board_welcome_locale(uuid);
alter function atum_private.company_board_welcome_seed_pre_0368(uuid)
  rename to company_board_welcome_seed;
alter function atum_private.company_board_welcome_copy_pre_0368(text,text)
  rename to company_board_welcome_copy;
alter function atum_private.company_board_welcome_locale_pre_0368(uuid)
  rename to company_board_welcome_locale;
create trigger company_board_welcome_seed
after insert on atum_private.company_boards for each row
execute function atum_private.company_board_welcome_seed_trigger();

drop function atum_private.company_channel_default_admission();
drop function atum_private.company_channel_new_default_admission();
alter function atum_private.company_channel_default_admission_pre_0368()
  rename to company_channel_default_admission;
alter function atum_private.company_channel_new_default_admission_pre_0368()
  rename to company_channel_new_default_admission;
create trigger company_channel_default_admission
after insert or update of state,admission_epoch on atum_private.company_memberships
for each row execute function atum_private.company_channel_default_admission();
create trigger company_channel_new_default_admission
after insert on atum_private.company_channels
for each row execute function atum_private.company_channel_new_default_admission();

drop function atum_private.company_onboarding_random_channel(uuid);
drop function atum_private.company_onboarding_random_channel_id(uuid);
drop function atum.company_channel_command_pre_0278(uuid,text,uuid,uuid,jsonb);
alter function atum.company_channel_command_pre_0278_pre_0368(uuid,text,uuid,uuid,jsonb)
  rename to company_channel_command_pre_0278;
create or replace function atum_private.company_channel_capacity_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform 1 from atum_private.company_workspaces where principal=new.company for update;
  if (select count(*) from atum_private.company_channels where company=new.company)>=100 then
    raise exception 'channel_limit_reached' using errcode='PT409';
  end if;
  return new;
end $$;
drop index atum_private.company_channels_one_onboarding_random;
alter table atum_private.company_channels drop column onboarding_role;

drop function atum_private.company_onboarding_before_insert();
drop function atum_private.company_onboarding_creator_locale(uuid);
drop function atum_private.company_onboarding_locale_normalize(text);
alter table atum_private.company_workspaces
  drop constraint company_workspaces_onboarding_seed_version_check,
  drop constraint company_workspaces_onboarding_locale_check,
  drop column onboarding_seed_version,
  drop column onboarding_locale;

revoke all on function
  atum_private.company_board_welcome_locale(uuid),
  atum_private.company_board_welcome_copy(text,text),
  atum_private.company_board_welcome_seed(uuid),
  atum_private.company_channel_default_admission(),
  atum_private.company_channel_new_default_admission()
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

commit;
