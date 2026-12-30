-- 0329: close the controller data gaps found by R1.
--
-- Additive only: the frozen company-board/1 and company-project-brain/4
-- responses are untouched. This migration adds
--   * a controller-authorized project snapshot read over the same board vector
--     and card digest that company_project_summary_commit_v4 already checks;
--   * a trusted source-checkpoint store so the Shell's read-only Matrix sync
--     can attest numeric observed/facts positions with a five-minute validity;
--   * claim/lease, recipient Matrix user ids, card time zone and conservative
--     notification facts on Board reminder work, with a claim-bound commit.
begin;
set local lock_timeout='10s';

do $guard$ begin
  if to_regclass('atum_private.company_project_reader_source_checkpoints') is not null
    or to_regprocedure('atum.company_project_reader_snapshot_v41(uuid,text,uuid,jsonb)') is not null
  then raise exception '0329 apply refused: already applied or partial 0329 state'; end if;
  if to_regclass('atum_private.company_board_cards') is null
    or to_regclass('atum_private.company_project_summary_sets_v4') is null
    or to_regprocedure('atum.company_project_reader_work_v4(uuid,text,uuid,uuid)') is null
    or to_regprocedure('atum.company_board_reminders(uuid,text,uuid)') is null
  then raise exception '0329 refused: apply 0320, 0324, 0325 and 0326 first'; end if;
end $guard$;

-- ---------------------------------------------------------------- source checkpoints

create table atum_private.company_project_reader_source_checkpoints(
  company uuid not null,
  project uuid not null,
  source uuid not null,
  source_epoch bigint not null check(source_epoch between 1 and 9007199254740991),
  publication_generation bigint not null check(publication_generation between 1 and 9007199254740991),
  observed_stream_position bigint not null check(observed_stream_position between 0 and 9007199254740991),
  facts_stream_position bigint not null check(facts_stream_position between 0 and 9007199254740991),
  observed_at timestamptz not null,
  valid_until timestamptz not null,
  provenance text not null check(provenance='matrix_sync'),
  sync_token_digest text not null check(sync_token_digest~'^[a-f0-9]{64}$'),
  updated_at timestamptz not null default clock_timestamp(),
  primary key(company,project,source),
  foreign key(company,project) references atum_private.company_project_source_sets(company,project)
    on delete cascade,
  foreign key(company,project,source) references atum_private.company_project_sources(company,project,id)
    on delete cascade,
  check(facts_stream_position>=observed_stream_position),
  check(valid_until>observed_at and valid_until<=observed_at+interval '5 minutes')
);
alter table atum_private.company_project_reader_source_checkpoints enable row level security;
revoke all on atum_private.company_project_reader_source_checkpoints
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- ---------------------------------------------------------------- shared work binding

create function atum_private.company_project_reader_binding_v41(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb,p_keys text[]
) returns atum_private.company_project_readers
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_project_readers;v_authority bigint;v_sources bigint;v_publication bigint;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    raise exception 'matrix_denied';
  end if;
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>8192
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k) is distinct from p_keys
    or p_input->>'schemaVersion'<>'4'
    or p_input->>'executorId'<>p_executor::text
    or p_input->>'companyId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'projectId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or jsonb_typeof(p_input->'authorityGeneration')<>'number'
    or jsonb_typeof(p_input->'sourceGeneration')<>'number'
    or jsonb_typeof(p_input->'publicationGeneration')<>'number'
    or jsonb_typeof(p_input->'assignmentEpoch')<>'number'
  then raise exception 'matrix_invalid'; end if;
  select * into r from atum_private.company_project_readers
    where executor=p_executor for share;
  if not found or r.controller<>p_controller or r.assignment_state<>'active'
    or r.company<>(p_input->>'companyId')::uuid or r.project<>(p_input->>'projectId')::uuid
    or r.assignment_epoch<>(p_input->>'assignmentEpoch')::bigint
    or r.trust<>'active' or r.session_state<>'active'
  then raise exception 'matrix_denied'; end if;
  select generation into v_authority from atum_private.company_workspaces
    where principal=r.company for share;
  select generation into v_sources from atum_private.company_project_source_sets
    where company=r.company and project=r.project for share;
  select greatest(1,max(publication_generation)) into v_publication
    from atum_private.company_project_sources s
    where s.company=r.company and s.project=r.project
      and atum_private.company_project_source_current(s.id);
  if v_authority is null or v_sources is null or v_publication is null
    or v_authority<>(p_input->>'authorityGeneration')::bigint
    or v_sources<>(p_input->>'sourceGeneration')::bigint
    or v_publication<>(p_input->>'publicationGeneration')::bigint
  then raise exception 'matrix_denied'; end if;
  return r;
