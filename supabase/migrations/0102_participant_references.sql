-- Existing entity IDs and a flat display snapshot. No new tables, grants,
-- membership kinds, identity backfill, or relationship lifecycle changes.
-- Preserve original reply acceptance locks, checks, deduplication and triggers.

create or replace function atum.persist_addressed_turn_reply(target_job_id uuid,target_lease_token uuid,target_reply_id uuid,reply_text text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare job atum.addressed_turn_jobs%rowtype; reply_id uuid; reason text; identity jsonb;
begin
  job:=atum_private.lock_addressed_job(target_job_id);
  if job.id is null then return null; end if;
  if job.status='completed' then return jsonb_build_object('state','completed','reply_id',job.terminal_reply_id,'deduplicated',true); end if;
  if job.status<>'processing' or job.lease_token is distinct from target_lease_token or job.lease_expires_at<=clock_timestamp() then return null; end if;
  reason:=atum_private.addressed_job_revocation_reason(job);
  if reason is not null then
    update atum.addressed_turn_jobs set status='dead_lettered',lease_token=null,lease_expires_at=null,
      last_error_code=reason,updated_at=now() where id=job.id;
    return jsonb_build_object('state','dead_lettered','error_code',reason);
  end if;
  if target_reply_id is null or reply_text is null or char_length(btrim(reply_text)) not between 1 and 50000 then
    raise exception 'invalid_reply' using errcode='22023';
  end if;
  identity:=case when job.target_type='assistant' then
    jsonb_build_object('assistant_of',job.user_id,'assistant_identity',jsonb_build_object('id',job.assistant_id,
      'owner_user_id',job.user_id,'display_name',job.display_name,'avatar',job.avatar,'avatar_url',job.avatar_url,'revision',job.target_revision))
    else jsonb_build_object('specialist_identity',jsonb_build_object('specialist',job.specialist_id,
      'display_name',job.display_name,'avatar',job.avatar,'avatar_url',job.avatar_url,'revision',job.target_revision)) end;
  identity:=identity||jsonb_build_object('participant',jsonb_strip_nulls(jsonb_build_object(
    'kind',case when job.target_type='assistant' then 'assistant' else 'app' end,
    'id',coalesce(job.assistant_id,job.app_id),'owner_user_id',job.user_id,
    'display_name',job.display_name,'avatar_url',job.avatar_url,
    'owner_display_name',(select h.display_name from atum.handles h where h.user_id=job.user_id))));
  insert into atum.messages(id,conversation_id,sender_type,sender_id,content,reply_to_message_id,metadata)
    values(target_reply_id,job.conversation_id,job.target_type::atum.message_sender_type,coalesce(job.assistant_id::text,job.specialist_id),btrim(reply_text),job.source_message_id,
      jsonb_build_object('addressed_job_id',job.id,'mention_job_id',job.id,'mention_message_id',job.source_message_id,
        'turn_id',job.source_message_id,'dispatch_job_id',job.id)||identity) returning id into reply_id;
  update atum.addressed_turn_jobs set status='completed',terminal_reply_id=reply_id,lease_token=null,lease_expires_at=null,
    completed_at=now(),updated_at=now(),last_error_code=null where id=job.id;
  return jsonb_build_object('state','completed','reply_id',reply_id,'deduplicated',false);
end; $$;

create or replace function atum.persist_private_advisory_turn_reply(target_job_id uuid,target_lease_token uuid,target_reply_id uuid,reply_text text,resource_refs jsonb default '[]'::jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare job atum.private_advisory_turn_jobs%rowtype; sender text; room_id uuid; participant jsonb;
begin
  -- Persist inserts a message whose safety/context triggers lock the room.
  -- Lock it first so concurrent Stop/remove cannot form a job/room cycle.
  select conversation_id into room_id from atum.private_advisory_turn_jobs where id=target_job_id;
  if not found then return null; end if;
  perform atum.lock_group_conversation(room_id);
  select * into job from atum.private_advisory_turn_jobs where id=target_job_id for update;
  if not found then return null; end if;
  if job.status='completed' then return jsonb_build_object('state','completed','reply_id',job.terminal_reply_id,'deduplicated',true); end if;
  if job.status<>'running' or job.lease_token is distinct from target_lease_token or job.lease_expires_at<=clock_timestamp() then return null; end if;
  if target_reply_id is null or reply_text is null or char_length(btrim(reply_text)) not between 1 and 50000 then raise exception 'invalid_reply' using errcode='22023'; end if;
  if resource_refs is null or jsonb_typeof(resource_refs)<>'array' or jsonb_array_length(resource_refs)>16 then raise exception 'invalid_resource_refs' using errcode='22023'; end if;
  if exists(select 1 from jsonb_array_elements(resource_refs) reference where jsonb_typeof(reference.value)<>'object'
    or jsonb_typeof(reference.value->'kind') is distinct from 'string' or reference.value->>'kind'<>'artifact'
    or jsonb_typeof(reference.value->'resource_id') is distinct from 'string' or char_length(reference.value->>'resource_id') not between 1 and 200
    or jsonb_typeof(reference.value->'type') is distinct from 'string' or char_length(reference.value->>'type') not between 1 and 100
    or jsonb_typeof(reference.value->'title') is distinct from 'string' or char_length(reference.value->>'title') not between 1 and 500
    or jsonb_typeof(reference.value->'status') is distinct from 'string' or reference.value->>'status' not in ('generating','ready')) then raise exception 'invalid_resource_ref' using errcode='22023'; end if;
  if (select count(*)<>count(distinct reference.value->>'resource_id') from jsonb_array_elements(resource_refs) reference) then raise exception 'duplicate_resource_ref' using errcode='22023'; end if;
  sender:=coalesce(job.specialist_id,job.assistant_id::text);
  -- Acceptance-time display only. Safety triggers still revalidate the frozen
  -- request, source actor, audience and live relationship before insertion.
  select jsonb_strip_nulls(jsonb_build_object(
    'kind',case when job.target_type='assistant' then 'assistant' else 'app' end,
    'id',coalesce(job.assistant_id,job.app_id),'owner_user_id',job.owner_user_id,
    'display_name',coalesce(a.display_name,app.display_name,job.specialist_id),
    'avatar_url',a.avatar_url,'owner_display_name',h.display_name)) into participant
    from atum.handles h
    left join atum.assistants a on a.id=job.assistant_id and a.owner_user_id=job.owner_user_id
    left join atum.apps app on app.id=job.app_id
    where h.user_id=job.owner_user_id;
  insert into atum.messages(id,conversation_id,sender_type,sender_id,content,reply_to_message_id,metadata)
    values(target_reply_id,job.conversation_id,job.target_type::atum.message_sender_type,sender,btrim(reply_text),job.source_message_id,jsonb_build_object('private_advisory_job_id',job.id,'turn_id',job.id,'resource_refs',resource_refs,'participant',participant));
  update atum.private_advisory_turn_jobs set status='completed',terminal_reply_id=target_reply_id,lease_token=null,lease_expires_at=null,updated_at=clock_timestamp() where id=job.id;
  update atum.private_advisory_rounds r set status='completed',completed_at=clock_timestamp() where r.id=job.round_id and not exists(select 1 from atum.private_advisory_turn_jobs j where j.round_id=r.id and j.status in ('queued','running'));
  return jsonb_build_object('state','completed','reply_id',target_reply_id,'deduplicated',false);
end; $$;


-- Extend the existing projection chain; never expose installation/subject/epoch.
alter function atum.desktop_message_metadata_json(jsonb) rename to desktop_message_metadata_0100_json;
create function atum.desktop_message_metadata_json(source jsonb)
returns jsonb language sql immutable set search_path='' as $$
  select nullif(coalesce(atum.desktop_message_metadata_0100_json(source),'{}'::jsonb)
    || case when jsonb_typeof(source->'participant')='object'
      and source->'participant'->>'kind' in ('user','assistant','app')
      and source->'participant'->>'id' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      and jsonb_typeof(source->'participant'->'display_name')='string'
      and char_length(btrim(source->'participant'->>'display_name')) between 1 and 256
      and (source->'participant'->>'kind'='user' or source->'participant'->>'owner_user_id' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
    then jsonb_build_object('participant',(select coalesce(jsonb_object_agg(key,value),'{}'::jsonb)
      from jsonb_each(source->'participant') where jsonb_typeof(value)='string'
        and ((key in ('kind','id','display_name') and char_length(value#>>'{}')<=256)
          or (key in ('owner_user_id','owner_display_name') and source->'participant'->>'kind'<>'user' and char_length(value#>>'{}') between 1 and 256)
          or (key='avatar_url' and char_length(value#>>'{}')<=2048 and value#>>'{}' ~ '^https://[^/@]+(/|$)'))))
    else '{}'::jsonb end,'{}'::jsonb);
$$;

revoke all on function atum.desktop_message_metadata_0100_json(jsonb),
  atum.desktop_message_metadata_json(jsonb),
  atum.persist_addressed_turn_reply(uuid,uuid,uuid,text),
  atum.persist_private_advisory_turn_reply(uuid,uuid,uuid,text,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function atum.desktop_message_metadata_json(jsonb),
  atum.persist_addressed_turn_reply(uuid,uuid,uuid,text),
  atum.persist_private_advisory_turn_reply(uuid,uuid,uuid,text,jsonb) to service_role;
