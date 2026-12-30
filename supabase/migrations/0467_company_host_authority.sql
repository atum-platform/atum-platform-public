-- S5 D0: company G4/G14 adapters. No runtime/enrollment/credential is created.
-- Personal G12's human-only guard is deliberately unchanged.
begin;
set local lock_timeout='10s';
-- Specializations refer to each other; execution is exercised by native pgTAP.
set local check_function_bodies=off;

do $$ begin
  if to_regprocedure('atum.company_host_binding(text)') is not null then
    raise exception '0467 already applied or partial state'; end if;
end $$;

-- Store native provenance in the EXISTING domain receipts, never a second queue.
alter table atum_private.company_board_evidence_requests
  drop constraint company_board_evidence_requests_pkey,
  alter column controller drop not null,
  add column host_agent uuid references atum.principals(id),
  add constraint company_board_evidence_host_actor check((controller is null)<>(host_agent is null));
create unique index company_board_evidence_controller_request on atum_private.company_board_evidence_requests(controller,request) where controller is not null;
create unique index company_board_evidence_host_request on atum_private.company_board_evidence_requests(host_agent,request) where host_agent is not null;
alter table atum_private.company_board_evidence_v11_requests
  drop constraint company_board_evidence_v11_requests_pkey,
  alter column controller drop not null,
  add column host_agent uuid references atum.principals(id),
  add constraint company_board_evidence_v11_host_actor check((controller is null)<>(host_agent is null));
create unique index company_board_evidence_v11_controller_request on atum_private.company_board_evidence_v11_requests(controller,request) where controller is not null;
create unique index company_board_evidence_v11_host_request on atum_private.company_board_evidence_v11_requests(host_agent,request) where host_agent is not null;
alter table atum_private.company_board_reminder_occurrences
  add column claim_host_agent uuid references atum.principals(id),
  drop constraint company_board_reminder_claim_shape,
  add constraint company_board_reminder_claim_shape check(
    (claim_controller is null and claim_host_agent is null)=(claim_expires_at is null)
    and (claim_controller is null or claim_host_agent is null)
    and (claim_expires_at is null or claim_generation>=1 and claimed_at is not null));
alter table atum_private.company_project_reader_receipts
  add column host_agent uuid references atum.principals(id),
  add column host_generation bigint,
  add column host_binding_revision bigint,
  add constraint company_project_receipt_host_shape check(
    (host_agent is null and host_generation is null and host_binding_revision is null)
    or (host_agent is not null and host_generation>=1 and host_binding_revision>=1));
-- A project moves independently of its company/pairs. Null retains the old
-- reader; explicit trusted cutover is required before native publication.
alter table atum_private.company_project_readers add column host_agent uuid references atum.principals(id);

