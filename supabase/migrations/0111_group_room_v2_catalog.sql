-- Room v2 providers retain ordinary/v1 support and must remain selectable.
-- Reuse the existing catalog projection; capability promotion stays manual.
create or replace function atum.group_specialist_catalog()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'specialist', app.slug,
    'display_name', app.display_name,
    'avatar', app.room_avatar,
    'room_supported', coalesce(app.room_context_profile in ('atum.turn-room/1', 'atum.turn-room/2'), false)
  ) order by app.slug), '[]'::jsonb)
  from atum.apps app
  where app.status = 'active' and app.slug not in ('troly', 'legacy');
$$;
