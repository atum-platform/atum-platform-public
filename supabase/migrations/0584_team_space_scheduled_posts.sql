begin;

create table atum_private.team_space_scheduled_posts (
  id uuid primary key default gen_random_uuid(),
  transaction_id uuid not null unique default gen_random_uuid(),
  company uuid not null references atum_private.company_workspaces(principal),
  author uuid not null references atum.principals(id),
  target_kind text not null check (target_kind in ('channel','conversation')),
  target uuid not null,
  room text not null,
  sender text not null,
  membership_epoch bigint not null,
  admission_generation bigint not null,
  revision integer not null default 1,
  content jsonb not null,
  send_at timestamptz not null,
  next_attempt timestamptz not null,
  attempts integer not null default 0,
  state text not null default 'scheduled' check (state in ('scheduled','sending','sent','cancelled','failed')),
  lease uuid,
  lease_until timestamptz,
  event_id text,
  failure text check (failure in ('destination_unavailable','posting_denied','encrypted_room','thread_unavailable','expired')),
  check ((state='sent')=(event_id is not null)),
  check ((state='failed')=(failure is not null))
);
create index team_space_scheduled_due on atum_private.team_space_scheduled_posts(next_attempt,id)
  where state in ('scheduled','sending');
create index team_space_scheduled_author on atum_private.team_space_scheduled_posts(company,author,send_at,id);
alter table atum_private.team_space_scheduled_posts enable row level security;

create table atum_private.team_space_scheduled_requests (
  request_id uuid primary key,
  company uuid not null,
  author uuid not null,
  post uuid not null references atum_private.team_space_scheduled_posts(id),
  action text not null,
  input jsonb not null
);
alter table atum_private.team_space_scheduled_requests enable row level security;
revoke all on atum_private.team_space_scheduled_posts,atum_private.team_space_scheduled_requests
  from public,anon,authenticated,service_role;

create function atum_private.team_space_scheduled_destination(p_actor uuid,p_company uuid,p_kind text,p_target uuid)
returns table(room text,sender text,membership_epoch bigint,admission_generation bigint)
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select dest.room,hu.matrix_user,m.admission_epoch,dest.admission_generation
  from atum_private.company_workspaces w
  join atum_private.company_memberships m on m.company=w.principal and m.member=p_actor and m.state='active'
  join atum.principals h on h.id=m.member and h.kind='human' and h.state='active'
  join atum_private.human_matrix_users hu on hu.principal=m.member and hu.issuer=w.issuer
  join lateral (
    select r.room,a.generation admission_generation
    from atum_private.company_channel_rooms r join atum_private.company_channel_admissions a
      on (a.company,a.channel)=(r.company,r.channel) and a.member=p_actor
    where p_kind='channel' and (r.company,r.channel)=(p_company,p_target)
      and a.membership_epoch=m.admission_epoch and a.state='active'
      and atum_private.team_space_can_post(p_actor,p_company,p_target)
    union all
    select r.room,0::bigint from atum_private.company_conversation_rooms r
    join atum_private.company_conversations c on (c.company,c.id)=(r.company,r.conversation)
    where p_kind='conversation' and (r.company,r.conversation)=(p_company,p_target)
      and c.state='active' and c.converted_at is null
      and atum_private.company_conversation_audience(p_actor,p_company,p_target)
  ) dest on dest.room is not null
  where w.principal=p_company and w.retired_at is null
$$;

create function atum_private.team_space_scheduled_projection(s atum_private.team_space_scheduled_posts)
returns jsonb language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('id',s.id,'targetKind',s.target_kind,'targetId',s.target,
    'revision',s.revision,'sendAt',s.send_at,'state',s.state,'eventId',s.event_id,'failure',s.failure,
    'content',s.content)
$$;

