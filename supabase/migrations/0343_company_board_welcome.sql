-- 0343: seed a small, ordinary welcome board for each company.
--
-- 0342 is reserved by PR #723's agent-source registry and must land before this
-- migration is assembled. This migration has no runtime dependency on 0342's
-- objects. It depends only on the shipped Company AI identity and board stack.
--
-- The company-board/1 wire contract is unchanged. `welcome` is private server
-- state used only to let every active company member archive these three cards;
-- it is never projected to a client or accepted from one.
-- Rollback: supabase/rollbacks/0343_company_board_welcome.down.sql.
begin;
set local lock_timeout='10s';

do $guard$
declare v_document_hash text;v_command_hash text;v_append_hash text;
  v_board_fk_count integer;v_board_cascade_count integer;
begin
  if to_regclass('atum_private.company_boards') is null
    or to_regclass('atum_private.company_board_cards') is null
    or to_regclass('atum_private.company_board_events') is null
    or to_regclass('atum_private.company_ai_identity_jobs') is null
    or to_regclass('atum_private.app_bot_consents') is null
    or to_regclass('atum_private.company_board_reminder_occurrences') is null
  then raise exception '0343 refused: Company AI identity and board authority are required';end if;

  select md5(prosrc) into v_document_hash from pg_proc
    where oid=to_regprocedure('atum_private.company_board_card_document(uuid,uuid,uuid)');
  select md5(prosrc) into v_command_hash from pg_proc
    where oid=to_regprocedure('atum.company_board_command(uuid,uuid,jsonb)');
  select md5(prosrc) into v_append_hash from pg_proc
    where oid=to_regprocedure('atum_private.company_board_append_only()');
  select count(*),count(*) filter(where confdeltype='c')
    into v_board_fk_count,v_board_cascade_count from pg_constraint
    where conname=any(array[
      'company_board_cards_company_board_fkey',
      'company_board_card_members_company_card_fkey',
      'company_board_evidence_company_card_fkey',
      'company_board_events_company_board_fkey',
      'company_board_events_company_card_fkey',
      'company_board_requests_company_card_fkey',
      'company_board_suppressions_company_card_fkey',
      'company_board_suppressions_event_fkey',
      'company_board_channel_checkpoints_company_board_fkey',
      'company_board_evidence_requests_company_board_fkey',
      'company_board_evidence_requests_company_card_fkey',
      'company_board_reminder_occurrences_company_board_fkey',
      'company_board_reminder_occurrences_company_card_fkey']);

  if to_regprocedure('atum_private.company_board_card_document_pre_0343(uuid,uuid,uuid)') is null
    and to_regprocedure('atum_private.company_board_command_pre_0343(uuid,uuid,jsonb)') is null then
    if v_document_hash is distinct from 'bf1674691e66798b7061ed9bce80e89d'
      or v_command_hash is distinct from '86649957a009c62221e6ce7d9c559c05'
      or not (v_append_hash='85d1b46614b32fc004e72272868527a2'
          and v_board_fk_count=11 and v_board_cascade_count=0
        or v_append_hash='066dc6b7114200c22bc22fb4a42425ce'
          and v_board_fk_count=13 and v_board_cascade_count=13) then
      raise exception '0343 refused: company board predecessor bodies changed';
    end if;
    alter function atum_private.company_board_card_document(uuid,uuid,uuid)
      rename to company_board_card_document_pre_0343;
    alter function atum.company_board_command(uuid,uuid,jsonb)
      rename to company_board_command_pre_0343;
    alter function atum.company_board_command_pre_0343(uuid,uuid,jsonb)
      set schema atum_private;
  elsif to_regprocedure('atum_private.company_board_card_document_pre_0343(uuid,uuid,uuid)') is null
    or to_regprocedure('atum_private.company_board_command_pre_0343(uuid,uuid,jsonb)') is null
    or v_document_hash is distinct from 'bdd8be34712f9d2272fb5448ed2ad1e4'
    or v_command_hash is distinct from 'a8f21d92882c0c88d6f9efa59420d546'
    or v_append_hash is distinct from '066dc6b7114200c22bc22fb4a42425ce'
    or v_board_fk_count<>13 or v_board_cascade_count<>13
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.company_board_card_document_pre_0343(uuid,uuid,uuid)')))
        is distinct from 'bf1674691e66798b7061ed9bce80e89d'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.company_board_command_pre_0343(uuid,uuid,jsonb)')))
        is distinct from '86649957a009c62221e6ce7d9c559c05' then
    raise exception '0343 apply refused: partial state or successor bodies changed';
  end if;
