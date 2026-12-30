-- Restore the exact pre-0331 behavior: no pet companions and the original
-- three-alias managed catalog. Rollback first so no function depends on the
-- dropped table or the extra alias.
--
-- This deletes every atum_private.pet_companions row (personality, memory and
-- daily counts) for all owners; rollback is destructive by design.
begin;
set local lock_timeout = '5s';

drop trigger if exists account_pets_forget_companion on atum_private.account_pets;
drop trigger if exists account_pets_forget_companion_on_soft_delete on atum_private.account_pets;
drop function if exists atum_private.pet_chat_forget();
drop function if exists atum.pet_chat_turn_settle(uuid,uuid,text,uuid,bigint);
drop function if exists atum.pet_chat_turn_settle(uuid,uuid,uuid,bigint);
drop function if exists atum.pet_chat_turn_begin(uuid,uuid,text);
drop function if exists atum.pet_chat_turn_begin(uuid,uuid);
drop function if exists atum.pet_chat_record(uuid,text,uuid,text,text,jsonb,text);
drop function if exists atum.pet_chat_personality_claim(uuid,text,text);
drop function if exists atum.pet_chat_personality_write(uuid,text,text);
drop function if exists atum.pet_chat_context(uuid,text);
drop function if exists atum_private.pet_chat_view(uuid,text);
drop function if exists atum_private.pet_chat_owns(uuid,text);
drop function if exists atum_private.pet_chat_owner(uuid);
drop table if exists atum_private.pet_companions;
drop function if exists atum_private.valid_pet_chat_action(jsonb);
drop function if exists atum_private.valid_pet_chat_turns(jsonb);

delete from atum.owner_managed_model_aliases where access_alias='pet';
alter table atum.owner_managed_model_aliases
  drop constraint owner_managed_model_aliases_access_alias_check,
  add constraint owner_managed_model_aliases_access_alias_check
    check (access_alias in ('binh-minh','nguyet-thuc','nhat-thuc')),
  drop constraint owner_managed_model_aliases_sort_order_check,
  add constraint owner_managed_model_aliases_sort_order_check
    check (sort_order between 1 and 3);

create or replace function atum.execution_model_options(target_user_id uuid,target_identity_id uuid,
 target_conversation_id text,target_task_id uuid,target_workspace_protected boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
declare task atum_private.managed_execution_tasks%rowtype; pin atum_private.execution_model_pins%rowtype;
 policies jsonb; candidates jsonb; denials jsonb;
begin
 task:=atum_private.authorized_execution_task(target_user_id,target_identity_id,target_conversation_id,target_task_id);
 if task.id is null then return null; end if;
 select * into pin from atum_private.execution_model_pins where task_id=task.id;
 select coalesce(jsonb_agg(model_policy order by case when kind='skill' then 0 else 1 end),'[]'::jsonb) into policies
 from atum_private.protected_catalog_revisions where (kind='skill' and item_id=task.skill_id and revision=task.skill_revision)
   or (kind='agent' and item_id=task.agent_item_id and revision=task.agent_revision);
 select coalesce(jsonb_agg(atum_private.execution_model_candidate(alias) order by alias.access_alias),'[]'::jsonb) into candidates
 from atum.owner_managed_model_aliases alias where alias.enabled
   and atum_private.managed_funding_denial(target_user_id,alias.access_alias) is null
   and (not target_workspace_protected or (alias.provider='openrouter' and alias.provider_route='google-vertex/global'
     and alias.provider_model='google/gemini-2.5-flash'));
 select coalesce(jsonb_object_agg(access_alias,reason),'{}'::jsonb) into denials from (
   select alias.access_alias,case when not alias.enabled then 'managed_model_disabled'
     when atum_private.managed_funding_denial(target_user_id,alias.access_alias) is not null
       then atum_private.managed_funding_denial(target_user_id,alias.access_alias)
     when target_workspace_protected and (alias.provider='openrouter' and alias.provider_route='google-vertex/global'
       and alias.provider_model='google/gemini-2.5-flash') is not true then 'workspace_route_required' end reason
   from atum.owner_managed_model_aliases alias
 ) denied where reason is not null;
 return jsonb_build_object('taskId',task.id,'policies',policies,'candidates',candidates,'denials',denials,
   'pin',case when pin.task_id is null then null else to_jsonb(pin) end);
end;
$$;
revoke all on function atum.execution_model_options(uuid,uuid,text,uuid,boolean) from public,anon,authenticated,service_role;
grant execute on function atum.execution_model_options(uuid,uuid,text,uuid,boolean) to service_role;

commit;
