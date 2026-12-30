-- Extend existing group creation. Titles remain ordinary nonempty strings;
-- identity comes from live membership, never from a display name or title.

create function atum_private.group_roster_key(room_id uuid)
returns jsonb language sql stable set search_path='' as $$
 select jsonb_build_object(
   'context',c.context_mode,
   'humans',coalesce((select jsonb_agg(p.user_id order by p.user_id)
     from atum.conversation_participants p where p.conversation_id=c.id
       and p.participant_type='user' and p.left_at is null),'[]'::jsonb),
   'apps',case when c.context_mode='private_advisory' then
     coalesce((select jsonb_agg(a.specialist_id order by a.specialist_id)
       from atum.private_advisory_advisors a where a.conversation_id=c.id
         and a.target_type='specialist' and a.removed_at is null),'[]'::jsonb)
     else coalesce((select jsonb_agg(p.specialist order by p.specialist)
       from atum.conversation_participants p where p.conversation_id=c.id
         and p.participant_type='specialist' and p.left_at is null),'[]'::jsonb) end,
   'agents',case when c.context_mode='private_advisory' then
     coalesce((select jsonb_agg(a.assistant_id order by a.assistant_id)
       from atum.private_advisory_advisors a where a.conversation_id=c.id
         and a.target_type='assistant' and a.removed_at is null),'[]'::jsonb)
     else coalesce((select jsonb_agg(p.assistant_id order by p.assistant_id)
       from atum.conversation_participants p where p.conversation_id=c.id
         and p.participant_type='assistant' and p.left_at is null),'[]'::jsonb) end)
 from atum.conversations c where c.id=room_id;
$$;

create function atum_private.find_existing_group(actor uuid, context atum.conversation_context_mode,
 humans uuid[], apps text[], agents uuid[])
returns jsonb language plpgsql set search_path='' as $$
declare roster jsonb; candidate uuid;
begin
 -- Private helper: service entrypoints supply the complete roster only.
 if humans is null or apps is null or agents is null
   or array_position(humans,null) is not null or array_position(apps,null) is not null
   or array_position(agents,null) is not null
   or exists(select 1 from unnest(apps) x where x !~ '^[a-z][a-z0-9-]{0,63}$')
   or cardinality(humans)<>(select count(distinct x) from unnest(humans) x)
   or cardinality(apps)<>(select count(distinct x) from unnest(apps) x)
   or cardinality(agents)<>(select count(distinct x) from unnest(agents) x)
   or not actor=any(humans)
   or (context='private_advisory' and (cardinality(humans)<>1 or cardinality(apps)+cardinality(agents) not between 1 and 8))
   or (context in ('ordinary','shared_group') and (cardinality(humans) not between 2 and 32
     or cardinality(apps)>4 or cardinality(agents)>4))
   or (context='ordinary' and cardinality(agents)<>0)
   then raise exception 'invalid_request' using errcode='22023'; end if;
 perform atum.group_assert_actor(actor);
 roster:=jsonb_build_object('context',context,
   'humans',(select jsonb_agg(x order by x) from unnest(humans) x),
   'apps',coalesce((select jsonb_agg(x order by x) from unnest(apps) x),'[]'::jsonb),
   'agents',coalesce((select jsonb_agg(x order by x) from unnest(agents) x),'[]'::jsonb));
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('atum.group-create:'||roster::text,0));
 for candidate in select c.id from atum.conversation_participants p
   join atum.conversations c on c.id=p.conversation_id
   where p.user_id=actor and p.participant_type='user' and p.left_at is null
     and c.kind='group' and c.context_mode=context and c.retired_at is null
     and atum_private.group_roster_key(c.id)=roster
   order by c.created_at,c.id
 loop
   perform atum.lock_group_conversation(candidate);
   -- The roster or retirement may have changed while waiting for its lock.
   if exists(select 1 from atum.conversations c where c.id=candidate and c.retired_at is null
     and atum.is_active_conversation_member(actor,c.id)
     and atum_private.group_roster_key(c.id)=roster) then
     return jsonb_build_object('conversation_id',candidate,
       'event_id',(select e.id from atum.conversation_membership_events e
         where e.conversation_id=candidate and e.kind='created' order by e.created_at,e.id limit 1),
       'audience_revision',(select c.audience_revision from atum.conversations c where c.id=candidate),
       'replayed',false,'reused',true);
   end if;
 end loop;
 return null;
end; $$;

create function atum_private.group_default_title(humans uuid[], apps text[], agents uuid[])
returns text language sql stable set search_path='' as $$
 select btrim(case when char_length(names)>80 then left(names,79)||'…' else names end)
 from (select string_agg(display_name,', ' order by kind,display_name,id) as names from (
   select 0 as kind,h.user_id::text as id,h.display_name from atum.handles h where h.user_id=any(humans)
   union all select 1,app.id::text,app.display_name from atum.apps app where app.slug=any(apps)
   union all select 2,a.id::text,a.display_name from atum.assistants a where a.id=any(agents)
 ) members) roster;
