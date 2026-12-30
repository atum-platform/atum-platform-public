-- Registry avatars use '' for the initial-letter fallback. The shared group
-- wire contract represents an absent optional avatar by omitting the field.
-- Normalize only this projection; retain the registry's existing stored value.
create or replace function atum.shared_group_agent_json(actor uuid,target uuid,member_epoch bigint default 1) returns jsonb
language sql stable security definer set search_path='' as $$
 select jsonb_strip_nulls(jsonb_build_object('assistant_id',a.id,'display_name',a.display_name,'avatar',nullif(a.avatar,''),
  'avatar_url',a.avatar_url,'owner_user_id',a.owner_user_id,'owner_display_name',h.display_name,
  'membership_epoch',member_epoch,'availability',atum.shared_group_agent_availability(actor,a.id)))
 from atum.assistants a left join atum.handles h on h.user_id=a.owner_user_id where a.id=target;
$$;