create function atum_private.company_host_agent_binding(p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.agent_runtime;e atum_private.cloud_enrollments;w atum_private.company_workspaces;
  a atum_private.company_ai_agents;pair atum_private.company_private_cos_pairs;
  pb atum_private.company_private_cos_bindings;m atum_private.company_memberships;
  v_member uuid;v_incarnation uuid;v_revision bigint;v_audience text;
begin
  -- Same short answering fence and enrollment stores as G12; no legacy lease.
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
  select * into r from atum_private.agent_runtime where agent=p_agent for share;
  if not found or r.runtime<>'hermes' or r.state<>'active' or r.desired<>'running'
    or r.generation<1 or r.computer is null or r.incarnation is null then raise exception 'matrix_denied'; end if;
  select * into w from atum_private.company_workspaces where principal=r.owner and retired_at is null for share;
  if not found or not exists(select 1 from atum.principals where id=w.principal and kind='organization' and state='active')
    or not exists(select 1 from atum.principals where id=p_agent and kind='agent' and state='active')
    or not exists(select 1 from atum.matrix_agents where owner=w.principal and principal=p_agent)
    or not exists(select 1 from atum_private.agent_runtime_hosts where computer=r.computer and incarnation=r.incarnation)
    then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where owner=r.owner and agent=r.agent
    and kind in ('company_ai','company_private_cos') and state='active' and trust='trusted' for share;
  if not found then raise exception 'matrix_denied'; end if;
  if e.kind='company_ai' then
    select * into a from atum_private.company_ai_agents where company=w.principal and agent=p_agent and executor=e.executor for share;
    if not found or not a.enabled or a.state<>'ready' then raise exception 'matrix_denied'; end if;
    v_member:=w.owner;v_revision:=a.revision;v_audience:='company';
  else
    select * into pb from atum_private.company_private_cos_bindings where company=w.principal and agent=p_agent and executor=e.executor for share;
    if not found then raise exception 'matrix_denied'; end if;
    select * into pair from atum_private.company_private_cos_pairs where company=pb.company and member=pb.member
      and membership_incarnation=pb.membership_incarnation and state='ready' for share;
    if not found then raise exception 'matrix_denied'; end if;
    v_member:=pair.member;v_incarnation:=pair.membership_incarnation;v_revision:=pair.authority_epoch;v_audience:='member';
  end if;
  select * into m from atum_private.company_memberships where company=w.principal and member=v_member and state='active' for share;
  if not found or not exists(select 1 from atum.principals where id=v_member and kind='human' and state='active')
    or (v_audience='member' and m.admission_epoch is distinct from pair.membership_epoch)
    then raise exception 'matrix_denied'; end if;
  perform atum_private.company_role_v13(v_member,w.principal);
  return jsonb_build_object('owner',r.owner,'agent',r.agent,'computer',r.computer,'incarnation',r.incarnation,
    'generation',r.generation,'companyId',w.principal,'memberPrincipal',v_member,
    'membershipIncarnation',v_incarnation,'membershipEpoch',m.admission_epoch,
    'authorityGeneration',w.generation,'bindingRevision',v_revision,
    'audience',jsonb_build_object('kind',v_audience,'id',case when v_audience='company' then w.principal else v_member end),
    'payer',w.principal,'budgetScope',coalesce(v_incarnation,w.principal));
end $$;

create function atum.company_host_binding(p_credential text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.agent_runtime_credentials;b jsonb;
begin
  select * into c from atum_private.agent_runtime_credentials
    where digest=encode(sha256(convert_to(p_credential,'UTF8')),'hex') and expires_at>clock_timestamp();
  if not found then raise exception 'matrix_denied'; end if;
  b:=atum_private.company_host_agent_binding(c.agent);
  if (b->>'generation')::bigint is distinct from c.generation or (b->>'computer')::uuid is distinct from c.computer
    or (b->>'incarnation')::uuid is distinct from c.incarnation then raise exception 'matrix_denied'; end if;
  -- Answering lock precedes tuple locks. Recheck/hold this exact bearer after
  -- resolving the live scope so same-generation replacement cannot race a write.
  perform 1 from atum_private.agent_runtime_credentials current_credential
    where current_credential.digest=c.digest and current_credential.agent=c.agent
      and current_credential.generation=c.generation and current_credential.expires_at>clock_timestamp()
      and current_credential.computer=c.computer and current_credential.incarnation=c.incarnation for share;
  if not found then raise exception 'matrix_denied';end if;
  return b;
end $$;

create function atum_private.company_host_current(p_agent uuid,p_credential text) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb;
begin b:=atum.company_host_binding(p_credential);
  return b->>'agent'=p_agent::text and b#>>'{audience,kind}'='company'; end $$;
create function atum_private.company_host_company(p_agent uuid,p_credential text) returns uuid
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb;
begin b:=atum.company_host_binding(p_credential);
  if b->>'agent' is distinct from p_agent::text then raise exception 'matrix_denied'; end if;
  return (b->>'companyId')::uuid; end $$;
create function atum_private.ch_member(p_agent uuid,p_company uuid) returns uuid
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb;
begin b:=atum_private.company_host_agent_binding(p_agent);
  if b->>'companyId' is distinct from p_company::text then raise exception 'matrix_denied'; end if;
  return (b->>'memberPrincipal')::uuid; end $$;

-- Shared process knowledge must be in the common permitted audience. The pair
-- reads only its own member's admitted channels; private pair rooms are not channels.
create function atum_private.company_host_channel(p_agent uuid,p_company uuid,p_channel uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb;ch atum_private.company_channels;
begin
  b:=atum_private.company_host_agent_binding(p_agent);
  if b->>'companyId' is distinct from p_company::text then return false; end if;
  select * into ch from atum_private.company_channels where company=p_company and id=p_channel and state='active';
  if not found or not atum_private.company_channel_audience((b->>'memberPrincipal')::uuid,p_company,p_channel) then return false; end if;
  return b#>>'{audience,kind}'='member' or ch.visibility='public';
end $$;
create function atum_private.ch_board_card_visible(p_actor uuid,c atum_private.company_board_cards) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  return atum_private.company_board_card_visible(atum_private.ch_member(p_actor,c.company),c)
    and (c.publication_channel is null or atum_private.company_host_channel(p_actor,c.company,c.publication_channel))
    and not exists(select 1 from atum_private.company_board_evidence e where e.company=c.company and e.card=c.id
      and e.valid and e.source_channel is not null and not atum_private.company_host_channel(p_actor,c.company,e.source_channel));
end $$;
create function atum_private.company_host_reminder_recipients_current(p_company uuid,p_card uuid,p_recipients jsonb) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select atum_private.company_board_reminder_recipients_current(p_company,p_card,p_recipients)
   and p_recipients=coalesce((select jsonb_agg(distinct mr.member_ref order by mr.member_ref)
     from atum_private.company_board_card_members cm
     join atum_private.company_memberships m on m.company=cm.company and m.member=cm.member and m.state='active'
     join atum_private.company_member_refs mr on mr.company=cm.company and mr.member=cm.member
     join atum_private.company_board_cards c on c.company=cm.company and c.id=cm.card
     where cm.company=p_company and cm.card=p_card and cm.relation in ('owner','participant')
       and (c.publication_channel is null or atum_private.company_channel_audience(cm.member,p_company,c.publication_channel))),'[]'::jsonb)
$$;
create function atum_private.ch_board_ai_binding(p_company uuid) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('agent',a.agent,'executor',a.executor,'assignmentEpoch',a.assignment_epoch,
    'enabled',a.enabled,'state',a.state,'controller',a.agent)
  from atum_private.company_ai_agents a where a.company=p_company
$$;
-- Observation only, not another scheduler. A private clock seam keeps native
-- eligibility tests deterministic without accepting a caller-selected time.
create function atum_private.company_host_now() returns timestamptz
language sql volatile security definer set search_path=pg_catalog,pg_temp as $$ select clock_timestamp() $$;

create function atum_private.company_host_project_allowed(p_agent uuid,p_company uuid,p_project uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if not atum_private.company_host_project_common(p_company,p_project) then raise exception 'matrix_denied';end if;
  if not exists(select 1 from atum_private.company_project_readers where company=p_company and project=p_project and host_agent=p_agent and assignment_state='active') then
    raise exception 'matrix_denied'; end if;
  perform atum_private.company_project_source_authority(atum_private.ch_member(p_agent,p_company),p_company,p_project,false);
  if exists(select 1 from atum_private.company_project_sources s where s.company=p_company and s.project=p_project
      and s.state='active' and not atum_private.company_host_channel(p_agent,p_company,s.channel))
    or exists(select 1 from atum_private.company_board_cards c where c.company=p_company and c.project=p_project
      and not c.archived and c.source_valid and not atum_private.ch_board_card_visible(p_agent,c)) then
    raise exception 'matrix_denied'; end if;
  return true;
end $$;
-- Shared-process global knowledge is company-common only. Restricted projects
-- retain their old reader until an actual audience wall is accepted; owner/admin
-- status is not permission to copy their metadata into a common agent home.
create function atum_private.company_host_project_common(p_company uuid,p_project uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select exists(select 1 from atum_private.company_projects where company=p_company and id=p_project)
   and not exists(select 1 from atum_private.company_memberships m join atum.principals h on h.id=m.member
     where m.company=p_company and m.state='active' and h.kind='human' and h.state='active'
       and not exists(select 1 from atum_private.company_project_members pm where pm.company=p_company and pm.project=p_project and pm.member=m.member))
$$;
create function atum_private.company_host_project_visible(p_agent uuid,p_company uuid,p_project uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb;
begin
 b:=atum_private.company_host_agent_binding(p_agent);
 if b->>'companyId' is distinct from p_company::text then return false;end if;
 if b#>>'{audience,kind}'='company' then return atum_private.company_host_project_common(p_company,p_project);end if;
 return exists(select 1 from atum_private.company_project_members where company=p_company and project=p_project and member=(b->>'memberPrincipal')::uuid);
end $$;
create function atum_private.company_host_project_change_visible(p_agent uuid,p_company uuid,p_change jsonb) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v jsonb;project_id jsonb;
begin
 for v in select value from jsonb_array_elements(jsonb_build_array(p_change->'before',p_change->'after')) loop
   project_id:=v->'value';
   if project_id is null or project_id='null'::jsonb then continue;end if;
   if not atum_private.json_uuid(project_id) or not atum_private.company_host_project_visible(p_agent,p_company,(project_id#>>'{}')::uuid) then return false;end if;
 end loop;
 return true;
end $$;
create function atum_private.company_host_reader(p_agent uuid,p_credential text,p_executor uuid,p_input jsonb)
returns atum_private.company_project_readers language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_project_readers;
begin
  if not atum_private.company_host_current(p_agent,p_credential) then raise exception 'matrix_denied'; end if;
  select * into r from atum_private.company_project_readers where executor=p_executor for share;
  if not found or r.company is distinct from atum_private.company_host_company(p_agent,p_credential)
    or r.company::text is distinct from p_input->>'companyId' or r.project::text is distinct from p_input->>'projectId'
    or r.host_agent is distinct from p_agent or r.assignment_state<>'active' or r.assignment_epoch is distinct from (p_input->>'assignmentEpoch')::bigint
    then raise exception 'matrix_denied'; end if;
  perform atum_private.company_host_project_allowed(p_agent,r.company,r.project);
  return r;
end $$;

-- Reviewed native business functions are specialized below, changing only the
-- caller authority and scoped selectors. Each copied predecessor is hash-guarded.
create temp table company_host_clones(signature text primary key,hash text,new_name text) on commit drop;
insert into company_host_clones values
 ('atum.company_board_view(uuid,uuid)','0fa6883bfa0ee3136170f2aa8a43be11','atum_private.ch_board_view'),
 ('atum.company_board_list_v11(uuid,uuid,jsonb)','709d4991aa2e3ed8d635e371f533600e','atum_private.ch_board_list_v11'),
 ('atum.company_board_card_read_v11(uuid,uuid,uuid)','d0faf49abe1d4219167be75c6152e18b','atum_private.ch_board_card_read_v11'),
 ('atum.company_board_search_v11(uuid,uuid,jsonb)','1c7cf9a0b25343c56a769004fa6f844b','atum_private.ch_board_search_v11'),
 ('atum.company_board_activity_v11(uuid,uuid,jsonb)','4fea5a45aa4a0f30207cbfb5b30fe05c','atum_private.ch_board_activity_v11'),
 ('atum_private.company_board_card_document(uuid,uuid,uuid)','bdd8be34712f9d2272fb5448ed2ad1e4','atum_private.ch_board_card_document'),
 ('atum_private.company_board_card_document_pre_0343(uuid,uuid,uuid)','bf1674691e66798b7061ed9bce80e89d','atum_private.ch_board_card_document_pre_0343'),
 ('atum_private.company_board_card_document_v11(uuid,uuid,uuid)','ace44d78b1c0a47fb233acbce6c96069','atum_private.ch_board_card_document_v11'),
 ('atum_private.company_board_activity_event_document_v11(uuid,atum_private.company_board_cards,atum_private.company_board_events)','9fc61e11a4eaa16a8c7159fbd19be1eb','atum_private.ch_board_activity_event_document_v11'),
 ('atum_private.company_board_undo_availability_v11(uuid,atum_private.company_board_cards,atum_private.company_board_events)','8a96797de7758ff96d5bbec68b59f0dd','atum_private.ch_board_undo_availability_v11'),
 ('atum.company_board_evidence(uuid,text,jsonb,jsonb)','6f9be0ab96f6b0aa0cb0d93c4b0703fe','atum_private.ch_board_evidence'),
 ('atum.company_board_evidence_v11(uuid,text,jsonb,jsonb)','479d25d3c4246fc5509acff6a1d3ef58','atum_private.ch_board_evidence_v11'),
 ('atum.company_board_verified_room(uuid,text,uuid,uuid)','8bb897dd34248903ac7374520248ea8b','atum_private.ch_board_verified_room'),
 ('atum.company_board_verified_facts(uuid,text,uuid,uuid,text,text,uuid)','02d136ada9ba24829077240a86af2d4e','atum_private.ch_board_verified_facts'),
 ('atum.company_board_reminders_v11(uuid,text,uuid)','102424a6f48ace90406c068ba57205c9','atum_private.ch_board_reminders_v11'),
 ('atum.company_board_reminder_commit_v11(uuid,text,jsonb)','b6282139262929570d609b6c8d6def40','atum_private.ch_board_reminder_commit_v11'),
 ('atum.company_onboarding_welcome_work(uuid,text,uuid)','c56e5d7abbcd94710c97dd80e0973b98','atum_private.ch_onboarding_welcome_work'),
 ('atum.company_onboarding_welcome_commit(uuid,text,jsonb)','639f405fd2507aae8a49180d5f4d3def','atum_private.ch_onboarding_welcome_commit'),
 ('atum_private.company_onboarding_welcome_ready(uuid)','fa1e845e55e8a88ca0f43f62b07d8b65','atum_private.ch_onboarding_welcome_ready'),
 ('atum_private.company_project_reader_binding_v41(uuid,text,uuid,jsonb,text[])','db102322dfdda06c79887c8d764e5649','atum_private.ch_project_reader_binding_v41'),
 ('atum.company_project_reader_snapshot_v41(uuid,text,uuid,jsonb)','a46c95a2518a54b3411c591c8355c194','atum_private.ch_project_reader_snapshot_v41'),
 ('atum.company_project_reader_checkpoint_read_v41(uuid,text,uuid,jsonb)','f356e2705096a65b49fe92de983249b8','atum_private.ch_project_reader_checkpoint_read_v41'),
 ('atum.company_project_reader_checkpoint_source_v41(uuid,text,uuid,jsonb)','eb9382dd040d6c2f51e35a8cedc49e46','atum_private.ch_project_reader_checkpoint_source_v41'),
 ('atum.company_project_reader_checkpoint_record_v41(uuid,text,uuid,jsonb)','05e0f01f678d254f6a3011f9b0d3bb1c','atum_private.ch_project_reader_checkpoint_record_v41'),
 ('atum.company_project_reader_receipt_commit_v4(uuid,text,uuid,jsonb)','00463eed9a055d237c57fa134ab30f96','atum_private.ch_project_reader_receipt_commit_v4'),
 ('atum.company_project_summary_commit_v4(uuid,text,uuid,jsonb)','835f29cc83fb7a601d0244606d204e7f','atum_private.ch_project_summary_commit_v4');

-- Keep the exact substitutions auditable instead of hand-copying 1000+ lines of
-- evidence, summary, paging and reminder business rules into a second engine.
do $clone$
declare c record;ref record;src text;body text;definition text;old text;
begin
 for c in select * from company_host_clones order by signature loop
  select prosrc,pg_get_functiondef(oid) into src,definition from pg_proc where oid=to_regprocedure(c.signature);
  if src is null or md5(src) is distinct from c.hash then raise exception '0467 predecessor drift: %',c.signature; end if;
  body:=src;
  body:=replace(body,'atum_private.cloud_controller_current(p_controller,p_credential_digest)','atum_private.company_host_current(p_controller,p_credential_digest)');
  body:=replace(body,'atum_private.company_board_ai_binding(','atum_private.ch_board_ai_binding(');
  body:=replace(body,'atum_private.company_board_card_visible(','atum_private.ch_board_card_visible(');
  if c.signature like '%board_%' and c.signature not like '%evidence%' then
    body:=replace(body,'company_role_v13(p_actor,p_company)','company_role_v13(atum_private.ch_member(p_actor,p_company),p_company)');
    body:=replace(body,'company_member_ref(p_company,p_actor)','company_member_ref(p_company,atum_private.ch_member(p_actor,p_company))');
    body:=replace(body,'=p_actor','=atum_private.ch_member(p_actor,p_company)');
    if c.signature like '%undo_availability%' then
      body:=replace(body,'company_role_v13(p_actor,c.company)','company_role_v13(atum_private.ch_member(p_actor,c.company),c.company)');
      body:=replace(body,'ch_member(p_actor,p_company)','ch_member(p_actor,c.company)');
    end if;
    if c.signature like '%card_document_pre_0343%' then
      body:=replace(body,'then c.project end;','and atum_private.company_host_project_visible(p_actor,p_company,c.project) then c.project end;');
    elsif c.signature like '%activity_event_document%' then
      body:=replace(body,$s$where not (change_value->>'field'='status'$s$,$s$where (change_value->>'field' not in ('projectTag','project_tag') or atum_private.company_host_project_change_visible(p_actor,c.company,change_value)) and not (change_value->>'field'='status'$s$);
    end if;
  end if;
  if c.signature like '%evidence%' then
    body:=replace(body,'where controller=p_controller','where host_agent=p_controller');
    body:=replace(body,'controller,request','host_agent,request');
    -- Evidence result projection remains the verified human author's native doc.
    -- The public dispatcher checks the target against the host audience as well.
  end if;
  if c.signature like '%reminder%' then
    body:=replace(body,'atum_private.company_board_reminder_recipients_current(','atum_private.company_host_reminder_recipients_current(');
    body:=replace(body,'claim_controller','claim_host_agent');
    body:=replace(body,'claim_host_agent=p_controller,claim_generation','claim_controller=null,claim_host_agent=p_controller,claim_generation');
    body:=replace(body,'o.company=c.company and o.card=c.id',
      'o.company=c.company and o.company=atum_private.company_host_company(p_controller,p_credential_digest) and o.card=c.id');
    body:=replace(body,$s$where o.state='pending'$s$,'where o.company=atum_private.company_host_company(p_controller,p_credential_digest) and (o.claim_controller is null or o.claim_expires_at<=clock_timestamp()) and o.state=''pending''');
    body:=replace(body,'if not found or o.card<>','if not found or o.company is distinct from atum_private.company_host_company(p_controller,p_credential_digest) or o.card<>');
    if c.signature like '%reminders_v11%' then
      body:=replace(body,'and o.occurrence_at<=clock_timestamp()',
        'and o.occurrence_at<=clock_timestamp() and atum_private.company_board_reminder_permitted_at(c.due,atum_private.company_host_now())<=atum_private.company_host_now()');
      body:=replace(body,$s$clock_timestamp()+interval '5 minutes'$s$,
        $s$least(clock_timestamp()+interval '5 minutes',((atum_private.company_host_now() at time zone v_zone)::date+time '18:00') at time zone v_zone)$s$);
      body:=replace(body,'''claim'',jsonb_build_object(','''claimGeneration'',v_o.claim_generation,''transactionId'',''atum-board-reminder-''||v_o.id::text,''claim'',jsonb_build_object(');
    else
      body:=replace(body,$s$if p_input->>'outcome'='published' and ($s$,
        $s$if p_input->>'outcome'='published' and (atum_private.company_board_reminder_permitted_at(c.due,atum_private.company_host_now())>atum_private.company_host_now() or $s$);
    end if;
    body:=replace(body,'clock_timestamp()','atum_private.company_host_now()');
  end if;
  if c.signature like '%onboarding_welcome_work%' then
    body:=replace(body,'job.controller=p_controller','job.company=atum_private.company_host_company(p_controller,p_credential_digest)');
  elsif c.signature like '%onboarding_welcome_commit%' then
    body:=replace(body,'job.controller<>p_controller','welcome.company is distinct from atum_private.company_host_company(p_controller,p_credential_digest)');
  elsif c.signature like '%onboarding_welcome_ready%' then
    body:=replace(body,$s$atum_private.company_ai_current_state(ai)='ready'$s$,$s$ai.state='ready'$s$);
  elsif c.signature like '%project_reader_binding_v41%' then
    old:='select * into r from atum_private.company_project_readers'||chr(10)||'    where executor=p_executor for share;';
    if position(old in body)=0 then raise exception '0467 missing reader binding seam'; end if;
    body:=replace(body,old,'r:=atum_private.company_host_reader(p_controller,p_credential_digest,p_executor,p_input);');
    -- The host helper raises on absence; assignment does not set PL/pgSQL FOUND
    -- like the predecessor's SELECT INTO did. Do not retain that stale flag.
    body:=replace(body,'if not found or r.controller<>p_controller or ','if ');
    body:=replace(body,$s$or r.trust<>'active' or r.session_state<>'active'$s$,'');
  elsif c.signature like '%project_reader_receipt_commit_v4%' or c.signature like '%project_summary_commit_v4%' then
    -- The native contract has NO holder/lease fields. Keep exact key validation
    -- and every source/revision/evidence check in the reviewed body.
    body:=replace(body,'''holderId'',','');body:=replace(body,'''leaseToken'',','');
    body:=regexp_replace(body,E'    or p_input->>''holderId''!~[^\\n]*\\n','');
    body:=regexp_replace(body,E'    or length\\(coalesce\\(p_input->>''leaseToken''[^\\n]*\\n','');
    body:=regexp_replace(body,E'    or p_input->>''leaseToken''!~[^\\n]*\\n','');
    body:=replace(body,$s$v_holder:=(p_input->>'holderId')::uuid;$s$,'');
    body:=regexp_replace(body,E'r:=atum_private.company_project_reader_assert_term\\(p_controller,p_credential_digest,p_executor,\\n[^;]*;',
      'r:=atum_private.company_host_reader(p_controller,p_credential_digest,p_executor,p_input);');
    body:=replace(body,$s$or r.trust<>'active' or r.session_state<>'active'$s$,'');
    if c.signature like '%receipt_commit%' then
      -- A channel receipt has no file revision. The legacy v4 insert wrote 1
      -- unconditionally, violating its own ref_v4_check for channel sources.
      -- Keep the existing invariant (and file revision=1), not a weaker check.
      body:=replace(body,'s.file_ref_version,1,','s.file_ref_version,case when s.kind=''company_file'' then 1 end,');
      body:=replace(body,'company,project,source,reader,kind,state,','host_agent,host_generation,host_binding_revision,company,project,source,reader,kind,state,');
      body:=replace(body,'values(r.company,r.project,s.id,r.executor,','values(p_controller,(atum.company_host_binding(p_credential_digest)->>''generation'')::bigint,(atum.company_host_binding(p_credential_digest)->>''bindingRevision'')::bigint,r.company,r.project,s.id,r.executor,');
      body:=replace(body,'reader=excluded.reader,kind=excluded.kind,','host_agent=excluded.host_agent,host_generation=excluded.host_generation,host_binding_revision=excluded.host_binding_revision,reader=excluded.reader,kind=excluded.kind,');
    end if;
  end if;
  -- Rebind only selected function calls, never table/type names.
  for ref in select * from company_host_clones order by length(split_part(signature,'(',1)) desc loop
    if c.signature like '%evidence%' and ref.signature like '%card_document%' then continue; end if;
    body:=replace(body,split_part(ref.signature,'(',1)||'(',ref.new_name||'(');
  end loop;
  definition:=replace(definition,src,body);
  definition:=replace(definition,'CREATE OR REPLACE FUNCTION '||split_part(c.signature,'(',1)||'(', 'CREATE FUNCTION '||c.new_name||'(');
  -- These helpers invoke a short authority fence; never execute them READ ONLY.
  definition:=replace(definition,'STABLE SECURITY DEFINER','SECURITY DEFINER');
  execute definition;
 end loop;
end $clone$;

-- Current native source receipt: same source/publication/file facts, now bound to
-- the CoS runtime and its current channel observation rather than reader custody.
create function atum_private.company_host_source_witness(p_agent uuid,p_source uuid,p_room text,p_witness text,
  p_observed bigint,p_facts bigint) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.company_project_sources;cp atum_private.company_project_reader_source_checkpoints;
begin
 select * into s from atum_private.company_project_sources where id=p_source;
 select * into cp from atum_private.company_project_reader_source_checkpoints where source=p_source;
 return s.id is not null and atum_private.company_project_source_current(s.id)
   and atum_private.company_host_channel(p_agent,s.company,s.channel)
   and cp.source_epoch=s.source_epoch and cp.publication_generation=s.publication_generation
   and cp.valid_until>clock_timestamp() and cp.observed_stream_position=p_observed and cp.facts_stream_position=p_facts
   and p_room=atum_private.company_project_reader_ready_room(s.company,s.channel)
   and exists(select 1 from atum_private.company_ai_channel_memberships cm
     join atum_private.company_ai_service_observations o on o.company=cm.company and o.channel=cm.channel
       and o.principal=cm.agent and o.kind='company_cos' and o.membership='join'
     join atum.matrix_agents ma on ma.owner=cm.company and ma.principal=cm.agent
     join atum_private.company_ai_agents ai on ai.company=cm.company and ai.agent=cm.agent
     where cm.company=s.company and cm.channel=s.channel and cm.agent=p_agent and cm.desired
       and cm.assignment_epoch=ai.assignment_epoch and o.user_id=ma.matrix_user and o.room=p_room
       and cm.room=o.room and cm.reconciled_scope_digest=o.combined_scope_digest
       and cm.policy_witness=o.policy_witness and o.policy_witness=p_witness);
end $$;

-- Apply the one native membership witness substitution after the reviewed copy.
do $$ declare d text;s text;old text;new text;
begin
 select prosrc,pg_get_functiondef(oid) into s,d from pg_proc
   where oid='atum_private.ch_project_reader_receipt_commit_v4(uuid,text,uuid,jsonb)'::regprocedure;
 old:=substring(s from '(select \* into rm from atum_private.company_project_reader_memberships[\s\S]*?then raise exception ''matrix_denied''; end if;)');
 if old is null then raise exception '0467 native receipt membership seam missing'; end if;
 new:='if not coalesce(atum_private.company_host_source_witness(p_controller,s.id,p_input->>''roomId'',p_input->>''policyWitness'',(p_input->>''observedStreamPosition'')::bigint,(p_input->>''factsStreamPosition'')::bigint),false) then raise exception ''matrix_denied''; end if;';
 execute replace(d,s,replace(s,old,new));
end $$;

-- Preserve exact predecessors for down and keep human/UI reads on the same
-- publication store. Native receipts don't require a retired controller lease.
do $$ declare s text;d text;
begin
 select prosrc,pg_get_functiondef(oid) into s,d from pg_proc where oid='atum_private.company_project_reader_receipt_current(uuid,uuid,bigint,bigint,bigint)'::regprocedure;
 if md5(s) is distinct from '15d14dd23a39f8f2ffa7c9f7a57fae17' then raise exception '0467 receipt-current predecessor drift'; end if;
 execute replace(d,'FUNCTION atum_private.company_project_reader_receipt_current(','FUNCTION atum_private.ch_pre_receipt_current(');
end $$;
create or replace function atum_private.company_project_reader_receipt_current(p_reader uuid,p_source uuid,
  p_authority_generation bigint,p_source_generation bigint,p_assignment_epoch bigint) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare x atum_private.company_project_reader_receipts;s atum_private.company_project_sources;b jsonb;
begin
 select * into x from atum_private.company_project_reader_receipts where reader=p_reader and source=p_source;
 if x.host_agent is null then return atum_private.ch_pre_receipt_current(p_reader,p_source,p_authority_generation,p_source_generation,p_assignment_epoch); end if;
 begin b:=atum_private.company_host_agent_binding(x.host_agent); exception when others then return false; end;
 select * into s from atum_private.company_project_sources where id=p_source;
 return x.state='live' and x.company=(b->>'companyId')::uuid and b#>>'{audience,kind}'='company'
   and x.host_generation=(b->>'generation')::bigint and x.host_binding_revision=(b->>'bindingRevision')::bigint
   and x.authority_generation=p_authority_generation and x.source_generation=p_source_generation
   and x.assignment_epoch=p_assignment_epoch and x.source_epoch=s.source_epoch
   and x.publication_generation=s.publication_generation and x.checkpoint_valid_until>clock_timestamp()
   and x.observed_at>=clock_timestamp()-interval '5 minutes' and atum_private.company_project_source_current(s.id)
   and (s.kind='channel' and atum_private.company_host_source_witness(x.host_agent,s.id,x.room,x.policy_witness,x.observed_stream_position,x.facts_stream_position)
     or s.kind='company_file' and x.file_revision=1 and (
       s.file_ref_version=1 and exists(select 1 from atum_private.company_drive_files f where f.id=x.file and f.state='published' and f.sha256=x.file_sha256 and f.byte_size=x.file_size)
       or s.file_ref_version=2 and exists(select 1 from atum_private.company_drive_files_v12 f where f.id=x.file_v12 and f.state='ready' and f.sha256=x.file_sha256 and f.byte_size=x.file_size)));
end $$;

-- Fence only moved scopes on the legacy publisher path. Native copies above
-- retain the original business implementation, not these authentication wrappers.
do $$ declare s text;d text;
begin
 select prosrc,pg_get_functiondef(oid) into s,d from pg_proc where oid='atum_private.company_board_ai_binding(uuid)'::regprocedure;
 if md5(s) is distinct from '4d0c93e63ec75463b6a0c2f651933476' then raise exception '0467 board binding predecessor drift'; end if;
 execute replace(d,'FUNCTION atum_private.company_board_ai_binding(','FUNCTION atum_private.ch_pre_board_ai_binding(');
 select prosrc,pg_get_functiondef(oid) into s,d from pg_proc where oid='atum_private.company_onboarding_welcome_ready(uuid)'::regprocedure;
 if md5(s) is distinct from 'fa1e845e55e8a88ca0f43f62b07d8b65' then raise exception '0467 welcome predecessor drift'; end if;
 execute replace(d,'FUNCTION atum_private.company_onboarding_welcome_ready(','FUNCTION atum_private.ch_pre_welcome_ready(');
 select prosrc,pg_get_functiondef(oid) into s,d from pg_proc where oid='atum_private.company_project_reader_assert_term(uuid,text,uuid,uuid,text,bigint)'::regprocedure;
 if md5(s) is distinct from '980110935deb64d2cbee1e2863f7664c' then raise exception '0467 reader term predecessor drift'; end if;
 execute replace(d,'FUNCTION atum_private.company_project_reader_assert_term(','FUNCTION atum_private.ch_pre_reader_assert_term(');
end $$;
create or replace function atum_private.company_board_ai_binding(p_company uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
begin
 if exists(select 1 from atum_private.agent_runtime ar join atum_private.company_ai_agents ai on ai.agent=ar.agent and ai.company=ar.owner where ar.owner=p_company and ar.runtime='hermes') then return null; end if;
 return atum_private.ch_pre_board_ai_binding(p_company);
end $$;
create or replace function atum_private.company_onboarding_welcome_ready(p_company uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select not exists(select 1 from atum_private.agent_runtime ar join atum_private.company_ai_agents ai on ai.agent=ar.agent and ai.company=ar.owner where ar.owner=p_company and ar.runtime='hermes')
   and atum_private.ch_pre_welcome_ready(p_company)
$$;
create or replace function atum_private.company_project_reader_assert_term(p_controller uuid,p_digest text,p_executor uuid,p_holder uuid,p_token text,p_epoch bigint)
returns atum_private.company_project_readers language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if exists(select 1 from atum_private.company_project_readers r where r.executor=p_executor and r.host_agent is not null)
   then raise exception 'matrix_denied'; end if;
 return atum_private.ch_pre_reader_assert_term(p_controller,p_digest,p_executor,p_holder,p_token,p_epoch);
end $$;

create function atum.company_host_facts(p_credential text,p_kind text,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb;a uuid;c uuid;ch uuid;
begin
 b:=atum.company_host_binding(p_credential);a:=(b->>'agent')::uuid;c:=(b->>'companyId')::uuid;
 ch:=(p_input->>'channelId')::uuid;
 if b#>>'{audience,kind}'<>'company' or p_input->>'companyId' is distinct from c::text
   or not coalesce(atum_private.company_host_channel(a,c,ch),false) then raise exception 'matrix_denied'; end if;
 if p_kind='room' then return atum_private.ch_board_verified_room(a,p_credential,c,ch);
 elsif p_kind='event' then return atum_private.ch_board_verified_facts(a,p_credential,c,ch,p_input->>'roomId',p_input->>'senderUserId',(p_input->>'cardId')::uuid);
 end if;
 raise exception 'matrix_invalid';
end $$;

create function atum.company_host_execute(p_credential text,p_request jsonb,p_verified jsonb default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb;op text;input jsonb;source jsonb;job text;a uuid;c uuid;m uuid;ch uuid;
  v_result jsonb;v_reader uuid;v_cursor jsonb;r record;v_items jsonb:='[]';v_more boolean:=false;
begin
 b:=atum.company_host_binding(p_credential);
 if p_request->>'profile' is distinct from 'atum.company-host/1' or p_request->'binding' is distinct from b
   or not atum_private.json_keys_exact(p_request,array['profile','binding','processCredentialId','operationId','effectId','source','call'])
   or coalesce(p_request->>'processCredentialId','')!~'^[a-f0-9]{64}$'
   or coalesce(length(p_request->>'operationId'),0) not between 1 and 512
   or coalesce(length(p_request->>'effectId'),0) not between 1 and 512
   or not atum_private.json_keys_exact(p_request->'call',array['operation','payload']) then raise exception 'matrix_denied'; end if;
 a:=(b->>'agent')::uuid;c:=(b->>'companyId')::uuid;m:=(b->>'memberPrincipal')::uuid;
 op:=p_request#>>'{call,operation}';input:=p_request#>'{call,payload}';source:=p_request->'source';job:=source->>'purpose';
 if op not in ('company.read','channels.list','members.list','channel.members','board.list','board.revision','board.card','board.search','board.activity','board.evidence',
   'project.work','project.snapshot','project.checkpoint','project.receipt','project.summary','files.status','files.download','files.preview',
   'reminders.work','reminders.commit','welcome.work','welcome.commit') then raise exception 'matrix_invalid'; end if;
 if source->>'kind'='schedule' then
   if b#>>'{audience,kind}'<>'company' or not atum_private.json_keys_exact(source,array['kind','job','purpose','scheduledAt'])
     or jsonb_typeof(source->'job') is distinct from 'string'
     or coalesce(length(source->>'job'),0) not between 1 and 512
     or jsonb_typeof(source->'scheduledAt') is distinct from 'number' or (source->>'scheduledAt')!~'^[0-9]+$'
     or job is null or job not in ('company-attention','company-project-refresh','company-reminders','company-welcome')
     or job='company-reminders' and op not in ('reminders.work','reminders.commit')
     or job='company-welcome' and op not in ('welcome.work','welcome.commit')
     or job='company-attention' and (op in ('board.evidence','project.receipt','project.summary') or op like 'reminders.%' or op like 'welcome.%')
     or job='company-project-refresh' and (op like 'reminders.%' or op like 'welcome.%') then raise exception 'matrix_denied'; end if;
 elsif source->>'kind'='owner_turn' then
   if not atum_private.json_keys_exact(source,array['kind','room','event']) or coalesce(source->>'room','')!~'^!' or coalesce(source->>'event','')!~'^\$'
     or op like 'reminders.%' or op like 'welcome.%' then raise exception 'matrix_denied'; end if;
 else raise exception 'matrix_denied'; end if;
 if b#>>'{audience,kind}'='member' and (op='board.evidence' or op like 'project.%' or op like 'reminders.%' or op like 'welcome.%') then raise exception 'matrix_denied'; end if;
 if input ? 'companyId' and input->>'companyId' is distinct from c::text then raise exception 'matrix_denied'; end if;
 if op='company.read' then return atum_private.company_summary(m,c);
 elsif op in ('channels.list','members.list','channel.members') then
   ch:=(input->>'channelId')::uuid;
   if op='channel.members' and not coalesce(atum_private.company_host_channel(a,c,ch),false) then raise exception 'matrix_denied'; end if;
   v_cursor:=input->'cursor';
   return atum.company_workspace_list_v18(m,case when op='members.list' then 'members' when op='channel.members' then 'channel_members'
     when b#>>'{audience,kind}'='company' then 'public_channels' else 'admitted_channels' end,c,ch,
     (v_cursor->>'rank')::integer,(v_cursor->>'createdAt')::timestamptz,(v_cursor->>'id')::uuid,(input->>'limit')::integer);
 elsif op='board.list' then return atum_private.ch_board_list_v11(a,c,input);
 elsif op='board.revision' then return atum_private.ch_board_view(a,c);
 elsif op='board.card' then return atum_private.ch_board_card_read_v11(a,c,(input->>'cardId')::uuid);
 elsif op='board.search' then return atum_private.ch_board_search_v11(a,c,input);
 elsif op='board.activity' then return atum_private.ch_board_activity_v11(a,c,input);
 elsif op='board.evidence' then
   if not coalesce(atum_private.company_host_channel(a,c,(input->>'channelId')::uuid),false)
     or p_verified->>'companyId' is distinct from c::text or p_verified->>'agentPrincipal' is distinct from a::text then raise exception 'matrix_denied'; end if;
   if input#>>'{proposal,projectId}' is not null and not atum_private.company_host_project_visible(a,c,(input#>>'{proposal,projectId}')::uuid) then raise exception 'matrix_denied';end if;
   if input->>'cardId' is not null and exists(select 1 from atum_private.company_board_cards card where card.company=c and card.id=(input->>'cardId')::uuid and not atum_private.ch_board_card_visible(a,card)) then raise exception 'matrix_denied'; end if;
   -- Existing accepted human decisions cannot be downgraded to Suggested by an
   -- ambiguous/peer signal. Retractions retain the native invalidation path;
   -- accepted status changes require a verified owner/admin or current assignee.
   if p_verified->>'acceptanceKind'<>'redacted' and exists(select 1 from atum_private.company_board_cards card
     where card.company=c and card.id=(input->>'cardId')::uuid and card.status<>'suggested' and (
       not (input->'proposal' ? 'status') or p_verified->>'acceptanceKind' in ('peer_request','ambiguous')
       or not (atum_private.company_role_v13((p_verified->>'memberPrincipal')::uuid,c) in ('owner','admin')
         or exists(select 1 from atum_private.company_board_card_members cm where cm.company=c and cm.card=card.id
           and cm.member=(p_verified->>'memberPrincipal')::uuid and cm.relation='owner')))) then raise exception 'matrix_denied';end if;
   v_result:=atum_private.ch_board_evidence_v11(a,p_credential,input,p_verified);
   if v_result->'card' is not null and v_result->'card'<>'null'::jsonb then
     v_result:=jsonb_set(v_result,'{card}',atum_private.ch_board_card_document(a,c,(v_result#>>'{card,cardId}')::uuid));
   end if;
   return v_result;
 elsif op='project.work' then
   -- Existing reader rows identify the publication store, not an execution lease.
   for r in select pr.* from atum_private.company_project_readers pr where pr.company=c and pr.host_agent=a and pr.assignment_state='active'
     and ((input->>'cursor') is null or pr.project>(input->>'cursor')::uuid) order by pr.project limit 101 loop
     perform atum_private.company_host_project_allowed(a,c,r.project);
     if jsonb_array_length(v_items)>=100 then v_more:=true;exit;end if;
     select jsonb_build_object('companyId',c,'projectId',r.project,'executorId',r.executor,'assignmentEpoch',r.assignment_epoch,
       'authorityGeneration',b->'authorityGeneration','sourceGeneration',ss.generation,
       'publicationGeneration',greatest(1,max(s.publication_generation)),'boardRevision',board.revision,
       'projectionRevision',ps.projection_revision,'sources',jsonb_agg(atum_private.company_project_source_ref_v4(s) order by s.kind,s.id)) into v_result
     from atum_private.company_project_source_sets ss join atum_private.company_project_sources s on s.company=ss.company and s.project=ss.project
       and atum_private.company_project_source_current(s.id)
     join atum_private.company_boards board on board.company=ss.company
     join atum_private.company_project_summary_sets_v4 ps on ps.company=ss.company and ps.project=ss.project
     where ss.company=c and ss.project=r.project group by ss.generation,board.revision,ps.projection_revision;
     if v_result is not null then v_items:=v_items||jsonb_build_array(v_result);end if;
   end loop;
   return jsonb_build_object('schemaVersion',4,'items',v_items,'nextCursor',case when v_more then v_items->-1->>'projectId' end);
 elsif op like 'project.%' then
   select executor into v_reader from atum_private.company_project_readers where company=c and project=(input->>'projectId')::uuid;
   if v_reader is null then raise exception 'matrix_denied'; end if;
   if op='project.snapshot' then return atum_private.ch_project_reader_snapshot_v41(a,p_credential,v_reader,input);
   elsif op='project.checkpoint' then return atum_private.ch_project_reader_checkpoint_read_v41(a,p_credential,v_reader,input);
   elsif op='project.receipt' then return atum_private.ch_project_reader_receipt_commit_v4(a,p_credential,v_reader,input);
   elsif op='project.summary' then return atum_private.ch_project_summary_commit_v4(a,p_credential,v_reader,input);end if;
 elsif op like 'files.%' then
   if input#>>'{file,company_id}' is distinct from c::text or input#>>'{file,audience,kind}' is distinct from 'channel'
     or not coalesce(atum_private.company_host_channel(a,c,(input#>>'{file,audience,channel_id}')::uuid),false) then raise exception 'matrix_denied'; end if;
   if op='files.status' then return atum.company_drive_file_status_v12(m,input);
   elsif op='files.download' then return atum.company_drive_file_download_grant_v12(m,input);
   elsif op='files.preview' then return atum.company_drive_file_preview_v12(m,input);end if;
 elsif op='reminders.work' then
   v_result:=atum_private.ch_board_reminders_v11(a,p_credential,(input->>'cursor')::uuid);
   if exists(select 1 from jsonb_array_elements(v_result->'items') item where item->>'companyId' is distinct from c::text
     or item#>>'{target,kind}'='source_thread' and not coalesce(atum_private.company_host_channel(a,c,(item#>>'{target,channelId}')::uuid),false)) then raise exception 'matrix_denied';end if;
   return v_result;
 elsif op='reminders.commit' then
   if not exists(select 1 from atum_private.company_board_reminder_occurrences o where o.id=(input->>'occurrenceId')::uuid and o.company=c
     and (o.target_kind='board_attention' and input->>'outcome'='suppressed' or o.target_kind='source_thread' and atum_private.company_host_channel(a,c,o.target_channel))) then raise exception 'matrix_denied';end if;
   return atum_private.ch_board_reminder_commit_v11(a,p_credential,input);
 elsif op='welcome.work' then return atum_private.ch_onboarding_welcome_work(a,p_credential,(input->>'cursor')::uuid);
 elsif op='welcome.commit' then return atum_private.ch_onboarding_welcome_commit(a,p_credential,input);
 end if;
 raise exception 'matrix_invalid';
end $$;

-- Platform/coordinator only. No host HTTP route exposes this transition. The
-- caller must hold actual old-reader physical fence evidence, as with G12 finish.
create function atum.company_host_project_bind(p_company uuid,p_project uuid,p_agent uuid,p_assignment_epoch bigint,p_fence jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb;r atum_private.company_project_readers;
begin
 b:=atum_private.company_host_agent_binding(p_agent);
 if b->>'companyId' is distinct from p_company::text or b#>>'{audience,kind}'<>'company'
   or not coalesce(p_fence @> '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true}'::jsonb,false) then raise exception 'matrix_denied';end if;
 select * into r from atum_private.company_project_readers where company=p_company and project=p_project for update;
 if not found or r.assignment_state<>'active' or r.assignment_epoch is distinct from p_assignment_epoch
   or r.lease_expires>clock_timestamp() then raise exception 'matrix_denied';end if;
 if r.host_agent is not null then
   if r.host_agent is distinct from p_agent then raise exception 'matrix_denied';end if;
   return jsonb_build_object('executorId',r.executor,'assignmentEpoch',r.assignment_epoch);
 end if;
 update atum_private.company_project_readers set host_agent=p_agent,assignment_epoch=assignment_epoch+1,
   lease_holder=null,lease_token=null,lease_acquired=null,lease_expires=null,lease_generation=lease_generation+1
   where company=p_company and project=p_project returning * into r;
 perform atum_private.company_host_project_allowed(p_agent,p_company,p_project);
 return jsonb_build_object('executorId',r.executor,'assignmentEpoch',r.assignment_epoch);
end $$;

-- Internal Shell checkpoint acquisition uses the adopted MAS chat-view session
-- and Matrix sync reader. The host request never supplies record/provenance.
create function atum.company_host_checkpoint(p_credential text,p_request jsonb,p_record jsonb default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb;input jsonb;target jsonb;ma atum.matrix_agents;v_executor uuid;
begin
 b:=atum.company_host_binding(p_credential);
 if p_request->'binding' is distinct from b or p_request#>>'{call,operation}' is distinct from 'project.checkpoint'
   or b#>>'{audience,kind}'<>'company' then raise exception 'matrix_denied';end if;
 -- Reuse closed dispatch to validate source and revision binding before I/O.
 perform atum.company_host_execute(p_credential,p_request,null);
 input:=p_request#>'{call,payload}';v_executor:=(input->>'executorId')::uuid;
 if p_record is null then
   target:=atum_private.ch_project_reader_checkpoint_source_v41((b->>'agent')::uuid,p_credential,v_executor,input);
   select * into ma from atum.matrix_agents where owner=(b->>'companyId')::uuid and principal=(b->>'agent')::uuid;
   return jsonb_build_object('roomId',target->'roomId','readerUserId',ma.matrix_user,'principal',ma.principal,'issuer',ma.issuer,'masUser',ma.mas_user);
 end if;
 return atum_private.ch_project_reader_checkpoint_record_v41((b->>'agent')::uuid,p_credential,v_executor,input||p_record);
end $$;

-- A controller serving other unmoved projects must not reacquire a moved
-- reader's session/lease after physical cutover. Withdrawal/cleanup stays legal.
create function atum_private.company_host_reader_fence() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if new.host_agent is not null and tg_op='UPDATE' and (
   new.lease_token is not null and new.lease_token is distinct from old.lease_token
   or new.lease_expires>clock_timestamp() and new.lease_expires is distinct from old.lease_expires
   or new.session_operation is not null and new.session_operation is distinct from old.session_operation
   or new.session_id is not null and new.session_id is distinct from old.session_id
   or new.session_expires>clock_timestamp() and new.session_expires is distinct from old.session_expires
   or new.session_state in ('creating','rotating','active') and new.session_state is distinct from old.session_state
   or new.trust='active' and new.trust is distinct from old.trust) then raise exception 'matrix_denied';end if;
 return new;
end $$;
create trigger company_host_reader_fence before update on atum_private.company_project_readers
 for each row execute function atum_private.company_host_reader_fence();

-- Every cloned/helper entry is private; public RPCs are the closed domain,
-- checkpoint/facts and coordinator-only project-cutover seams, never a proxy.
do $$ declare f regprocedure;begin
 for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace
   where n.nspname='atum_private' and (p.proname like 'company_host_%' or p.proname like 'ch\_%' escape '\') loop
   execute format('revoke all on function %s from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress',f);
 end loop;
end $$;
revoke all on function atum.company_host_binding(text),atum.company_host_facts(text,text,jsonb),atum.company_host_execute(text,jsonb,jsonb),atum.company_host_checkpoint(text,jsonb,jsonb),atum.company_host_project_bind(uuid,uuid,uuid,bigint,jsonb) from public,anon,authenticated;
grant execute on function atum.company_host_binding(text),atum.company_host_facts(text,text,jsonb),atum.company_host_execute(text,jsonb,jsonb),atum.company_host_checkpoint(text,jsonb,jsonb),atum.company_host_project_bind(uuid,uuid,uuid,bigint,jsonb) to service_role;

-- Migration metadata only, closed to callers. Down validates every successor
-- body and refuses occupied native state instead of discarding domain evidence.
create table atum_private.company_host_migration_functions(signature text primary key,body_md5 text not null,predecessor text);
alter table atum_private.company_host_migration_functions enable row level security;
revoke all on atum_private.company_host_migration_functions from public,anon,authenticated,service_role;
insert into atum_private.company_host_migration_functions
select p.oid::regprocedure::text,md5(p.prosrc),null from pg_proc p join pg_namespace n on n.oid=p.pronamespace
 where (n.nspname='atum_private' and (p.proname like 'company_host_%' or p.proname like 'ch\_%' escape '\'))
 or (n.nspname='atum' and p.proname in ('company_host_binding','company_host_execute','company_host_facts','company_host_checkpoint','company_host_project_bind'));
insert into atum_private.company_host_migration_functions
select original,md5(p.prosrc),replace(pg_get_functiondef(b.oid),'FUNCTION '||split_part(backup,'(',1)||'(','FUNCTION '||split_part(original,'(',1)||'(')
 from (values
  ('atum_private.company_board_ai_binding(uuid)','atum_private.ch_pre_board_ai_binding(uuid)'),
  ('atum_private.company_onboarding_welcome_ready(uuid)','atum_private.ch_pre_welcome_ready(uuid)'),
  ('atum_private.company_project_reader_assert_term(uuid,text,uuid,uuid,text,bigint)','atum_private.ch_pre_reader_assert_term(uuid,text,uuid,uuid,text,bigint)'),
  ('atum_private.company_project_reader_receipt_current(uuid,uuid,bigint,bigint,bigint)','atum_private.ch_pre_receipt_current(uuid,uuid,bigint,bigint,bigint)')) v(original,backup)
 join pg_proc p on p.oid=original::regprocedure join pg_proc b on b.oid=backup::regprocedure;
notify pgrst,'reload schema';
commit;