create function atum.team_space_scheduled_command(p_actor uuid,p_company uuid,p_action text,p_id uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.team_space_scheduled_posts; j atum_private.team_space_scheduled_requests;
  dest record; rid uuid; due_at timestamptz; kind text; target_id uuid; msg jsonb;
begin
  if p_action='list' then
    perform atum_private.company_role_v13(p_actor,p_company);
    return coalesce((select jsonb_agg(atum_private.team_space_scheduled_projection(rows) order by send_at,id)
      from (select entry.* from atum_private.team_space_scheduled_posts entry
        where entry.company=p_company and entry.author=p_actor and entry.state in ('scheduled','sending','failed')
        order by entry.send_at,entry.id limit 100) rows),'[]');
  end if;
  if p_action not in ('create','edit','cancel') or jsonb_typeof(p_input) is distinct from 'object'
    or coalesce(p_input->>'requestId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or (p_id is null)<>(p_action='create') then raise exception 'matrix_invalid'; end if;
  rid:=(p_input->>'requestId')::uuid;
  perform pg_advisory_xact_lock(hashtextextended('team-space-scheduled:'||rid::text,582));
  perform 1 from atum_private.company_workspaces where principal=p_company and retired_at is null for update;
  perform atum_private.company_role_v13(p_actor,p_company);
  select * into j from atum_private.team_space_scheduled_requests where request_id=rid;
  if found then
    if (j.company,j.author,j.action,j.input) is distinct from (p_company,p_actor,p_action,to_jsonb(encode(extensions.digest(p_input::text,'sha256'),'hex')))
      or (p_id is not null and j.post<>p_id) then raise exception 'request_conflict' using errcode='PT409'; end if;
    select * into strict s from atum_private.team_space_scheduled_posts where id=j.post;
    return atum_private.team_space_scheduled_projection(s)||jsonb_build_object('replayed',true);
  end if;
  if p_action<>'create' then
    select * into s from atum_private.team_space_scheduled_posts where id=p_id and company=p_company and author=p_actor for update;
    if not found then raise exception 'matrix_not_found'; end if;
    if s.state not in ('scheduled','failed') or s.revision::text is distinct from p_input->>'expectedRevision' then
      raise exception 'scheduled_conflict' using errcode='PT409';
    end if;
  end if;
  if p_action='cancel' then
    update atum_private.team_space_scheduled_posts set state='cancelled',revision=revision+1,content='{}',failure=null
      where id=s.id returning * into s;
  else
    due_at:=(p_input->>'sendAt')::timestamptz;
    msg:=p_input->'content';
    if due_at is null or due_at<=clock_timestamp() or due_at>clock_timestamp()+interval '365 days'
      or jsonb_typeof(msg) is distinct from 'object' or jsonb_typeof(msg->'body') is distinct from 'string'
      or length(btrim(msg->>'body'))=0 or octet_length(msg::text)>48000 or msg->>'msgtype' is distinct from 'm.text'
      then raise exception 'matrix_invalid'; end if;
    kind:=case when p_action='create' then p_input->>'targetKind' else s.target_kind end;
    target_id:=case when p_action='create' then (p_input->>'targetId')::uuid else s.target end;
    select * into dest from atum_private.team_space_scheduled_destination(p_actor,p_company,kind,target_id);
    if not found then raise exception 'matrix_denied'; end if;
    if p_action='create' then
      if (select count(*) from atum_private.team_space_scheduled_posts
          where company=p_company and author=p_actor and state in ('scheduled','sending','failed'))>=100 then
        raise exception 'scheduled_limit' using errcode='PT409';
      end if;
      insert into atum_private.team_space_scheduled_posts(company,author,target_kind,target,room,sender,
        membership_epoch,admission_generation,send_at,next_attempt,content)
      values (p_company,p_actor,kind,target_id,dest.room,dest.sender,dest.membership_epoch,dest.admission_generation,due_at,due_at,msg)
      returning * into s;
    else
      update atum_private.team_space_scheduled_posts set send_at=due_at,next_attempt=due_at,attempts=0,content=msg,
        state='scheduled',revision=revision+1,transaction_id=gen_random_uuid(),failure=null,
        room=dest.room,sender=dest.sender,membership_epoch=dest.membership_epoch,admission_generation=dest.admission_generation
        where id=s.id returning * into s;
    end if;
  end if;
  -- Only keep a digest of the input. Cancelling clears the stored draft.
  insert into atum_private.team_space_scheduled_requests values
    (rid,p_company,p_actor,s.id,p_action,to_jsonb(encode(extensions.digest(p_input::text,'sha256'),'hex')));
  return atum_private.team_space_scheduled_projection(s)||jsonb_build_object('replayed',false);
end $$;

create function atum.team_space_scheduled_claim(p_limit integer) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  with due as (
    select id from atum_private.team_space_scheduled_posts
    where state in ('scheduled','sending') and next_attempt<=clock_timestamp()
      and (lease_until is null or lease_until<=clock_timestamp())
    order by next_attempt,id limit greatest(1,least(coalesce(p_limit,1),8)) for update skip locked
  ), claimed as (
    update atum_private.team_space_scheduled_posts p set state='sending',lease=gen_random_uuid(),
      lease_until=clock_timestamp()+interval '75 seconds',
      -- Back off even when the worker dies before settling the claim.
      next_attempt=clock_timestamp()+make_interval(secs=>least(900,120*(1<<least(p.attempts,3)))),
      attempts=p.attempts+1
      from due where p.id=due.id returning p.id,p.lease
  )
  select coalesce(jsonb_agg(to_jsonb(claimed)),'[]') from claimed
$$;

-- A retry still carries immutable dedupe identity when posting has become forbidden.
-- The homeserver checks its existing persistence receipt before acting on the refusal.
create function atum.team_space_scheduled_delivery(p_id uuid,p_lease uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.team_space_scheduled_posts; dest record; denied text;
begin
  select * into s from atum_private.team_space_scheduled_posts
    where id=p_id and lease=p_lease and state='sending' and lease_until>statement_timestamp();
  if not found then return null; end if;
  select * into dest from atum_private.team_space_scheduled_destination(s.author,s.company,s.target_kind,s.target);
  if not found or (s.room,s.sender,s.membership_epoch,s.admission_generation)
      is distinct from (dest.room,dest.sender,dest.membership_epoch,dest.admission_generation) then
    denied:='destination_unavailable';
  elsif s.send_at<statement_timestamp()-interval '24 hours' then
    denied:='expired';
  end if;
  return jsonb_build_object('roomId',s.room,'sender',s.sender,'transactionId',s.transaction_id,
    'failure',denied,'content',case when denied is null then s.content else null end);
end $$;

create function atum.team_space_scheduled_finish(p_id uuid,p_lease uuid,p_event text,p_failure text)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_event is not null and (p_failure is not null or not (length(p_event) between 2 and 512 and p_event ~ '^\$[!-~]+$')) then raise exception 'matrix_invalid'; end if;
  update atum_private.team_space_scheduled_posts set
    state=case when p_event is not null then 'sent' when p_failure is not null then 'failed' else 'sending' end,
    content=case when p_event is null then content else '{}'::jsonb end,
    event_id=p_event,failure=p_failure,lease=null,lease_until=null
  where id=p_id and lease=p_lease and state='sending';
  return found;
end $$;

revoke all on function atum_private.team_space_scheduled_destination(uuid,uuid,text,uuid),
  atum_private.team_space_scheduled_projection(atum_private.team_space_scheduled_posts),
  atum.team_space_scheduled_command(uuid,uuid,text,uuid,jsonb),atum.team_space_scheduled_claim(integer),
  atum.team_space_scheduled_delivery(uuid,uuid),atum.team_space_scheduled_finish(uuid,uuid,text,text)
  from public,anon,authenticated,service_role;
grant execute on function atum.team_space_scheduled_command(uuid,uuid,text,uuid,jsonb),atum.team_space_scheduled_claim(integer),
  atum.team_space_scheduled_delivery(uuid,uuid),atum.team_space_scheduled_finish(uuid,uuid,text,text) to service_role;

commit;