$$;

revoke all on function atum_private.group_roster_key(uuid),
 atum_private.find_existing_group(uuid,atum.conversation_context_mode,uuid[],text[],uuid[]),
 atum_private.group_default_title(uuid[],text[],uuid[]) from public,anon,authenticated,service_role;

-- One additive outer operation composes the existing admission/creation RPCs.
-- Only new clients negotiate this behavior; legacy operation fingerprints and
-- nested create calls remain unchanged.
create function atum.ensure_group_conversation(actor_user_id uuid, requested_title text,
 member_user_ids uuid[], specialist_ids text[], assistant_ids uuid[],
 requested_context atum.conversation_context_mode, client_operation_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare request_body jsonb; result jsonb; stored_title text; advisors jsonb; humans uuid[];
begin
 if requested_context is null or requested_context not in ('ordinary','shared_group','private_advisory')
   or char_length(btrim(coalesce(requested_title,'')))>80
   or member_user_ids is null or array_position(member_user_ids,actor_user_id) is not null
   or (requested_context='private_advisory' and cardinality(member_user_ids)<>0)
   then raise exception 'invalid_request' using errcode='22023'; end if;
 perform atum.group_assert_actor(actor_user_id);
 request_body:=jsonb_build_object('title',requested_title,'members',member_user_ids,
   'apps',specialist_ids,'agents',assistant_ids,'context_mode',requested_context);
 result:=atum.group_operation_replay(actor_user_id,client_operation_id,'ensure_group',request_body);
 if result is not null then return result; end if;
 if requested_context='private_advisory' then
   if not coalesce((select enabled from atum_private.private_advisory_runtime_settings where singleton),false)
     then raise exception 'private_advisory_disabled' using errcode='55000'; end if;
 else
   if not coalesce((select creation_enabled from atum_private.group_runtime_settings where singleton),false)
     then raise exception 'group_creation_disabled' using errcode='55000'; end if;
   if requested_context='shared_group' and not coalesce((select shared_agents_enabled and addressing_enabled
     from atum_private.group_runtime_settings where singleton),false)
     then raise exception 'feature_unavailable' using errcode='55000'; end if;
 end if;
 humans:=array_prepend(actor_user_id,member_user_ids);
 -- Lock order: operation -> roster -> existing room -> admission pair locks.
 -- Existing room mutations never acquire the roster lock. Do not call this
 -- outer operation from a lower-level create or while holding a room lock.
 result:=atum_private.find_existing_group(actor_user_id,requested_context,humans,specialist_ids,assistant_ids);
 -- Reopening an existing membership needs no new contact edge, but a blocked
 -- pair must not become a successful group-create operation.
 if exists(select 1 from unnest(humans) a cross join unnest(humans) b
   where a<b and atum.is_blocked_between(a,b)) then
   raise exception 'group_admission_blocked' using errcode='42501';
 end if;
 if result is null then
   -- Name derivation follows replay and reuse: changing a member's name cannot
   -- change a frozen request fingerprint or rename an existing conversation.
   stored_title:=coalesce(nullif(btrim(requested_title),''),
     atum_private.group_default_title(humans,specialist_ids,assistant_ids));
   if requested_context='private_advisory' then
     select coalesce(jsonb_agg(target order by kind,ordinal),'[]'::jsonb) into advisors from (
       select 0 as kind,ordinal,jsonb_build_object('target',jsonb_build_object('type','specialist','id',slug)) as target
         from unnest(specialist_ids) with ordinality as app(slug,ordinal)
       union all
       select 1,ordinal,jsonb_build_object('target',jsonb_build_object('type','assistant','id',id))
         from unnest(assistant_ids) with ordinality as agent(id,ordinal)
     ) members;
     result:=atum.create_private_advisory_conversation(actor_user_id,stored_title,advisors,gen_random_uuid());
   elsif requested_context='shared_group' then
     result:=atum.create_shared_group(actor_user_id,stored_title,member_user_ids,specialist_ids,assistant_ids,gen_random_uuid());
   else
     result:=atum.create_group_with_specialists(actor_user_id,stored_title,member_user_ids,specialist_ids,gen_random_uuid());
   end if;
   result:=result||jsonb_build_object('reused',false);
 end if;
 return atum.group_operation_commit(actor_user_id,client_operation_id,'ensure_group',request_body,result);
end; $$;
revoke all on function atum.ensure_group_conversation(uuid,text,uuid[],text[],uuid[],atum.conversation_context_mode,uuid)
 from public,anon,authenticated,service_role;
grant execute on function atum.ensure_group_conversation(uuid,text,uuid[],text[],uuid[],atum.conversation_context_mode,uuid) to service_role;