end
$guard$;

alter table atum_private.company_board_cards
  add column if not exists welcome boolean not null default false;
do $column_guard$
begin
  if not exists(select 1 from information_schema.columns
      where table_schema='atum_private' and table_name='company_board_cards'
        and column_name='welcome' and data_type='boolean' and is_nullable='NO') then
    raise exception '0343 apply refused: unexpected company_board_cards.welcome shape';
  end if;
end
$column_guard$;

-- A company workspace owns its one board, and the board owns this complete
-- graph. Before welcome cards the cascade was never exercised because a new
-- board was empty. Make whole-board/company teardown explicit while retaining
-- append-only history for every live board.
alter table atum_private.company_board_cards
  drop constraint company_board_cards_company_board_fkey,
  add constraint company_board_cards_company_board_fkey
    foreign key(company,board) references atum_private.company_boards(company,id) on delete cascade;
alter table atum_private.company_board_card_members
  drop constraint company_board_card_members_company_card_fkey,
  add constraint company_board_card_members_company_card_fkey
    foreign key(company,card) references atum_private.company_board_cards(company,id) on delete cascade;
alter table atum_private.company_board_evidence
  drop constraint company_board_evidence_company_card_fkey,
  add constraint company_board_evidence_company_card_fkey
    foreign key(company,card) references atum_private.company_board_cards(company,id) on delete cascade;
alter table atum_private.company_board_events
  drop constraint company_board_events_company_board_fkey,
  drop constraint company_board_events_company_card_fkey,
  add constraint company_board_events_company_board_fkey
    foreign key(company,board) references atum_private.company_boards(company,id) on delete cascade,
  add constraint company_board_events_company_card_fkey
    foreign key(company,card) references atum_private.company_board_cards(company,id) on delete cascade;
alter table atum_private.company_board_requests
  drop constraint company_board_requests_company_card_fkey,
  add constraint company_board_requests_company_card_fkey
    foreign key(company,card) references atum_private.company_board_cards(company,id) on delete cascade;
alter table atum_private.company_board_suppressions
  drop constraint company_board_suppressions_company_card_fkey,
  drop constraint company_board_suppressions_event_fkey,
  add constraint company_board_suppressions_company_card_fkey
    foreign key(company,card) references atum_private.company_board_cards(company,id) on delete cascade,
  add constraint company_board_suppressions_event_fkey
    foreign key(event) references atum_private.company_board_events(id) on delete cascade;
alter table atum_private.company_board_channel_checkpoints
  drop constraint if exists company_board_channel_checkpoints_company_board_fkey,
  add constraint company_board_channel_checkpoints_company_board_fkey
    foreign key(company) references atum_private.company_boards(company) on delete cascade;
alter table atum_private.company_board_evidence_requests
  drop constraint if exists company_board_evidence_requests_company_board_fkey,
  drop constraint company_board_evidence_requests_company_card_fkey,
  add constraint company_board_evidence_requests_company_board_fkey
    foreign key(company) references atum_private.company_boards(company) on delete cascade,
  add constraint company_board_evidence_requests_company_card_fkey
    foreign key(company,card) references atum_private.company_board_cards(company,id) on delete cascade;
alter table atum_private.company_board_reminder_occurrences
  drop constraint company_board_reminder_occurrences_company_board_fkey,
  drop constraint company_board_reminder_occurrences_company_card_fkey,
  add constraint company_board_reminder_occurrences_company_board_fkey
    foreign key(company,board) references atum_private.company_boards(company,id) on delete cascade,
  add constraint company_board_reminder_occurrences_company_card_fkey
    foreign key(company,card) references atum_private.company_board_cards(company,id) on delete cascade;

create or replace function atum_private.company_board_append_only() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if tg_op='DELETE' and not exists(select 1 from atum_private.company_boards b
      where b.company=old.company) then
    return old;
  end if;
  raise exception 'matrix_denied';
end $$;

