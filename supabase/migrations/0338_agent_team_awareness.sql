-- 0338: Company labels in the personal agent chat view and the first proactive
-- Company AI mode. The proactive path reuses Release B's company agent, lease,
-- queue, wallet, scoped context and publication authority. It scans only
-- channels where the company CoS is currently observed joined; company DMs are
-- deliberately outside this first mode.
--
-- Rollback: supabase/rollbacks/0338_agent_team_awareness.down.sql.
begin;
set local lock_timeout='10s';

do $guard$ begin
  if to_regclass('atum_private.company_ai_runs') is null
    or to_regclass('atum_private.company_ai_service_observations') is null
    or to_regclass('atum_private.company_channel_admissions') is null
    or to_regclass('atum_private.company_conversation_rooms') is null
    or to_regclass('atum_private.owner_time_zones') is null
    or to_regprocedure('atum_private.company_ai_executor_term(uuid,text,uuid,text)') is null
    or to_regprocedure('atum_private.company_ai_scope_current(uuid)') is null
  then raise exception '0338 refused: apply Team Space, agent chats and Company AI Release B predecessors first'; end if;
  if to_regclass('atum_private.company_ai_proactive_state') is not null
    or to_regprocedure('atum.company_ai_proactive(uuid,text,uuid,jsonb,jsonb)') is not null
    or to_regprocedure('atum.agent_chat_company_spaces(uuid,text[])') is not null
  then raise exception '0338 refused: already applied or partial 0338 state'; end if;
end $guard$;

alter table atum_private.company_ai_runs
  add column origin_kind text not null default 'mention'
    check(origin_kind in ('mention','proactive_offer')),
  add column proactive_claim uuid;

create table atum_private.company_ai_proactive_state(
  company uuid primary key references atum_private.company_ai_agents(company),
  enabled boolean not null default true,
  settings_revision bigint not null default 1 check(settings_revision between 1 and 9007199254740991),
  next_due_at timestamptz not null default clock_timestamp(),
  active_claim uuid,
  budget_day date,
  budget_zone text check(budget_zone is null or length(budget_zone) between 1 and 64),
  checks_held integer not null default 0 check(checks_held between 0 and 12),
  checks_used integer not null default 0 check(checks_used between 0 and 12),
  offers_used integer not null default 0 check(offers_used between 0 and 2),
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  check((budget_day is null)=(budget_zone is null)),
  check(checks_held+checks_used<=12)
);