end $$;

-- ---------------------------------------------------------------- project snapshot

create function atum.company_project_reader_snapshot_v41(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_project_readers;p atum_private.company_projects;v_snapshot jsonb;
begin
  r:=atum_private.company_project_reader_binding_v41(p_controller,p_credential_digest,p_executor,p_input,
    array['assignmentEpoch','authorityGeneration','companyId','executorId','projectId',
      'publicationGeneration','schemaVersion','sourceGeneration']);
  select * into p from atum_private.company_projects where company=r.company and id=r.project;
  if not found then raise exception 'matrix_denied'; end if;
  v_snapshot:=atum_private.company_project_board_snapshot_v4(r.company,r.project);
  return v_snapshot||jsonb_build_object('schemaVersion',4,'companyId',r.company,
    'projectId',r.project,'displayName',p.display_name);
end $$;

-- ---------------------------------------------------------------- checkpoint target

create function atum.company_project_reader_checkpoint_source_v41(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_project_readers;s atum_private.company_project_sources;v_room text;
begin
  r:=atum_private.company_project_reader_binding_v41(p_controller,p_credential_digest,p_executor,p_input,
    array['assignmentEpoch','authorityGeneration','companyId','executorId','projectId',
      'publicationGeneration','schemaVersion','sourceEpoch','sourceGeneration','sourceId']);
  select * into s from atum_private.company_project_sources
    where company=r.company and project=r.project and id=(p_input->>'sourceId')::uuid
      and kind='channel' for share;
  if not found or not atum_private.company_project_source_current(s.id)
    or s.source_epoch<>(p_input->>'sourceEpoch')::bigint
    or s.publication_generation<>(p_input->>'publicationGeneration')::bigint
  then raise exception 'matrix_denied'; end if;
  v_room:=atum_private.company_project_reader_ready_room(s.company,s.channel);
  if v_room is null then raise exception 'matrix_unavailable' using errcode='PT503'; end if;
  return jsonb_build_object('schemaVersion',4,'companyId',s.company,'projectId',s.project,
    'sourceId',s.id,'sourceEpoch',s.source_epoch,'publicationGeneration',s.publication_generation,
    'roomId',v_room);
end $$;

create function atum.company_project_reader_checkpoint_read_v41(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_project_readers;s atum_private.company_project_sources;
  c atum_private.company_project_reader_source_checkpoints;
begin
  r:=atum_private.company_project_reader_binding_v41(p_controller,p_credential_digest,p_executor,p_input,
    array['assignmentEpoch','authorityGeneration','companyId','executorId','projectId',
      'publicationGeneration','schemaVersion','sourceEpoch','sourceGeneration','sourceId']);
  select * into s from atum_private.company_project_sources
    where company=r.company and project=r.project and id=(p_input->>'sourceId')::uuid
      and kind='channel' for share;
  if not found or not atum_private.company_project_source_current(s.id)
    or s.source_epoch<>(p_input->>'sourceEpoch')::bigint
    or s.publication_generation<>(p_input->>'publicationGeneration')::bigint
  then raise exception 'matrix_denied'; end if;
  select * into c from atum_private.company_project_reader_source_checkpoints
    where company=s.company and project=s.project and source=s.id for share;
  if not found or c.source_epoch<>s.source_epoch
    or c.publication_generation<>s.publication_generation
    or c.valid_until<=clock_timestamp()
  then return jsonb_build_object('schemaVersion',4,'state','unavailable',
    'companyId',s.company,'projectId',s.project,'sourceId',s.id,
    'sourceEpoch',s.source_epoch,'publicationGeneration',s.publication_generation,
    'observedStreamPosition',null,'factsStreamPosition',null,
    'checkpointValidUntil',null,'observedAt',null,'reason','checkpoint_expired'); end if;
  return jsonb_build_object('schemaVersion',4,'state','caught_up',
    'companyId',s.company,'projectId',s.project,'sourceId',s.id,
    'sourceEpoch',s.source_epoch,'publicationGeneration',s.publication_generation,
    'observedStreamPosition',c.observed_stream_position,
    'factsStreamPosition',c.facts_stream_position,
    'checkpointValidUntil',to_char(c.valid_until at time zone 'UTC',
      'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    'observedAt',to_char(c.observed_at at time zone 'UTC',
      'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'));
end $$;

create function atum.company_project_reader_checkpoint_record_v41(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_project_readers;s atum_private.company_project_sources;
  c atum_private.company_project_reader_source_checkpoints;
  v_observed timestamptz;v_valid timestamptz;v_position bigint;v_facts bigint;
begin
  r:=atum_private.company_project_reader_binding_v41(p_controller,p_credential_digest,p_executor,p_input,
    array['assignmentEpoch','authorityGeneration','checkpointValidUntil','companyId','executorId',
      'factsStreamPosition','observedAt','observedStreamPosition','projectId','provenance',
      'publicationGeneration','schemaVersion','sourceEpoch','sourceGeneration','sourceId',
      'syncTokenDigest']);
  if p_input->>'provenance'<>'matrix_sync'
    or p_input->>'syncTokenDigest'!~'^[a-f0-9]{64}$'
    or jsonb_typeof(p_input->'observedStreamPosition')<>'number'
    or jsonb_typeof(p_input->'factsStreamPosition')<>'number'
  then raise exception 'matrix_invalid'; end if;
  v_position:=(p_input->>'observedStreamPosition')::bigint;
  v_facts:=(p_input->>'factsStreamPosition')::bigint;
  if v_facts<v_position then raise exception 'matrix_invalid'; end if;
  begin
    v_observed:=(p_input->>'observedAt')::timestamptz;
    v_valid:=(p_input->>'checkpointValidUntil')::timestamptz;
  exception when others then raise exception 'matrix_invalid'; end;
  if v_observed<clock_timestamp()-interval '1 minute'
    or v_observed>clock_timestamp()+interval '1 minute'
    or v_valid<=clock_timestamp() or v_valid>v_observed+interval '5 minutes'
  then raise exception 'matrix_denied'; end if;
  select * into s from atum_private.company_project_sources
    where company=r.company and project=r.project and id=(p_input->>'sourceId')::uuid
      and kind='channel' for share;
  if not found or not atum_private.company_project_source_current(s.id)
    or s.source_epoch<>(p_input->>'sourceEpoch')::bigint
    or s.publication_generation<>(p_input->>'publicationGeneration')::bigint
  then raise exception 'matrix_denied'; end if;
  select * into c from atum_private.company_project_reader_source_checkpoints
    where company=s.company and project=s.project and source=s.id for update;
  if found and c.source_epoch=s.source_epoch and v_position<c.observed_stream_position then
    raise exception 'matrix_denied';
  end if;
  insert into atum_private.company_project_reader_source_checkpoints(company,project,source,
    source_epoch,publication_generation,observed_stream_position,facts_stream_position,
    observed_at,valid_until,provenance,sync_token_digest)
  values(s.company,s.project,s.id,s.source_epoch,s.publication_generation,v_position,v_facts,
    v_observed,v_valid,p_input->>'provenance',p_input->>'syncTokenDigest')
  on conflict(company,project,source) do update set
    source_epoch=excluded.source_epoch,publication_generation=excluded.publication_generation,
    observed_stream_position=excluded.observed_stream_position,
    facts_stream_position=excluded.facts_stream_position,observed_at=excluded.observed_at,
    valid_until=excluded.valid_until,provenance=excluded.provenance,
    sync_token_digest=excluded.sync_token_digest,updated_at=clock_timestamp();
  return jsonb_build_object('schemaVersion',4,'state','caught_up',
    'companyId',s.company,'projectId',s.project,'sourceId',s.id,
    'sourceEpoch',s.source_epoch,'publicationGeneration',s.publication_generation,
    'observedStreamPosition',v_position,'factsStreamPosition',v_facts,
    'checkpointValidUntil',to_char(v_valid at time zone 'UTC',
      'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    'observedAt',to_char(v_observed at time zone 'UTC',
      'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'));
end $$;

-- ---------------------------------------------------------------- reminder claim facts

alter table atum_private.company_board_reminder_occurrences
  add column claim_controller uuid references atum_private.cloud_controllers(id),
  add column claim_generation bigint not null default 0
    check(claim_generation between 0 and 9007199254740991),
  add column claim_expires_at timestamptz,
  add column claimed_at timestamptz;
alter table atum_private.company_board_reminder_occurrences
  add constraint company_board_reminder_claim_shape check(
    (claim_controller is null)=(claim_expires_at is null)
    and (claim_controller is null or claim_generation>=1)
    and (claim_controller is null or claimed_at is not null));

create function atum_private.company_board_reminder_claim_token(
  p_occurrence uuid,p_generation bigint,p_controller uuid
) returns text language sql immutable set search_path=pg_catalog,pg_temp as $$
  select encode(extensions.digest(convert_to(
    'atum.company-board.reminder-claim/1.1:'||p_occurrence::text||':'||p_generation::text||
      ':'||p_controller::text,'UTF8'),'sha256'),'hex')
$$;

-- A source_thread reminder is delivered into a channel, so every recipient must
-- still pass that channel's audience (0324's owners/participants rule). The
-- occurrence snapshot and 0326's current check cover the card's publication
-- channel; this closes the v1.1 payload itself, including a stale row whose
-- publication changed after the snapshot. Partial filtering is not an option:
-- the frozen 1.1 consumer requires one recipient fact per recipientMemberRef, so
-- a row with any out-of-audience recipient is suppressed whole.
create function atum_private.company_board_reminder_recipients_audience_v11(
  p_company uuid,p_target_channel uuid,p_recipients jsonb
) returns boolean language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select p_target_channel is null or (
    jsonb_typeof(p_recipients)='array' and not exists(
      select 1 from jsonb_array_elements_text(p_recipients) ref
      where not exists(select 1 from atum_private.company_member_refs mr
        join atum_private.company_memberships m
          on m.company=mr.company and m.member=mr.member and m.state='active'
        join atum.principals h on h.id=m.member and h.kind='human' and h.state='active'
        where mr.company=p_company and mr.member_ref=ref
          and atum_private.company_channel_audience(mr.member,p_company,p_target_channel))))
$$;

create function atum.company_board_reminders_v11(
  p_controller uuid,p_credential_digest text,p_after uuid default null
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_ids uuid[];v_id uuid;v_token text;v_items jsonb:='[]'::jsonb;v_recipients jsonb;
  v_next uuid;v_more boolean:=false;v_o atum_private.company_board_reminder_occurrences;
  v_c atum_private.company_board_cards;v_card_revision bigint;v_zone text;v_binding jsonb;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    raise exception 'matrix_denied';
  end if;
  update atum_private.company_board_reminder_occurrences o set state='suppressed',committed_at=clock_timestamp()
    from atum_private.company_board_cards c
    where o.company=c.company and o.card=c.id and o.state='pending'
      and (o.due_revision<>c.due_revision or c.status in ('suggested','done') or c.archived or not c.source_valid
        or not atum_private.company_board_reminder_recipients_current(o.company,o.card,o.recipients)
        or not atum_private.company_board_reminder_recipients_audience_v11(o.company,o.target_channel,o.recipients));
  select array_agg(id order by id) into v_ids from (
    select o.id from atum_private.company_board_reminder_occurrences o
    join atum_private.company_board_cards c on c.company=o.company and c.id=o.card
    where o.state='pending' and o.occurrence_at<=clock_timestamp() and (p_after is null or o.id>p_after)
      and atum_private.company_board_ai_binding(o.company) is not null
      and (atum_private.company_board_ai_binding(o.company)->>'enabled')::boolean
      and atum_private.company_board_ai_binding(o.company)->>'state'='ready'
      and atum_private.company_board_ai_binding(o.company)->>'controller'=p_controller::text
      and atum_private.company_board_reminder_recipients_current(o.company,o.card,o.recipients)
      and atum_private.company_board_reminder_recipients_audience_v11(o.company,o.target_channel,o.recipients)
    order by o.id limit 101) candidates;
  if v_ids is not null and array_length(v_ids,1)>100 then
    v_more:=true;v_next:=v_ids[100];v_ids:=v_ids[1:100];
  end if;
  foreach v_id in array coalesce(v_ids,array[]::uuid[]) loop
    select * into v_o from atum_private.company_board_reminder_occurrences
      where id=v_id for update;
    if not found or v_o.state<>'pending' then continue; end if;
    if v_o.claim_controller is not null and v_o.claim_controller<>p_controller
      and v_o.claim_expires_at>clock_timestamp() then continue; end if;
    if v_o.claim_controller is null or v_o.claim_controller<>p_controller
      or v_o.claim_expires_at<=clock_timestamp() then
      update atum_private.company_board_reminder_occurrences set
        claim_controller=p_controller,claim_generation=claim_generation+1,
        claimed_at=clock_timestamp(),claim_expires_at=clock_timestamp()+interval '90 seconds'
        where id=v_o.id returning * into v_o;
    end if;
    select * into v_c from atum_private.company_board_cards
      where company=v_o.company and id=v_o.card for share;
    if not found then continue; end if;
    v_binding:=atum_private.company_board_ai_binding(v_o.company);
    if v_binding is null or v_binding->>'controller'<>p_controller::text then continue; end if;
    v_card_revision:=v_c.revision;
    v_zone:=coalesce(v_c.due->>'timeZone','Asia/Ho_Chi_Minh');
    v_token:=atum_private.company_board_reminder_claim_token(v_o.id,v_o.claim_generation,p_controller);
    -- The frozen board/1.1 contract requires muted/dnd booleans and the literal
    -- preferenceSource 'company_default'. The platform has no per-member company
    -- mute or DND source (conversation_state.muted_at is personal chat state, not
    -- a company notification preference) and the contract forbids dropping the
    -- fields. These are therefore the declared company defaults, never an
    -- observation: false is what the platform says to apply when no record
    -- exists, and the controller still applies its own quiet-hours policy.
    select jsonb_agg(jsonb_build_object('memberRef',mr.member_ref,
        'matrixUserId',(select h.matrix_user from atum_private.human_matrix_users h
          where h.principal=m.member),
        'muted',false,'dnd',false,'preferenceSource','company_default') order by mr.member_ref)
      into v_recipients
      from jsonb_array_elements_text(v_o.recipients) ref
      join atum_private.company_member_refs mr
        on mr.company=v_o.company and mr.member_ref=ref
      join atum_private.company_memberships m
        on m.company=mr.company and m.member=mr.member and m.state='active'
      join atum.principals h on h.id=m.member and h.kind='human' and h.state='active';
    v_items:=v_items||jsonb_build_object('companyId',v_o.company,'boardId',v_o.board,
      'cardId',v_o.card,'cardRevision',v_card_revision,'dueRevision',v_o.due_revision,
      'reminderKind',v_o.kind,'occurrenceId',v_o.id,
      'dueAt',to_char(v_o.occurrence_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
      'timeZone',v_zone,
      'recipientMemberRefs',v_o.recipients,
      'recipients',coalesce(v_recipients,'[]'::jsonb),
      'target',case when v_o.target_kind='source_thread' then jsonb_build_object(
        'kind','source_thread','channelId',v_o.target_channel,'threadRootEventId',v_o.target_thread)
        else jsonb_build_object('kind','board_attention','memberRefs',v_o.recipients) end,
      'assignmentEpoch',(v_binding->>'assignmentEpoch')::bigint,
      'validUntil',to_char((clock_timestamp()+interval '5 minutes') at time zone 'UTC',
        'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
      'claim',jsonb_build_object('holderId',p_controller,'leaseToken',v_token,
        'leaseExpiresAt',to_char(v_o.claim_expires_at at time zone 'UTC',
          'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')));
  end loop;
  return jsonb_build_object('schemaVersion',1,'items',v_items,
    'nextCursor',case when v_more then translate(rtrim(encode(convert_to(v_next::text,'UTF8'),'base64'),'='),
      '+/','-_') else null end);
end $$;

create function atum.company_board_reminder_commit_v11(
  p_controller uuid,p_credential_digest text,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare o atum_private.company_board_reminder_occurrences;c atum_private.company_board_cards;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k) is distinct from
      array['cardId','cardRevision','claimGeneration','claimHolderId','claimToken',
        'occurrenceId','outcome','publishedEvent','reminderKind','schemaVersion']
    or p_input->>'schemaVersion'<>'1' or p_input->>'outcome' not in ('published','suppressed')
    or p_input->>'claimHolderId'<>p_controller::text
    then raise exception 'matrix_invalid'; end if;
  select * into o from atum_private.company_board_reminder_occurrences
    where id=(p_input->>'occurrenceId')::uuid for update;
  if not found or o.card<>(p_input->>'cardId')::uuid or o.kind<>p_input->>'reminderKind'
    or (o.claim_controller is not null and o.claim_controller<>p_controller)
    then raise exception 'matrix_denied'; end if;
  if o.state<>'pending' then
    if o.state=p_input->>'outcome' and o.published_event is not distinct from nullif(p_input->>'publishedEvent','')
      then return jsonb_build_object('schemaVersion',1,'recorded',true,'occurrenceId',o.id); end if;
    raise exception 'matrix_request_conflict' using errcode='PT409';
  end if;
  if o.claim_controller is distinct from p_controller
    or o.claim_generation<>(p_input->>'claimGeneration')::bigint
    or o.claim_expires_at is null or o.claim_expires_at<=clock_timestamp()
    or p_input->>'claimToken'<>atum_private.company_board_reminder_claim_token(o.id,o.claim_generation,p_controller)
    then raise exception 'matrix_denied'; end if;
  select * into c from atum_private.company_board_cards where company=o.company and id=o.card for share;
  if p_input->>'outcome'='published' and (p_input->>'publishedEvent'!~'^\$[!-~]+'
    or c.revision<>(p_input->>'cardRevision')::bigint or c.due_revision<>o.due_revision
    or c.status in ('suggested','done') or c.archived or not c.source_valid
    or not atum_private.company_board_reminder_recipients_current(o.company,o.card,o.recipients)
    or not atum_private.company_board_reminder_recipients_audience_v11(o.company,o.target_channel,o.recipients)
    or atum_private.company_board_ai_binding(o.company) is null
    or atum_private.company_board_ai_binding(o.company)->>'controller'<>p_controller::text)
    then raise exception 'matrix_denied'; end if;
  update atum_private.company_board_reminder_occurrences set state=p_input->>'outcome',
    published_event=case when p_input->>'outcome'='published' then p_input->>'publishedEvent' end,
    delivery_day=case when p_input->>'outcome'='published' then
      (clock_timestamp() at time zone coalesce(c.due->>'timeZone','Asia/Ho_Chi_Minh'))::date end,
    claim_controller=null,claim_expires_at=null,claimed_at=null,
    committed_at=clock_timestamp() where id=o.id;
  return jsonb_build_object('schemaVersion',1,'recorded',true,'occurrenceId',o.id);
end $$;

revoke all on function atum_private.company_project_reader_binding_v41(uuid,text,uuid,jsonb,text[]),
  atum_private.company_board_reminder_claim_token(uuid,bigint,uuid),
  atum_private.company_board_reminder_recipients_audience_v11(uuid,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.company_project_reader_snapshot_v41(uuid,text,uuid,jsonb),
  atum.company_project_reader_checkpoint_source_v41(uuid,text,uuid,jsonb),
  atum.company_project_reader_checkpoint_read_v41(uuid,text,uuid,jsonb),
  atum.company_project_reader_checkpoint_record_v41(uuid,text,uuid,jsonb),
  atum.company_board_reminders_v11(uuid,text,uuid),
  atum.company_board_reminder_commit_v11(uuid,text,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_project_reader_snapshot_v41(uuid,text,uuid,jsonb),
  atum.company_project_reader_checkpoint_source_v41(uuid,text,uuid,jsonb),
  atum.company_project_reader_checkpoint_read_v41(uuid,text,uuid,jsonb),
  atum.company_project_reader_checkpoint_record_v41(uuid,text,uuid,jsonb),
  atum.company_board_reminders_v11(uuid,text,uuid),
  atum.company_board_reminder_commit_v11(uuid,text,jsonb)
  to service_role;

commit;
