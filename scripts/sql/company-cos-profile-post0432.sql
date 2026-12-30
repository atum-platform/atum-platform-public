create table public.cos_profile_post as select a.company,a.agent,a.display_name,
 (select count(*) from atum_private.company_onboarding_welcomes where company=a.company) welcomes,
 (select count(*) from atum_private.company_private_cos_greetings where company=a.company) greetings,
 (select state from atum_private.company_onboarding_welcomes where company=a.company) welcome_state,atum_private.company_onboarding_welcome_ready(a.company) welcome_publishable
 from atum_private.company_ai_agents a;
grant select on public.cos_profile_post to service_role;

-- New-company path also executes as service_role; inspect only synthetic fixture state as setup owner.
set role service_role;
select set_config('cos.fresh',atum.company_workspace_command_v11((select value::uuid from public.cos_profile_fixture where key='owner'),
 'create',null,jsonb_build_object('requestId',gen_random_uuid(),'displayName','CARD Co'))#>>'{company,id}',false);
reset role;
create table public.cos_profile_fresh as select w.principal company,w.onboarding_locale,welcome.body,
 exists(select 1 from atum_private.company_board_cards c,jsonb_array_elements(c.checklist) item
 where c.company=w.principal and item->>'text' like '%@CARD Co CoS%') named_checklist
 from atum_private.company_workspaces w join atum_private.company_onboarding_welcomes welcome on welcome.company=w.principal
 where w.principal=current_setting('cos.fresh')::uuid;
grant select on public.cos_profile_fresh to service_role;

-- Native server creation with maximal company name and a 255-character creator MXID.
create temp table cos_long_companies(locale text,company uuid);
-- Insert through real workspace triggers; locale is the already captured creator locale.
do $$ declare v_company uuid;v_locale text;v_owner uuid;v_issuer text;begin
 select value::uuid into v_owner from public.cos_profile_fixture where key='owner';
 select issuer into v_issuer from atum_private.human_matrix_users where principal=v_owner limit 1;
 v_owner:=(atum.matrix_resolve_principal(v_issuer,'COSLONGOWNER')->>'principal')::uuid;
 perform atum.matrix_human_user_record(v_owner,v_issuer,'COSLONGOWNER','@'||repeat('x',239)||':matrix.invalid');
 foreach v_locale in array array['en','vi','ja','zh','zh-hant'] loop
  insert into atum.principals(kind) values('organization') returning id into v_company;
  insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,owner,onboarding_locale)
   values(v_company,v_issuer,repeat('界',120),v_owner,v_owner,v_locale);
  insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
   values(v_company,v_owner,'admin','active',v_owner,clock_timestamp(),1);
  -- The normal channel command fires the exact same onboarding insertion trigger.
  insert into atum_private.company_channels(id,company,display_name,state,created_by,system_key)
   values(gen_random_uuid(),v_company,'general','active',v_owner,'default');
  insert into cos_long_companies values(v_locale,v_company);
 end loop;
end $$;
create table public.cos_profile_long_welcomes as select w.display_name company_name,h.matrix_user creator_id,
 c.locale,welcome.body from cos_long_companies c join atum_private.company_workspaces w on w.principal=c.company
 join atum_private.company_onboarding_welcomes welcome on welcome.company=c.company
 join atum_private.human_matrix_users h on h.principal=w.created_by and h.issuer=w.issuer;
grant select on public.cos_profile_long_welcomes to service_role;
