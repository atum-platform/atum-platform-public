-- 0432: card-first company CoS profiles. No handle rename or controller tools.
-- Production predecessor hashes and absent held name authority: see session log.
begin;
set local lock_timeout='10s';
do $baseline$ begin
 if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.company_ai_view(uuid,uuid)'))) is distinct from 'f0c9cb89db198c300686874ccfa56836' then raise exception '0432 predecessor drift: atum_private.company_ai_view';end if;
 if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.company_board_welcome_seed(uuid)'))) is distinct from '8c72d015c6d045a48a631a2480141875' then raise exception '0432 predecessor drift: atum_private.company_board_welcome_seed';end if;
 if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.company_onboarding_channel_insert()'))) is distinct from '26a7f796a4ce9650b18b56debf9b24cc' then raise exception '0432 predecessor drift: atum_private.company_onboarding_channel_insert';end if;
 if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.company_ai_assignment_work(uuid,text,text)'))) is distinct from '05c63d21781a607bd7b803aaedd548f2' then raise exception '0432 predecessor drift: atum.company_ai_assignment_work';end if;
 if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.company_private_cos_identity_plan(uuid,text,uuid,jsonb)'))) is distinct from '90aa98246cca0feb4a9df04133e3b993' then raise exception '0432 identity plan drift';end if;
end $baseline$;
alter table atum_private.company_ai_agents
 add column display_name text, add column avatar_mxc text,
 add column notes text not null default '', add column profile_revision bigint not null default 1
 check(profile_revision between 1 and 9007199254740991);
alter table atum_private.company_private_cos_pairs
 add column name_override text, add column member_notes text not null default '',
 add column profile_revision bigint not null default 1 check(profile_revision between 1 and 9007199254740991);
-- Retired identities keep their pre-profile visible literal; do not rename them.
update atum_private.company_ai_agents a set display_name=case when w.retired_at is null then w.display_name||' CoS' else 'Chief of Staff' end
 from atum_private.company_workspaces w where w.principal=a.company;
alter table atum_private.company_ai_agents alter column display_name set not null;
alter table atum_private.company_ai_agents add check(char_length(display_name) between 1 and 128),
 add check(char_length(notes)<=16000), add check(avatar_mxc is null or
 (char_length(avatar_mxc)<=1024 and avatar_mxc ~ '^mxc://[^/[:space:]]+/[^/[:space:]]+$'));
alter table atum_private.company_private_cos_pairs add check(name_override is null or char_length(name_override) between 1 and 128),
 add check(char_length(member_notes)<=16000);

-- Reuse only the prod-present display-name bound and safe-memory sanitizer.
-- Installing held migrations must never change this authority implicitly.
create function atum_private.company_cos_name_accept(p_name text) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v text:=btrim(p_name);
begin
 if v is null or char_length(v) not between 1 and 80
   or atum.safe_memory_origin_display_name(v,'') is distinct from v
   then raise exception 'matrix_invalid';end if;
 return v;
exception when sqlstate '22023' then raise exception 'matrix_invalid';
end $$;
create function atum_private.company_cos_name(p_company uuid) returns text
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select coalesce((select display_name from atum_private.company_ai_agents where company=p_company),
 (select display_name||' CoS' from atum_private.company_workspaces where principal=p_company))
$$;
create function atum_private.company_cos_agent_seed() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if new.display_name is null then new.display_name:=atum_private.company_cos_name(new.company);end if;
 return new;
end $$;
create trigger company_cos_agent_seed before insert on atum_private.company_ai_agents
 for each row execute function atum_private.company_cos_agent_seed();