create table atum_private.company_ai_proactive_claims(
  id uuid primary key default gen_random_uuid(),
  company uuid not null,
  agent uuid not null,
  executor uuid not null,
  assignment_epoch bigint not null check(assignment_epoch between 1 and 9007199254740991),
  settings_revision bigint not null check(settings_revision between 1 and 9007199254740991),
  channel uuid not null,
  room text not null check(room ~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'),
  authority_generation bigint not null check(authority_generation between 1 and 9007199254740991),
  channel_generation bigint not null check(channel_generation between 1 and 9007199254740991),
  combined_scope_digest text not null check(combined_scope_digest ~ '^[a-f0-9]{64}$'),
  policy_witness text not null check(policy_witness ~ '^[a-f0-9]{64}$'),
  after_event text check(after_event is null or after_event ~ '^[$][!-~]+$' and length(after_event)<=512),
  state text not null default 'claimed' check(state in ('claimed','settled','expired')),
  disposition text check(disposition is null or disposition in ('none','duplicate','offer')),
  checkpoint_event text check(checkpoint_event is null or checkpoint_event ~ '^[$][!-~]+$' and length(checkpoint_event)<=512),
  checkpoint_at_ms bigint check(checkpoint_at_ms is null or checkpoint_at_ms between 0 and 9007199254740991),
  selected_event text check(selected_event is null or selected_event ~ '^[$][!-~]+$' and length(selected_event)<=512),
  finding_hash text check(finding_hash is null or finding_hash ~ '^[a-f0-9]{64}$'),
  task uuid,
  queue_seq bigint,
  expires_at timestamptz not null,
  created_at timestamptz not null default clock_timestamp(),
  settled_at timestamptz,
  foreign key(company,agent) references atum_private.company_ai_agents(company,agent),
  foreign key(company,channel) references atum_private.company_channels(company,id),
  check((checkpoint_event is null)=(checkpoint_at_ms is null)),
  check((state='claimed')=(settled_at is null)),
  check((disposition='offer')=(task is not null and queue_seq is not null)),
  check((selected_event is null)=(finding_hash is null))
);
create unique index company_ai_proactive_one_live_claim
  on atum_private.company_ai_proactive_claims(company) where state='claimed';
create unique index company_ai_proactive_claim_task
  on atum_private.company_ai_proactive_claims(task) where task is not null;

alter table atum_private.company_ai_proactive_state
  add constraint company_ai_proactive_state_active_claim_fk foreign key(active_claim)
    references atum_private.company_ai_proactive_claims(id);
alter table atum_private.company_ai_runs
  add constraint company_ai_runs_proactive_claim_0338 foreign key(proactive_claim)
    references atum_private.company_ai_proactive_claims(id),
  add constraint company_ai_runs_origin_0338 check(
    (origin_kind='mention' and proactive_claim is null)
    or (origin_kind='proactive_offer' and proactive_claim is not null));

create table atum_private.company_ai_proactive_watermarks(
  company uuid not null,
  channel uuid not null,
  event text check(event is null or event ~ '^[$][!-~]+$' and length(event)<=512),
  event_at_ms bigint check(event_at_ms is null or event_at_ms between 0 and 9007199254740991),
  scanned_at timestamptz not null default clock_timestamp(),
  primary key(company,channel),
  foreign key(company,channel) references atum_private.company_channels(company,id),
  check((event is null)=(event_at_ms is null))
);

create table atum_private.company_ai_proactive_findings(
  company uuid not null,
  finding_hash text not null check(finding_hash ~ '^[a-f0-9]{64}$'),
  claim uuid not null unique references atum_private.company_ai_proactive_claims(id),
  event text not null check(event ~ '^[$][!-~]+$' and length(event)<=512),
  task uuid not null references atum_private.company_ai_runs(task),
  expires_at timestamptz not null,
  created_at timestamptz not null default clock_timestamp(),
  primary key(company,finding_hash)
);
create index company_ai_proactive_findings_expiry on atum_private.company_ai_proactive_findings(expires_at);

create table atum_private.company_ai_proactive_requests(
  executor uuid not null,
  request uuid not null,
  input_hash text not null check(input_hash ~ '^[a-f0-9]{64}$'),
  result jsonb not null check(jsonb_typeof(result)='object'),
  created_at timestamptz not null default clock_timestamp(),
  primary key(executor,request)
);

create table atum_private.company_ai_proactive_setting_requests(
  actor uuid not null references atum.principals(id),
  request uuid not null,
  company uuid not null references atum_private.company_ai_agents(company),
  input_hash text not null check(input_hash ~ '^[a-f0-9]{64}$'),
  result jsonb not null check(jsonb_typeof(result)='object'),
  created_at timestamptz not null default clock_timestamp(),
  primary key(actor,request),unique(request)
);

alter table atum_private.company_ai_proactive_state enable row level security;
alter table atum_private.company_ai_proactive_claims enable row level security;
alter table atum_private.company_ai_proactive_watermarks enable row level security;
alter table atum_private.company_ai_proactive_findings enable row level security;
alter table atum_private.company_ai_proactive_requests enable row level security;
alter table atum_private.company_ai_proactive_setting_requests enable row level security;
revoke all on atum_private.company_ai_proactive_state,atum_private.company_ai_proactive_claims,
  atum_private.company_ai_proactive_watermarks,atum_private.company_ai_proactive_findings,
  atum_private.company_ai_proactive_requests,atum_private.company_ai_proactive_setting_requests
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

insert into atum_private.company_ai_proactive_state(company)
select company from atum_private.company_ai_agents;

create function atum_private.company_ai_proactive_state_ensure() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  insert into atum_private.company_ai_proactive_state(company) values(new.company)
    on conflict(company) do nothing;
  return new;
end $$;
create trigger company_ai_proactive_state_ensure
after insert on atum_private.company_ai_agents for each row
execute function atum_private.company_ai_proactive_state_ensure();

-- Server-derived labels for atum.agent-chats/1.1. A Matrix join is necessary
-- but not sufficient: the platform also requires current company membership
-- and channel admission or conversation participation at the current epoch.
create function atum.agent_chat_company_spaces(p_owner uuid,p_rooms text[]) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v_rows bigint;v_rooms bigint;v_result jsonb;
begin
  if p_owner is null or p_rooms is null or cardinality(p_rooms) not between 1 and 40
    or cardinality(p_rooms)<>(select count(distinct room) from unnest(p_rooms) room)
    or exists(select 1 from unnest(p_rooms) room where room !~ '^![!-9;-~]{1,255}:[!-~]{1,255}$')
  then raise exception 'matrix_invalid';end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active';
  if not found then raise exception 'matrix_denied';end if;
  with visible as (
    select r.room,w.principal company,w.display_name
    from atum_private.company_channel_rooms r
    join atum_private.company_channels c on c.company=r.company and c.id=r.channel
    join atum_private.company_workspaces w on w.principal=c.company and w.retired_at is null
    join atum_private.company_memberships m on m.company=w.principal and m.member=p_owner and m.state='active'
    join atum_private.company_channel_admissions a on a.company=c.company and a.channel=c.id
      and a.member=p_owner and a.state='active' and a.membership_epoch=m.admission_epoch
    where r.room=any(p_rooms)
    union all
    select r.room,w.principal company,w.display_name
    from atum_private.company_conversation_rooms r
    join atum_private.company_conversations c on c.company=r.company and c.id=r.conversation
      and c.state in ('active','read_only')
    join atum_private.company_workspaces w on w.principal=c.company and w.retired_at is null
    join atum_private.company_memberships m on m.company=w.principal and m.member=p_owner and m.state='active'
    join atum_private.company_conversation_participants p on p.company=c.company and p.conversation=c.id
      and p.member=p_owner and p.admission_epoch=m.admission_epoch
    where r.room=any(p_rooms)
  )
  select count(*),count(distinct room),coalesce(jsonb_object_agg(room,
    jsonb_build_object('kind','company','companyId',company,'name',display_name)),'{}'::jsonb)
    into v_rows,v_rooms,v_result from visible;
  if v_rows<>v_rooms then raise exception 'matrix_unavailable' using errcode='PT503';end if;
  return v_result;
end $$;

create function atum_private.company_ai_proactive_setting_json(
  p_state atum_private.company_ai_proactive_state
) returns jsonb language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('profile','atum.company-ai/1.1','companyId',p_state.company,
    'enabled',p_state.enabled,'revision',p_state.settings_revision,
    'quietHours',jsonb_build_object('startHour',21,'endHour',8),
    'sourceChecksPerLocalDay',12,'offersPerLocalDay',2)
$$;

create function atum.company_ai_proactive_read(p_actor uuid,p_company uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.company_ai_proactive_state;
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  select * into s from atum_private.company_ai_proactive_state where company=p_company;
  if not found then raise exception 'matrix_unavailable' using errcode='PT503';end if;
  return atum_private.company_ai_proactive_setting_json(s);
end $$;

create function atum.company_ai_proactive_configure(p_actor uuid,p_company uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.company_ai_proactive_state;prior atum_private.company_ai_proactive_setting_requests;
  v_request uuid;v_hash text;v_result jsonb;v_enabled boolean;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['profile','requestId','expectedRevision','enabled'])
    or p_input->>'profile'<>'atum.company-ai/1.1' or not atum_private.json_uuid(p_input->'requestId')
    or atum_private.json_int(p_input->'expectedRevision',1,9007199254740991) is null
    or jsonb_typeof(p_input->'enabled')<>'boolean' then raise exception 'matrix_invalid';end if;
  perform atum_private.company_role_v13(p_actor,p_company);
  perform 1 from atum_private.company_workspaces where principal=p_company and owner=p_actor for update;
  if not found then raise exception 'matrix_denied';end if;
  v_request:=(p_input->>'requestId')::uuid;v_hash:=ledger._fingerprint(p_input);v_enabled:=(p_input->>'enabled')::boolean;
  perform pg_advisory_xact_lock(hashtextextended('company-ai-proactive-setting:'||p_actor::text||':'||v_request::text,338));
  select * into prior from atum_private.company_ai_proactive_setting_requests where actor=p_actor and request=v_request;
  if found then
    if prior.company<>p_company or prior.input_hash<>v_hash then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    return prior.result;
  end if;
  select * into s from atum_private.company_ai_proactive_state where company=p_company for update;
  if not found then raise exception 'matrix_unavailable' using errcode='PT503';end if;
  if s.settings_revision<>(p_input->>'expectedRevision')::bigint then
    raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  if s.enabled is distinct from v_enabled then
    if not v_enabled and s.active_claim is not null then
      update atum_private.company_ai_proactive_claims set state='expired',settled_at=clock_timestamp(),disposition='none'
        where id=s.active_claim and state='claimed';
    end if;
    update atum_private.company_ai_proactive_state set enabled=v_enabled,
      settings_revision=settings_revision+1,active_claim=null,checks_held=0,
      next_due_at=case when v_enabled then clock_timestamp() else next_due_at end,updated_at=clock_timestamp()
      where company=p_company returning * into s;
  end if;
  v_result:=atum_private.company_ai_proactive_setting_json(s);
  insert into atum_private.company_ai_proactive_setting_requests(actor,request,company,input_hash,result)
    values(p_actor,v_request,p_company,v_hash,v_result);
  return v_result;
end $$;

create function atum_private.company_ai_proactive_next_due(p_company uuid,p_now timestamptz)
returns timestamptz language sql immutable set search_path=pg_catalog,pg_temp as $$
  select p_now+interval '2 hours'+make_interval(secs=>(((hashtextextended(p_company::text,338)%601)+601)%601)::integer)
$$;

create function atum_private.company_ai_proactive_window(p_now timestamptz,p_zone text)
returns timestamptz language plpgsql stable set search_path=pg_catalog,pg_temp as $$
declare v_local timestamp:=p_now at time zone p_zone;v_hour integer:=extract(hour from v_local);v_target timestamp;
begin
  if v_hour<8 then v_target:=date_trunc('day',v_local)+interval '8 hours';
  elsif v_hour>=21 then v_target:=date_trunc('day',v_local)+interval '1 day 8 hours';
  else return p_now;end if;
  return v_target at time zone p_zone;
end $$;

create function atum_private.company_ai_proactive_defer(p_reason text,p_retry timestamptz) returns jsonb
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('profile','atum.company-ai/1.1','decision','defer','reason',p_reason,
    'retryAtMs',floor(extract(epoch from p_retry)*1000)::bigint)
$$;

create function atum.company_ai_proactive(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb,p_verified_event jsonb default null
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_op text:=p_input->>'operation';a atum_private.company_ai_agents;
  s atum_private.company_ai_proactive_state;c atum_private.company_ai_proactive_claims;
  prior atum_private.company_ai_proactive_requests;v_request uuid;v_hash text;v_result jsonb;
  v_now timestamptz:=clock_timestamp();v_zone text;v_owner uuid;v_local_day date;v_window timestamptz;
  v_channel uuid;v_room text;v_authority bigint;v_channel_generation bigint;v_scope text;v_witness text;v_after text;
  v_verified_hash text;v_existing atum_private.company_ai_runs;v_membership atum_private.company_memberships;
  v_admission atum_private.company_channel_admissions;v_workspace atum_private.company_workspaces;
  v_channel_row atum_private.company_channels;v_matrix_agent atum.matrix_agents;v_human_user text;
  v_task uuid:=gen_random_uuid();v_queue atum_private.cloud_agent_queue;v_source_generation bigint:=0;v_current_scope jsonb;
begin
  if p_input is null or p_input->>'profile'<>'atum.company-ai/1.1'
    or v_op not in ('claim','settle') or not atum_private.json_uuid(p_input->'requestId')
    or length(coalesce(p_input->>'leaseToken','')) not between 32 and 512
    or (v_op='claim' and not atum_private.json_keys_exact(p_input,array['profile','operation','requestId','leaseToken']))
    or (v_op='settle' and not (
      atum_private.json_keys_exact(p_input,array[
        'profile','operation','requestId','leaseToken','claimId','roomId','checkpoint','disposition'])
      or atum_private.json_keys_exact(p_input,array[
        'profile','operation','requestId','leaseToken','claimId','roomId','checkpoint','disposition','offer'])))
  then raise exception 'matrix_invalid';end if;
  a:=atum_private.company_ai_executor_term(p_controller,p_credential_digest,p_executor,p_input->>'leaseToken');
  v_request:=(p_input->>'requestId')::uuid;v_hash:=ledger._fingerprint(p_input);
  perform pg_advisory_xact_lock(hashtextextended('company-ai-proactive-request:'||p_executor::text||':'||v_request::text,338));
  select * into prior from atum_private.company_ai_proactive_requests where executor=p_executor and request=v_request;
  if found then
    if prior.input_hash<>v_hash then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    return prior.result;
  end if;
  perform pg_advisory_xact_lock(hashtextextended('company-ai-proactive-state:'||a.company::text,338));
  select * into s from atum_private.company_ai_proactive_state where company=a.company for update;
  if not found then raise exception 'matrix_unavailable' using errcode='PT503';end if;
  select owner into v_owner from atum_private.company_workspaces where principal=a.company and retired_at is null;
  select zone into v_zone from atum_private.owner_time_zones where owner=v_owner;

  if s.active_claim is not null then
    select * into c from atum_private.company_ai_proactive_claims where id=s.active_claim for update;
    if c.state='claimed' and c.expires_at<=v_now then
      update atum_private.company_ai_proactive_claims set state='expired',settled_at=v_now,disposition='none' where id=c.id;
      update atum_private.company_ai_proactive_state set active_claim=null,
        checks_held=greatest(checks_held-1,0),updated_at=v_now where company=a.company returning * into s;
      c:=null;
    end if;
  end if;

  if v_op='claim' then
    if not a.enabled or not s.enabled then v_result:=atum_private.company_ai_proactive_defer('disabled',v_now+interval '10 minutes');
    elsif v_zone is null then v_result:=atum_private.company_ai_proactive_defer('missing_time_zone',v_now+interval '5 minutes');
    else
      v_local_day:=(v_now at time zone v_zone)::date;
      if s.budget_day is distinct from v_local_day or s.budget_zone is distinct from v_zone then
        update atum_private.company_ai_proactive_state set budget_day=v_local_day,budget_zone=v_zone,
          checks_used=0,offers_used=0,updated_at=v_now where company=a.company returning * into s;
      end if;
      v_window:=atum_private.company_ai_proactive_window(v_now,v_zone);
      if s.active_claim is not null then v_result:=atum_private.company_ai_proactive_defer('active_claim',least(c.expires_at,v_now+interval '2 minutes'));
      elsif v_window>v_now then v_result:=atum_private.company_ai_proactive_defer('quiet_hours',v_window);
      elsif s.next_due_at>v_now then v_result:=atum_private.company_ai_proactive_defer('not_due',s.next_due_at);
      elsif s.checks_held+s.checks_used>=12 then
        v_result:=atum_private.company_ai_proactive_defer('cap_exhausted',v_now+interval '12 hours');
      else
        select cm.channel,cm.room,w.generation,ch.generation,cm.reconciled_scope_digest,cm.policy_witness,wm.event
          into v_channel,v_room,v_authority,v_channel_generation,v_scope,v_witness,v_after
        from atum_private.company_ai_channel_memberships cm
        join atum_private.company_ai_service_observations o on o.company=cm.company and o.channel=cm.channel
          and o.principal=cm.agent and o.kind='company_cos' and o.membership='join'
          and o.room=cm.room and o.combined_scope_digest=cm.reconciled_scope_digest and o.policy_witness=cm.policy_witness
        join atum_private.company_channels ch on ch.company=cm.company and ch.id=cm.channel and ch.state='active'
        join atum_private.company_workspaces w on w.principal=cm.company and w.retired_at is null
        left join atum_private.company_ai_proactive_watermarks wm on wm.company=cm.company and wm.channel=cm.channel
        where cm.company=a.company and cm.agent=a.agent and cm.assignment_epoch=a.assignment_epoch and cm.desired
          and cm.room is not null
        order by wm.scanned_at nulls first,cm.channel limit 1;
        if v_channel is null then v_result:=atum_private.company_ai_proactive_defer('no_channel',v_now+interval '10 minutes');
        else
          insert into atum_private.company_ai_proactive_claims(company,agent,executor,assignment_epoch,
            settings_revision,channel,room,authority_generation,channel_generation,combined_scope_digest,
            policy_witness,after_event,expires_at)
          values(a.company,a.agent,a.executor,a.assignment_epoch,s.settings_revision,v_channel,v_room,
            v_authority,v_channel_generation,v_scope,v_witness,v_after,v_now+interval '2 minutes') returning * into c;
          update atum_private.company_ai_proactive_state set active_claim=c.id,checks_held=checks_held+1,
            updated_at=v_now where company=a.company;
          v_result:=jsonb_build_object('profile','atum.company-ai/1.1','decision','claimed','claimId',c.id,
            'companyId',c.company,'channelId',c.channel,'roomId',c.room,'afterEventId',c.after_event,
            'maxEvents',20,'maxCharacters',8000,'settingRevision',c.settings_revision,
            'expiresAtMs',floor(extract(epoch from c.expires_at)*1000)::bigint);
        end if;
      end if;
    end if;
    insert into atum_private.company_ai_proactive_requests(executor,request,input_hash,result)
      values(p_executor,v_request,v_hash,v_result);
    return v_result;
  end if;

  if not atum_private.json_uuid(p_input->'claimId') or p_input->>'roomId' !~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'
    or jsonb_typeof(p_input->'checkpoint')<>'object'
    or not atum_private.json_keys_exact(p_input->'checkpoint',array['eventId','atMs'])
    or p_input->>'disposition' not in ('none','offer')
    or (p_input->>'disposition'='offer' and jsonb_typeof(p_input->'offer') is distinct from 'object')
    or (p_input->>'disposition'='none' and p_input ? 'offer')
    or (p_input->'checkpoint'->'eventId'='null'::jsonb)<>(p_input->'checkpoint'->'atMs'='null'::jsonb)
    or (p_input->'checkpoint'->'eventId'<>'null'::jsonb and (
      p_input#>>'{checkpoint,eventId}' !~ '^[$][!-~]+$' or length(p_input#>>'{checkpoint,eventId}')>512
      or atum_private.json_int(p_input#>'{checkpoint,atMs}',0,9007199254740991) is null))
  then raise exception 'matrix_invalid';end if;
  select * into c from atum_private.company_ai_proactive_claims where id=(p_input->>'claimId')::uuid for update;
  if not found or c.company<>a.company or c.agent<>a.agent or c.executor<>a.executor
    or c.assignment_epoch<>a.assignment_epoch or c.room<>p_input->>'roomId' then raise exception 'matrix_denied';end if;
  if c.state<>'claimed' or s.active_claim<>c.id or c.expires_at<=v_now or c.settings_revision<>s.settings_revision
    then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  if p_input#>>'{checkpoint,eventId}' is not null then
    insert into atum_private.company_ai_proactive_watermarks(company,channel,event,event_at_ms,scanned_at)
      values(c.company,c.channel,p_input#>>'{checkpoint,eventId}',(p_input#>>'{checkpoint,atMs}')::bigint,v_now)
      on conflict(company,channel) do update set event=excluded.event,event_at_ms=excluded.event_at_ms,scanned_at=excluded.scanned_at;
  else
    insert into atum_private.company_ai_proactive_watermarks(company,channel,scanned_at)
      values(c.company,c.channel,v_now) on conflict(company,channel) do update set scanned_at=excluded.scanned_at;
  end if;
  if p_input->>'disposition'='none' then
    update atum_private.company_ai_proactive_claims set state='settled',disposition='none',
      checkpoint_event=p_input#>>'{checkpoint,eventId}',checkpoint_at_ms=(p_input#>>'{checkpoint,atMs}')::bigint,
      settled_at=v_now where id=c.id;
    update atum_private.company_ai_proactive_state set active_claim=null,checks_held=checks_held-1,
      checks_used=checks_used+1,next_due_at=atum_private.company_ai_proactive_next_due(a.company,v_now),updated_at=v_now
      where company=a.company;
    v_result:=jsonb_build_object('profile','atum.company-ai/1.1','state','none','claimId',c.id);
  else
    if not atum_private.json_keys_exact(p_input->'offer',array['eventId','findingHash'])
      or p_input#>>'{offer,eventId}' !~ '^[$][!-~]+$' or length(p_input#>>'{offer,eventId}')>512
      or p_input#>>'{offer,findingHash}' !~ '^[a-f0-9]{64}$' then raise exception 'matrix_invalid';end if;
    if p_verified_event is null or not atum_private.json_keys_exact(p_verified_event,array[
      'schemaVersion','companyId','channelId','roomId','eventId','threadRootEventId','inReplyToEventId',
      'senderPrincipal','senderMemberRef','senderUserId','agentPrincipal','agentUserId','relation','eventType',
      'messageType','original','mentionedAgent','requesterMembershipEpoch','channelAdmissionGeneration',
      'authorityGeneration','channelGeneration','observedStreamPosition','factsStreamPosition'])
      or p_verified_event->>'schemaVersion'<>'1' or p_verified_event->>'companyId'<>c.company::text
      or p_verified_event->>'channelId'<>c.channel::text or p_verified_event->>'roomId'<>c.room
      or p_verified_event->>'eventId'<>p_input#>>'{offer,eventId}' or p_verified_event->'mentionedAgent'<>'false'::jsonb
      or p_verified_event->>'eventType'<>'m.room.message' or p_verified_event->>'messageType'<>'m.text'
      or p_verified_event->'original'<>'true'::jsonb or p_verified_event->>'agentPrincipal'<>a.agent::text
      or p_verified_event->>'relation' not in ('top_level','thread')
      or not atum_private.json_uuid(p_verified_event->'senderPrincipal')
      or not atum_private.json_uuid(p_verified_event->'agentPrincipal')
      or p_verified_event->>'senderMemberRef' !~ '^[A-Za-z0-9_-]{43}$'
      or p_verified_event->>'senderUserId' !~ '^@[!-9;-~]{1,255}:[!-~]{1,255}$'
      or p_verified_event->>'agentUserId' !~ '^@[!-9;-~]{1,255}:[!-~]{1,255}$'
      or p_verified_event->>'threadRootEventId' !~ '^[$][!-~]+$'
      or length(p_verified_event->>'threadRootEventId')>512
      or (p_verified_event->>'relation'='top_level'
        and p_verified_event->>'threadRootEventId'<>p_verified_event->>'eventId')
      or not (p_verified_event->'inReplyToEventId'='null'::jsonb
        or p_verified_event->>'inReplyToEventId' ~ '^[$][!-~]+$'
          and length(p_verified_event->>'inReplyToEventId')<=512)
      or atum_private.json_int(p_verified_event->'requesterMembershipEpoch',1,9007199254740991) is null
      or atum_private.json_int(p_verified_event->'channelAdmissionGeneration',1,9007199254740991) is null
      or atum_private.json_int(p_verified_event->'authorityGeneration',1,9007199254740991) is null
      or atum_private.json_int(p_verified_event->'channelGeneration',1,9007199254740991) is null
      or atum_private.json_int(p_verified_event->'observedStreamPosition',0,9007199254740991) is null
      or atum_private.json_int(p_verified_event->'factsStreamPosition',0,9007199254740991) is null
      or (p_verified_event->>'factsStreamPosition')::bigint<(p_verified_event->>'observedStreamPosition')::bigint
    then raise exception 'matrix_invalid';end if;
    select * into v_workspace from atum_private.company_workspaces where principal=c.company and retired_at is null for share;
    select * into v_channel_row from atum_private.company_channels where company=c.company and id=c.channel and state='active' for share;
    select * into v_membership from atum_private.company_memberships where company=c.company
      and member=(p_verified_event->>'senderPrincipal')::uuid and state='active'
      and admission_epoch=(p_verified_event->>'requesterMembershipEpoch')::bigint for share;
    select * into v_admission from atum_private.company_channel_admissions where company=c.company and channel=c.channel
      and member=v_membership.member and state='active' and membership_epoch=v_membership.admission_epoch
      and generation=(p_verified_event->>'channelAdmissionGeneration')::bigint for share;
    select * into v_matrix_agent from atum.matrix_agents where owner=c.company and principal=a.agent;
    select min(hu.matrix_user) into v_human_user from atum.principal_identities i
      join atum_private.human_matrix_users hu on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
      where i.principal=v_membership.member and i.issuer=v_workspace.issuer;
    if not s.enabled or v_workspace.principal is null or v_channel_row.id is null
      or v_membership.member is null or v_admission.member is null
      or v_workspace.generation<>c.authority_generation or v_channel_row.generation<>c.channel_generation
      or v_matrix_agent.matrix_user<>p_verified_event->>'agentUserId'
      or v_human_user is distinct from p_verified_event->>'senderUserId'
      or atum_private.company_member_ref(c.company,v_membership.member)<>p_verified_event->>'senderMemberRef'
      or not exists(select 1 from atum_private.company_ai_channel_memberships cm
        join atum_private.company_ai_service_observations o on o.company=cm.company and o.channel=cm.channel
          and o.principal=cm.agent and o.kind='company_cos' and o.membership='join'
        where cm.company=c.company and cm.channel=c.channel and cm.agent=a.agent and cm.desired
          and cm.assignment_epoch=a.assignment_epoch and cm.room=c.room
          and cm.reconciled_scope_digest=c.combined_scope_digest and cm.policy_witness=c.policy_witness
          and o.room=c.room and o.combined_scope_digest=c.combined_scope_digest and o.policy_witness=c.policy_witness)
    then raise exception 'matrix_denied';end if;
    if v_zone is null or atum_private.company_ai_proactive_window(v_now,v_zone)>v_now then
      raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    delete from atum_private.company_ai_proactive_findings where expires_at<=v_now;
    select r.* into v_existing from atum_private.company_ai_runs r where r.agent=a.agent
      and r.trigger_event=p_verified_event->>'eventId';
    if s.offers_used>=2 or found or exists(select 1 from atum_private.company_ai_proactive_findings
        where company=c.company and finding_hash=p_input#>>'{offer,findingHash}') then
      update atum_private.company_ai_proactive_claims set state='settled',disposition='duplicate',
        checkpoint_event=p_input#>>'{checkpoint,eventId}',checkpoint_at_ms=(p_input#>>'{checkpoint,atMs}')::bigint,
        selected_event=p_verified_event->>'eventId',finding_hash=p_input#>>'{offer,findingHash}',settled_at=v_now where id=c.id;
      update atum_private.company_ai_proactive_state set active_claim=null,checks_held=checks_held-1,
        checks_used=checks_used+1,next_due_at=atum_private.company_ai_proactive_next_due(a.company,v_now),updated_at=v_now
        where company=a.company;
      v_result:=jsonb_build_object('profile','atum.company-ai/1.1','state','duplicate','claimId',c.id);
    else
      v_verified_hash:=ledger._fingerprint(p_verified_event);
      if v_channel_row.project is not null then select coalesce(generation,0) into v_source_generation
        from atum_private.company_project_source_sets where company=c.company and project=v_channel_row.project;end if;
      insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,
        request_hash,origin_kind,sender_device,state)
      values(c.company,a.agent,'matrix',c.room,p_verified_event->>'eventId',v_verified_hash,'other','COMPANY_AI','queued')
      returning * into v_queue;
      insert into atum_private.company_ai_runs(task,request_id,verified_hash,company,requester,
        requester_membership_epoch,channel,channel_admission_generation,project,thread_root,trigger_event,
        agent,assignment_epoch,queue_seq,authority_generation,channel_generation,source_generation,
        publication_scope_digest,origin_kind,proactive_claim)
      values(v_task,v_request,v_verified_hash,c.company,v_membership.member,v_membership.admission_epoch,c.channel,
        v_admission.generation,v_channel_row.project,p_verified_event->>'threadRootEventId',p_verified_event->>'eventId',
        a.agent,a.assignment_epoch,v_queue.seq,v_workspace.generation,v_channel_row.generation,v_source_generation,
        repeat('0',64),'proactive_offer',c.id);
      if v_channel_row.project is not null then
        insert into atum_private.company_ai_task_source_grants(task,company,project,source,channel,
          source_epoch,revision_digest,publication_generation,expires_at)
        select v_task,src.company,src.project,src.id,src.channel,src.generation,
          ledger._fingerprint(jsonb_build_array(src.id,src.generation,receipt.input,receipt.observed_at)),
          v_channel_row.generation,least(receipt.observed_at+interval '5 minutes',v_now+interval '5 minutes')
        from atum_private.company_project_sources src
        join atum_private.company_project_reader_receipts receipt
          on receipt.company=src.company and receipt.project=src.project and receipt.source=src.id
        where src.company=c.company and src.project=v_channel_row.project and src.channel=c.channel and src.state='active'
          and receipt.state='live' and receipt.source_generation=v_source_generation
          and receipt.observed_at>v_now-interval '5 minutes';
      end if;
      v_current_scope:=atum_private.company_ai_scope_current(v_task);
      if v_current_scope is null then raise exception 'matrix_unavailable' using errcode='PT503';end if;
      update atum_private.company_ai_runs set publication_scope_digest=v_current_scope->>'scopeDigest' where task=v_task;
      insert into atum_private.company_ai_proactive_findings(company,finding_hash,claim,event,task,expires_at)
        values(c.company,p_input#>>'{offer,findingHash}',c.id,p_verified_event->>'eventId',v_task,v_now+interval '7 days');
      update atum_private.company_ai_proactive_claims set state='settled',disposition='offer',
        checkpoint_event=p_input#>>'{checkpoint,eventId}',checkpoint_at_ms=(p_input#>>'{checkpoint,atMs}')::bigint,
        selected_event=p_verified_event->>'eventId',finding_hash=p_input#>>'{offer,findingHash}',
        task=v_task,queue_seq=v_queue.seq,settled_at=v_now where id=c.id;
      update atum_private.company_ai_proactive_state set active_claim=null,checks_held=checks_held-1,
        checks_used=checks_used+1,offers_used=offers_used+1,
        next_due_at=atum_private.company_ai_proactive_next_due(a.company,v_now),updated_at=v_now where company=a.company;
      v_result:=jsonb_build_object('profile','atum.company-ai/1.1','state','queued','claimId',c.id,
        'taskId',v_task,'seq',v_queue.seq);
    end if;
  end if;
  insert into atum_private.company_ai_proactive_requests(executor,request,input_hash,result)
    values(p_executor,v_request,v_hash,v_result);
  return v_result;
end $$;

revoke all on function atum.agent_chat_company_spaces(uuid,text[]),
  atum.company_ai_proactive_read(uuid,uuid),atum.company_ai_proactive_configure(uuid,uuid,jsonb),
  atum.company_ai_proactive(uuid,text,uuid,jsonb,jsonb),
  atum_private.company_ai_proactive_state_ensure(),
  atum_private.company_ai_proactive_setting_json(atum_private.company_ai_proactive_state),
  atum_private.company_ai_proactive_next_due(uuid,timestamptz),
  atum_private.company_ai_proactive_window(timestamptz,text),
  atum_private.company_ai_proactive_defer(text,timestamptz)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.agent_chat_company_spaces(uuid,text[]),
  atum.company_ai_proactive_read(uuid,uuid),atum.company_ai_proactive_configure(uuid,uuid,jsonb),
  atum.company_ai_proactive(uuid,text,uuid,jsonb,jsonb) to service_role;

commit;