create or replace function atum_private.company_board_welcome_locale(p_company uuid)
returns text language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v_locale text;
begin
  -- The current workspace/principal rows do not yet persist locale, but reading
  -- their row JSON keeps this helper forward-compatible without changing either
  -- frozen contract. The latest unrevoked app consent is the existing durable
  -- owner-locale fact. Absence deliberately falls back to Vietnamese.
  select coalesce(nullif(to_jsonb(w)->>'locale',''),nullif(to_jsonb(h)->>'locale',''))
    into v_locale
    from atum_private.company_workspaces w
    join atum.principals h on h.id=w.owner
    where w.principal=p_company;
  if v_locale is null then
    select c.locale into v_locale from atum_private.app_bot_consents c
      join atum_private.company_workspaces w on w.owner=c.principal
      where w.principal=p_company and c.revoked_at is null
      order by c.accepted_at desc,c.app_id limit 1;
  end if;
  return case when v_locale is null or lower(v_locale)~'^vi([_-]|$)' then 'vi' else 'en' end;
end $$;

create or replace function atum_private.company_board_welcome_copy(p_locale text,p_key text)
returns jsonb language plpgsql immutable set search_path='' as $$
begin
  if p_locale='vi' then
    return case p_key
      when 'how_to' then jsonb_build_object(
        'title','Cách dùng bảng này',
        'description',E'Kéo thẻ giữa các cột.\nTrưởng ban tham mưu đưa việc nghe được trong các kênh vào Đề xuất; hãy nhận những việc bạn muốn.\n@nhắc tên ai đó để giao việc.\nViệc có hạn sẽ được nhắc một lần trong luồng gốc.')
      when 'suggestion' then jsonb_build_object(
        'title','Ví dụ: một việc Trưởng ban tham mưu nghe được trong kênh',
        'description','Nhận thẻ để chuyển sang Cần làm, hoặc lưu trữ thẻ.')
      when 'ready' then jsonb_build_object(
        'title','Bảng đã sẵn sàng',
        'description','Bạn có thể lưu trữ các thẻ này bất cứ lúc nào.')
      else null end;
  end if;
  return case p_key
    when 'how_to' then jsonb_build_object(
      'title','How to use this board',
      'description',E'Drag cards between columns.\nThe Chief of Staff adds tasks it hears in your channels to Suggested; accept the ones you want.\n@mention someone to give them a task.\nDue dates get one reminder in the original thread.')
    when 'suggestion' then jsonb_build_object(
      'title','Example: a task the Chief of Staff picked up from a channel',
      'description','Accept it to move it to To do, or archive it.')
    when 'ready' then jsonb_build_object(
      'title','Your board is ready',
      'description','Archive these cards whenever you like.')
    else null end;
end $$;