create or replace function atum_private.company_ai_view(p_actor uuid,p_company uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.company_ai_agents; m atum.matrix_agents; can_manage boolean;
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  select * into a from atum_private.company_ai_agents where company=p_company;
  select * into m from atum.matrix_agents where owner=p_company and principal=a.agent;
  if a.company is null or m.principal is null then
    raise exception 'matrix_unavailable' using errcode='PT503';
  end if;
  select owner=p_actor into can_manage from atum_private.company_workspaces where principal=p_company;
  return jsonb_build_object('schemaVersion',1,'companyId',p_company,
    'agent',jsonb_build_object('principal',a.agent,'userId',m.matrix_user,'displayName',a.display_name),
    'displayName',a.display_name,'role','chief_of_staff','handle',(atum.alias_of(a.agent)->>'handle'),
    'profileRevision',a.profile_revision,'avatarMxc',a.avatar_mxc,'notes',a.notes,
    'enabled',a.enabled,'revision',a.revision,'state',atum_private.company_ai_current_state(a),
    'canManage',coalesce(can_manage,false));
end $$;
create function atum.company_ai_profile_read(p_actor uuid,p_company uuid) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select atum_private.company_ai_view(p_actor,p_company)||jsonb_build_object(
  'canEditProfile',atum_private.company_role_v13(p_actor,p_company) in ('owner','admin'))
$$;
create function atum.company_private_cos_profile_read(p_actor uuid,p_company uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.company_private_cos_pairs;a atum_private.company_ai_agents;
 agent_id uuid;
begin
 perform atum_private.company_role_v13(p_actor,p_company);
 select * into p from atum_private.company_private_cos_pairs where company=p_company and member=p_actor
  and state in ('uncreated','preparing','ready');
 if not found then raise exception 'matrix_denied';end if;
 select * into a from atum_private.company_ai_agents where company=p_company;
 select agent into agent_id from atum_private.company_private_cos_identity_jobs where membership_incarnation=p.membership_incarnation;
 return jsonb_build_object('schemaVersion',1,'pair',atum_private.company_private_cos_pair_json(p),
  'displayName',coalesce(p.name_override,atum_private.company_cos_name(p_company)),
  'role','chief_of_staff','handle',(atum.alias_of(agent_id)->>'handle'),
  'profileRevision',p.profile_revision,'nameInherited',p.name_override is null,
  'avatarMxc',a.avatar_mxc,'notes',coalesce(a.notes,''),'memberNotes',p.member_notes);
end $$;
create table atum_private.company_cos_profile_requests(
 actor uuid not null,request uuid not null,company uuid not null,kind text not null,
 incarnation uuid,input jsonb not null,result jsonb not null,
 primary key(actor,request));
alter table atum_private.company_cos_profile_requests enable row level security;
revoke all on atum_private.company_cos_profile_requests from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create function atum.company_ai_profile_write(p_actor uuid,p_company uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare prior atum_private.company_cos_profile_requests;v_result jsonb;v_request uuid;
 v_revision bigint;v_incarnation uuid;v_name text;
begin
 if p_input is null or jsonb_typeof(p_input)<>'object' or not p_input ?& array['schemaVersion', 'requestId', 'expectedRevision']
  or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('schemaVersion','requestId','expectedRevision','displayName','notes','avatarMxc'))
  or p_input->'schemaVersion'<>'1'::jsonb or not atum_private.json_uuid(p_input->'requestId')
  or atum_private.json_int(p_input->'expectedRevision',1,9007199254740990) is null
  or not p_input ?| array['displayName', 'notes', 'avatarMxc'] then raise exception 'matrix_invalid';end if;
 perform 1 from atum_private.company_workspaces where principal=p_company and retired_at is null for share;
 if not found then raise exception 'matrix_denied';end if;
 perform 1 from atum_private.company_memberships where company=p_company and member=p_actor and state='active' for share;
 if atum_private.company_role_v13(p_actor,p_company) not in ('owner','admin') then raise exception 'matrix_denied';end if;
 v_request:=(p_input->>'requestId')::uuid;
 perform pg_advisory_xact_lock(hashtextextended('cos-profile:'||p_actor::text||':'||v_request::text,432));
 select * into prior from atum_private.company_cos_profile_requests where actor=p_actor and request=v_request;
 if found then
  if prior.company<>p_company or prior.kind<>'company' or prior.input<>p_input then
   raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  return prior.result;
 end if;
 select profile_revision into v_revision from atum_private.company_ai_agents where company=p_company for update;
 if not found then raise exception 'matrix_unavailable' using errcode='PT503';end if;
 if v_revision<>(p_input->>'expectedRevision')::bigint then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
 if p_input ? 'displayName' then
  if jsonb_typeof(p_input->'displayName')<>'string' then raise exception 'matrix_invalid';end if;
  v_name:=atum_private.company_cos_name_accept(p_input->>'displayName');
 end if;
 if p_input ? 'notes' and (jsonb_typeof(p_input->'notes')<>'string' or char_length(p_input->>'notes')>16000) then raise exception 'matrix_invalid';end if;
 if p_input ? 'avatarMxc' and p_input->'avatarMxc'<>'null'::jsonb and
  (jsonb_typeof(p_input->'avatarMxc')<>'string' or char_length(p_input->>'avatarMxc')>1024
   or (p_input->>'avatarMxc') !~ '^mxc://[^/[:space:]]+/[^/[:space:]]+$') then raise exception 'matrix_invalid';end if;
 update atum_private.company_ai_agents set display_name=case when p_input ? 'displayName' then v_name else display_name end,
 notes=case when p_input ? 'notes' then p_input->>'notes' else notes end,
 avatar_mxc=case when p_input ? 'avatarMxc' then p_input->>'avatarMxc' else avatar_mxc end,
 profile_revision=profile_revision+1 where company=p_company;
 v_result:=atum.company_ai_profile_read(p_actor,p_company);
 insert into atum_private.company_cos_profile_requests values(p_actor,v_request,p_company,'company',v_incarnation,p_input,v_result);
 return v_result;
end $$;
create function atum.company_private_cos_profile_write(p_actor uuid,p_company uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare prior atum_private.company_cos_profile_requests;v_result jsonb;v_request uuid;
 v_revision bigint;v_incarnation uuid;v_name text;
begin
 if p_input is null or jsonb_typeof(p_input)<>'object' or not p_input ?& array['schemaVersion', 'requestId', 'expectedRevision', 'membershipIncarnation']
  or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('schemaVersion','requestId','expectedRevision','membershipIncarnation','nameOverride','memberNotes'))
  or p_input->'schemaVersion'<>'1'::jsonb or not atum_private.json_uuid(p_input->'requestId')
  or atum_private.json_int(p_input->'expectedRevision',1,9007199254740990) is null
  or not p_input ?| array['nameOverride', 'memberNotes'] then raise exception 'matrix_invalid';end if;
 perform atum_private.company_role_v13(p_actor,p_company);
 if not atum_private.json_uuid(p_input->'membershipIncarnation') then raise exception 'matrix_invalid';end if;
 v_incarnation:=(p_input->>'membershipIncarnation')::uuid;
 perform 1 from atum_private.company_memberships where company=p_company and member=p_actor and state='active' for share;
 if not found then raise exception 'matrix_denied';end if;
 perform 1 from atum_private.company_private_cos_pairs where company=p_company and member=p_actor
  and membership_incarnation=v_incarnation and state in ('uncreated','preparing','ready') for update;
 if not found then raise exception 'matrix_denied';end if;
 v_request:=(p_input->>'requestId')::uuid;
 perform pg_advisory_xact_lock(hashtextextended('cos-profile:'||p_actor::text||':'||v_request::text,432));
 select * into prior from atum_private.company_cos_profile_requests where actor=p_actor and request=v_request;
 if found then
  if prior.company<>p_company or prior.kind<>'private' or prior.input<>p_input then
   raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  return prior.result;
 end if;
 select profile_revision into v_revision from atum_private.company_private_cos_pairs where company=p_company and member=p_actor and membership_incarnation=v_incarnation for update;
 if not found then raise exception 'matrix_unavailable' using errcode='PT503';end if;
 if v_revision<>(p_input->>'expectedRevision')::bigint then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
 if p_input ? 'nameOverride' then
  if p_input->'nameOverride'<>'null'::jsonb and jsonb_typeof(p_input->'nameOverride')<>'string' then raise exception 'matrix_invalid';end if;
  if p_input->'nameOverride'<>'null'::jsonb then v_name:=atum_private.company_cos_name_accept(p_input->>'nameOverride');end if;
 end if;
 if p_input ? 'memberNotes' and (jsonb_typeof(p_input->'memberNotes')<>'string' or char_length(p_input->>'memberNotes')>16000) then raise exception 'matrix_invalid';end if;
 update atum_private.company_private_cos_pairs set name_override=case when p_input ? 'nameOverride' then v_name else name_override end,
 member_notes=case when p_input ? 'memberNotes' then p_input->>'memberNotes' else member_notes end,
 profile_revision=profile_revision+1 where company=p_company and member=p_actor and membership_incarnation=v_incarnation;
 v_result:=atum.company_private_cos_profile_read(p_actor,p_company);
 insert into atum_private.company_cos_profile_requests values(p_actor,v_request,p_company,'private',v_incarnation,p_input,v_result);
 return v_result;
end $$;
create or replace function atum_private.company_board_welcome_seed(p_company uuid)
returns integer language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.company_boards;v_agent uuid;v_locale text;v_key text;v_status text;
  v_card uuid;v_event uuid;v_request uuid;v_now timestamptz:=clock_timestamp();
  v_copy jsonb;v_provenance jsonb;v_seeded integer:=0;v_version smallint;v_checklist jsonb;v_changes jsonb;
begin
  if p_company is null then raise exception 'matrix_invalid';end if;
  perform pg_advisory_xact_lock(hashtextextended('company-board-welcome:'||p_company::text,343));
  select * into b from atum_private.company_boards where company=p_company for update;
  if not found then raise exception 'matrix_denied';end if;
  if exists(select 1 from atum_private.company_board_cards c where c.company=p_company) then return 0;end if;
  select j.agent into v_agent from atum_private.company_ai_identity_jobs j where j.company=p_company;
  if v_agent is null then raise exception '0368 refused: company Chief of Staff identity is absent';end if;
  select onboarding_seed_version,onboarding_locale into v_version,v_locale
    from atum_private.company_workspaces where principal=p_company;
  for v_key,v_status in
    select * from (select * from (values
      ('how_to'::text,'to_do'::text),('suggestion'::text,'suggested'::text),
      ('getting_started'::text,'to_do'::text)) v(key,status) where v_version=2
      union all select * from (values
      ('how_to'::text,'to_do'::text),('suggestion'::text,'suggested'::text),('ready'::text,'done'::text)) v(key,status)
      where v_version=1) seed
  loop
    v_card:=md5('atum.company-board.welcome/'||v_version::text||':card:'||p_company::text||':'||v_key)::uuid;
    v_event:=md5('atum.company-board.welcome/'||v_version::text||':event:'||p_company::text||':'||v_key)::uuid;
    v_request:=md5('atum.company-board.welcome/'||v_version::text||':request:'||p_company::text||':'||v_key)::uuid;
    v_copy:=atum_private.company_board_welcome_copy(v_locale,v_key);v_checklist:='[]'::jsonb;
    if v_key='getting_started' then
      select jsonb_agg(jsonb_build_object(
        'itemId',md5('atum.company-board.welcome/2:item:'||p_company::text||':'||role.key)::uuid,
        'text',case when role.key='ask' then case when v_locale='vi' then 'Hỏi @' else 'Ask @' end||atum_private.company_cos_name(p_company) else item.text end,'order',item.ordinal-1,'done',false,'completedBy',null,'completedAt',null)
        order by item.ordinal) into v_checklist
      from jsonb_array_elements_text(v_copy->'items') with ordinality item(text,ordinal)
      join (values(1::bigint,'invite'::text),(2,'channel'),(3,'ask'),(4,'capture'),(5,'search')) role(ordinal,key)
        on role.ordinal=item.ordinal;
    end if;
    v_provenance:=atum_private.company_board_provenance(p_company,v_agent,'cos',v_event,v_now);
    insert into atum_private.company_board_cards(
      company,board,id,display_key,title,description,status,publication_kind,field_provenance,
      origin,created_actor,updated_actor,welcome,priority,checklist,extension_provenance,created_at,updated_at)
    values(p_company,b.id,v_card,'tsk_'||substr(md5('welcome/'||v_version::text||':'||p_company::text||':'||v_key),1,12),
      v_copy->>'title',v_copy->>'description',v_status,'company',
      jsonb_build_object('title',v_provenance,'description',v_provenance,'owners',v_provenance,
        'due',v_provenance,'status',v_provenance,'projectTag',null),
      'cos',v_agent,v_agent,true,'normal',v_checklist,
      jsonb_build_object('priority',v_provenance,'checklist',v_provenance,'attachments',v_provenance),v_now,v_now);
    v_changes:=jsonb_build_array(
      atum_private.company_board_event_change('title',null,jsonb_build_object('field','title','value',v_copy->>'title'),v_provenance),
      atum_private.company_board_event_change('status',null,jsonb_build_object('field','status','value',v_status),v_provenance));
    if v_copy->>'description' is not null then v_changes:=v_changes||jsonb_build_array(
      atum_private.company_board_event_change('description',null,jsonb_build_object('field','description','value',v_copy->>'description'),v_provenance));end if;
    if v_checklist<>'[]'::jsonb then v_changes:=v_changes||jsonb_build_array(
      atum_private.company_board_event_change('checklist',null,jsonb_build_object('field','checklist','value',v_checklist),v_provenance));end if;
    insert into atum_private.company_board_events(
      id,company,board,card,card_revision,request,operation,origin,actor,changes,created_at)
    values(v_event,p_company,b.id,v_card,1,v_request,'create','cos',v_agent,v_changes,v_now);
    v_seeded:=v_seeded+1;
  end loop;
  update atum_private.company_boards set revision=revision+v_seeded,updated_at=v_now where company=p_company;
  return v_seeded;
end $$;
create or replace function atum_private.company_onboarding_channel_insert() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare w atum_private.company_workspaces;b atum_private.company_boards;j atum_private.company_ai_identity_jobs;
  v_card uuid;v_body text;v_name text;
begin
  if new.system_key is distinct from 'default' then return new;end if;
  perform atum_private.company_onboarding_random_channel(new.company);
  select * into w from atum_private.company_workspaces where principal=new.company;
  if w.onboarding_seed_version<>2 then return new;end if;
  select * into b from atum_private.company_boards where company=new.company;
  select * into j from atum_private.company_ai_identity_jobs where company=new.company;
  v_card:=md5('atum.company-board.welcome/2:card:'||new.company::text||':getting_started')::uuid;
  if b.company is null or j.company is null or not exists(select 1 from atum_private.company_board_cards
      where company=new.company and id=v_card) then raise exception '0368 onboarding seed incomplete';end if;
  -- At most 120 name characters + 112 fixed characters, below the 240-char check.
  -- PostgreSQL left(text,n) truncates characters safely, never a UTF-8 byte sequence.
  v_name:=left(atum_private.company_cos_name(new.company),120);
  v_body:=case when w.onboarding_locale='vi'
    then 'Chào bạn, mình là '||v_name||', Chief of Staff của bạn. Hãy kể công ty làm gì để mình giúp công việc tiến triển.'
    else 'Hi, I’m '||v_name||', your Chief of Staff. Tell me what the company does and I’ll keep things moving.' end;
  insert into atum_private.company_onboarding_welcomes(
    id,company,channel,board,card,agent,executor,locale,body,transaction_id)
  values(md5('atum.company-welcome/1:'||new.company::text)::uuid,new.company,new.id,b.id,v_card,
    j.agent,j.executor,w.onboarding_locale,v_body,
    'atum-company-welcome-'||md5('atum.company-welcome/1:txn:'||new.company::text))
  on conflict(company) do nothing;
  return new;
end $$;
create or replace function atum.company_ai_assignment_work(
  p_controller uuid,p_credential_digest text,p_cursor text default null
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare after_company uuid; work jsonb; items jsonb; next_cursor text;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or p_cursor is not null and p_cursor !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then
    raise exception 'matrix_denied';
  end if;
  after_company:=p_cursor::uuid;
  update atum_private.company_ai_identity_jobs j set controller=p_controller
    where j.company in (
      select candidate.company from atum_private.company_ai_identity_jobs candidate
      left join atum_private.cloud_controllers current_controller on current_controller.id=candidate.controller
      where candidate.state='desired' and (after_company is null or candidate.company>after_company)
        and (candidate.controller is null or not coalesce(current_controller.active,false)
          or current_controller.retired_at is not null)
      order by candidate.company limit 100
    );
  with page as (
    select j.*,row_number() over(order by j.company) position
    from atum_private.company_ai_identity_jobs j
    where j.controller=p_controller and (after_company is null or j.company>after_company)
    order by j.company limit 101
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'companyId',p.company,'agentPrincipal',p.agent,'executorId',p.executor,
      'username',p.username,'displayName',atum_private.company_cos_name(p.company),'assignmentEpoch',1
    ) order by p.company) filter(where p.position<=100 and p.state='desired'),'[]'::jsonb),
    case when count(*)>100 then (jsonb_agg(p.company::text order by p.company)
      filter(where p.position=100))->>0 else null end into work,next_cursor from page p;
  with page as (
    select j.company,row_number() over(order by j.company) position
    from atum_private.company_ai_identity_jobs j
    where j.controller=p_controller and (after_company is null or j.company>after_company)
    order by j.company limit 100
  )
  select coalesce(jsonb_agg(atum_private.company_ai_binding_private(a) order by a.company),'[]'::jsonb)
    into items from page p join atum_private.company_ai_agents a on a.company=p.company;
  return jsonb_build_object('schemaVersion',1,'items',items,'nextCursor',next_cursor,'_identityWork',work);
end $$;

create or replace function atum.company_private_cos_identity_plan(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare j atum_private.company_private_cos_identity_jobs;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array['schemaVersion','membershipIncarnation'])
    or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'membershipIncarnation')
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_invalid';end if;
  select * into j from atum_private.company_private_cos_identity_jobs where executor=p_executor
    and controller=p_controller and membership_incarnation=(p_input->>'membershipIncarnation')::uuid for update;
  if not found or j.state='retired' then raise exception 'matrix_denied';end if;
  return jsonb_build_object('schemaVersion',1,'membershipIncarnation',j.membership_incarnation,
    'executorId',j.executor,'agentPrincipal',j.agent,'homeId',j.home,'username',j.username,'displayName',coalesce((select name_override from atum_private.company_private_cos_pairs where membership_incarnation=j.membership_incarnation),atum_private.company_cos_name(j.company)),
    'state',case when j.state='desired' then 'provision' when j.state='attention' then 'recover' else 'existing' end,
    '_issuer',j.issuer,'_masUser',j.mas_user,'_matrixUser',j.matrix_user);
end $$;

create function atum_private.company_cos_pair_purge() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if new.state='purged' then
  new.name_override:=null;new.member_notes:='';
  delete from atum_private.company_cos_profile_requests where incarnation=new.membership_incarnation;
 end if;
 return new;
end $$;
create trigger company_cos_pair_purge before update of state on atum_private.company_private_cos_pairs
 for each row when (new.state='purged') execute function atum_private.company_cos_pair_purge();
do $acl$ declare f record;begin
 for f in select p.oid::regprocedure fn,n.nspname from pg_proc p join pg_namespace n on n.oid=p.pronamespace
 where (n.nspname='atum_private' and p.proname in ('company_cos_name_accept','company_cos_name','company_cos_agent_seed','company_cos_pair_purge'))
 or (n.nspname='atum' and p.proname in ('company_ai_profile_read','company_private_cos_profile_read','company_ai_profile_write','company_private_cos_profile_write')) loop
 execute format('revoke all on function %s from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress',f.fn);
 if f.nspname='atum' then execute format('grant execute on function %s to service_role',f.fn);end if;
 end loop;
end $acl$;
commit;