create or replace function atum_private.company_board_card_document(
  p_actor uuid,p_company uuid,p_card uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_document jsonb;v_welcome boolean;v_archived boolean;
begin
  v_document:=atum_private.company_board_card_document_pre_0343(p_actor,p_company,p_card);
  select c.welcome,c.archived into v_welcome,v_archived
    from atum_private.company_board_cards c where c.company=p_company and c.id=p_card;
  if coalesce(v_welcome,false) and not v_archived then
    v_document:=jsonb_set(v_document,'{canArchive}','true'::jsonb);
  end if;
  return v_document;
end $$;

create or replace function atum_private.company_board_welcome_archive(
  p_actor uuid,p_company uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_request uuid;v_card uuid;v_expected bigint;v_target boolean;
  v_prior atum_private.company_board_requests;c atum_private.company_board_cards;
  b atum_private.company_boards;v_event uuid:=gen_random_uuid();v_now timestamptz:=clock_timestamp();
  v_provenance jsonb;v_changes jsonb;
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>32768
    or p_input->>'schemaVersion'<>'1'
    or p_input->>'requestId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'cardId'!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'operation'<>'archive'
    or jsonb_typeof(p_input->'expectedCardRevision')<>'number'
    or jsonb_typeof(p_input->'archived')<>'boolean' then raise exception 'matrix_invalid';end if;
  v_request:=(p_input->>'requestId')::uuid;v_card:=(p_input->>'cardId')::uuid;
  v_expected:=(p_input->>'expectedCardRevision')::bigint;v_target:=(p_input->>'archived')::boolean;
  perform pg_advisory_xact_lock(hashtextextended(
    'company-board-request:'||p_actor::text||':'||v_request::text,324));
  select * into v_prior from atum_private.company_board_requests
    where actor=p_actor and request=v_request;
  if found then
    if v_prior.company<>p_company or v_prior.card<>v_card or v_prior.operation<>'archive'
      or v_prior.input<>p_input then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    return jsonb_build_object('schemaVersion',1,'duplicate',true,
      'card',atum_private.company_board_card_document(p_actor,p_company,v_card));
  end if;
  select * into b from atum_private.company_boards where company=p_company for update;
  if not found then raise exception 'matrix_denied';end if;
  select * into c from atum_private.company_board_cards
    where company=p_company and id=v_card for update;
  if not found or not c.welcome or not atum_private.company_board_card_visible(p_actor,c)
    then raise exception 'matrix_not_found';end if;
  if c.revision<>v_expected then raise exception 'matrix_conflict' using errcode='PT409';end if;
  -- Welcome-card archive is one-way. Keeping the row is the permanent seed
  -- receipt, so neither a migration replay nor a later board read recreates it.
  if not v_target or c.archived then raise exception 'matrix_denied';end if;
  v_provenance:=atum_private.company_board_provenance(p_company,p_actor,'human',v_event,v_now);
  v_changes:=jsonb_build_array(atum_private.company_board_event_change('archived',
    jsonb_build_object('field','archived','value',false),
    jsonb_build_object('field','archived','value',true),v_provenance));
  update atum_private.company_board_cards set archived=true,revision=revision+1,
    updated_actor=p_actor,updated_at=v_now
    where company=p_company and id=v_card returning * into c;
  update atum_private.company_boards set revision=revision+1,updated_at=v_now
    where company=p_company returning * into b;
  insert into atum_private.company_board_events(
    id,company,board,card,card_revision,request,operation,origin,actor,changes,created_at)
  values(v_event,p_company,b.id,v_card,c.revision,v_request,'archive','human',p_actor,v_changes,v_now);
  insert into atum_private.company_board_suppressions(company,card,reason,event)
    values(p_company,v_card,'archived',v_event);
  insert into atum_private.company_board_requests(actor,request,company,card,operation,input)
    values(p_actor,v_request,p_company,v_card,'archive',p_input);
  return jsonb_build_object('schemaVersion',1,'duplicate',false,
    'card',atum_private.company_board_card_document(p_actor,p_company,v_card));
end $$;

create or replace function atum.company_board_command(
  p_actor uuid,p_company uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_card uuid;
begin
  if p_input is not null and jsonb_typeof(p_input)='object'
    and p_input->>'cardId'~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then
    v_card:=(p_input->>'cardId')::uuid;
    if exists(select 1 from atum_private.company_board_cards c
        where c.company=p_company and c.id=v_card and c.welcome) then
      if p_input->>'operation'='archive' then
        return atum_private.company_board_welcome_archive(p_actor,p_company,p_input);
      end if;
      if p_input->>'operation'='undo'
        and p_input->>'targetEventId'~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
        and exists(select 1 from atum_private.company_board_events e
          where e.company=p_company and e.card=v_card
            and e.id=(p_input->>'targetEventId')::uuid and e.operation='archive') then
        raise exception 'matrix_denied';
      end if;
    end if;
  end if;
  return atum_private.company_board_command_pre_0343(p_actor,p_company,p_input);
end $$;

create or replace function atum_private.company_board_welcome_seed(p_company uuid)
returns integer
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.company_boards;v_agent uuid;v_locale text;v_key text;v_status text;
  v_card uuid;v_event uuid;v_request uuid;v_now timestamptz:=clock_timestamp();
  v_copy jsonb;v_provenance jsonb;v_seeded integer:=0;
begin
  if p_company is null then raise exception 'matrix_invalid';end if;
  perform pg_advisory_xact_lock(hashtextextended('company-board-welcome:'||p_company::text,343));
  select * into b from atum_private.company_boards where company=p_company for update;
  if not found then raise exception 'matrix_denied';end if;
  -- Any row, including an archived row, proves this board has had cards before.
  if exists(select 1 from atum_private.company_board_cards c where c.company=p_company) then return 0;end if;
  select j.agent into v_agent from atum_private.company_ai_identity_jobs j where j.company=p_company;
  if v_agent is null then raise exception '0343 refused: company Chief of Staff identity is absent';end if;
  v_locale:=atum_private.company_board_welcome_locale(p_company);
  for v_key,v_status in select * from (values
      ('how_to'::text,'to_do'::text),('suggestion'::text,'suggested'::text),('ready'::text,'done'::text)
    ) welcome(key,status) loop
    v_card:=md5('atum.company-board.welcome/1:card:'||p_company::text||':'||v_key)::uuid;
    v_event:=md5('atum.company-board.welcome/1:event:'||p_company::text||':'||v_key)::uuid;
    v_request:=md5('atum.company-board.welcome/1:request:'||p_company::text||':'||v_key)::uuid;
    v_copy:=atum_private.company_board_welcome_copy(v_locale,v_key);
    v_provenance:=atum_private.company_board_provenance(p_company,v_agent,'cos',v_event,v_now);
    insert into atum_private.company_board_cards(
      company,board,id,display_key,title,description,status,publication_kind,field_provenance,
      origin,created_actor,updated_actor,welcome,created_at,updated_at)
    values(p_company,b.id,v_card,'tsk_'||substr(md5('welcome:'||p_company::text||':'||v_key),1,12),
      v_copy->>'title',v_copy->>'description',v_status,'company',
      jsonb_build_object('title',v_provenance,'description',v_provenance,'owners',v_provenance,
        'due',v_provenance,'status',v_provenance,'projectTag',null),
      'cos',v_agent,v_agent,true,v_now,v_now);
    insert into atum_private.company_board_events(
      id,company,board,card,card_revision,request,operation,origin,actor,changes,created_at)
    values(v_event,p_company,b.id,v_card,1,v_request,'create','cos',v_agent,jsonb_build_array(
      atum_private.company_board_event_change('title',null,
        jsonb_build_object('field','title','value',v_copy->>'title'),v_provenance),
      atum_private.company_board_event_change('description',null,
        jsonb_build_object('field','description','value',v_copy->>'description'),v_provenance),
      atum_private.company_board_event_change('status',null,
        jsonb_build_object('field','status','value',v_status),v_provenance)),v_now);
    v_seeded:=v_seeded+1;
  end loop;
  update atum_private.company_boards set revision=revision+v_seeded,updated_at=v_now
    where company=p_company;
  return v_seeded;
end $$;

create or replace function atum_private.company_board_welcome_seed_trigger()
returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.company_board_welcome_seed(new.company);
  return new;
end $$;

drop trigger if exists company_board_welcome_seed on atum_private.company_boards;
create trigger company_board_welcome_seed
after insert on atum_private.company_boards for each row
execute function atum_private.company_board_welcome_seed_trigger();

-- A down/reapply keeps the ordinary card/event receipts. Recover their private
-- marker from deterministic ids plus the matching deterministic create event.
update atum_private.company_board_cards c set welcome=true
from (values('how_to'::text),('suggestion'::text),('ready'::text)) welcome(key)
where c.id=md5('atum.company-board.welcome/1:card:'||c.company::text||':'||welcome.key)::uuid
  and not c.welcome
  and c.origin='cos'
  and exists(select 1 from atum_private.company_ai_identity_jobs j
    where j.company=c.company and j.agent=c.created_actor)
  and exists(select 1 from atum_private.company_board_events e
    where e.id=md5('atum.company-board.welcome/1:event:'||c.company::text||':'||welcome.key)::uuid
      and e.company=c.company and e.card=c.id and e.actor=c.created_actor
      and e.request=md5('atum.company-board.welcome/1:request:'||c.company::text||':'||welcome.key)::uuid
      and e.operation='create' and e.origin='cos');

-- One-time backfill. The seed function locks and rechecks each board, so an
-- apply replay and concurrent board activity cannot create a partial trio.
select atum_private.company_board_welcome_seed(b.company)
from atum_private.company_boards b order by b.company;

revoke all on function
  atum_private.company_board_welcome_locale(uuid),
  atum_private.company_board_welcome_copy(text,text),
  atum_private.company_board_card_document(uuid,uuid,uuid),
  atum_private.company_board_card_document_pre_0343(uuid,uuid,uuid),
  atum_private.company_board_welcome_archive(uuid,uuid,jsonb),
  atum_private.company_board_command_pre_0343(uuid,uuid,jsonb),
  atum_private.company_board_welcome_seed(uuid),
  atum_private.company_board_welcome_seed_trigger(),
  atum.company_board_command(uuid,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_board_command(uuid,uuid,jsonb) to service_role;

commit;
