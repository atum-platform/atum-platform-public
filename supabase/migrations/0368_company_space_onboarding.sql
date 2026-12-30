-- 0368: company-space onboarding v2.
--
-- New companies receive one ordinary public #linhtinh channel (#random for an
-- English company), the welcome/2 checklist card, and one durable deterministic
-- Chief-of-Staff welcome intent for #chung/#general. Existing companies receive
-- only the random-channel backfill. Matrix room creation remains owned by the
-- existing channel-room manager; Matrix publication remains owned by the
-- existing Company AI controller.
-- Rollback: supabase/rollbacks/0368_company_space_onboarding.down.sql.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regclass('atum_private.company_workspaces') is null
    or to_regclass('atum_private.company_channels') is null
    or to_regclass('atum_private.company_boards') is null
    or to_regclass('atum_private.company_board_cards') is null
    or to_regclass('atum_private.company_ai_agents') is null
    or to_regprocedure('atum_private.company_board_checklist_valid_v11(jsonb)') is null
    or to_regprocedure('atum_private.company_channel_admit(uuid,uuid,uuid,text)') is null
    or to_regprocedure('atum.company_channel_command_pre_0278(uuid,text,uuid,uuid,jsonb)') is null
    or to_regprocedure('atum_private.company_channel_capacity_guard()') is null
    or to_regprocedure('atum_private.cloud_controller_current(uuid,text)') is null
  then raise exception '0368 refused: current Team Space, Company Board 1.1 and Company AI authority are required';end if;
  if to_regclass('atum_private.company_onboarding_welcomes') is not null
    or exists(select 1 from information_schema.columns where table_schema='atum_private'
      and table_name='company_workspaces' and column_name='onboarding_seed_version')
    or exists(select 1 from information_schema.columns where table_schema='atum_private'
      and table_name='company_channels' and column_name='onboarding_role')
  then raise exception '0368 apply refused: already applied or partial state';end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.company_board_welcome_seed(uuid)'))) is distinct from '839408237ba7faed65ceef3d3cbe5b76'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.company_board_welcome_locale(uuid)'))) is distinct from '04c82432c9037ed612cecf92c23ab8af'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.company_board_welcome_copy(text,text)'))) is distinct from '542cc3acecf7aac8146f304cacde064b'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.company_channel_default_admission()'))) is distinct from '60d7cb4de072cbb9f009b4a74fc877fd'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.company_channel_new_default_admission()'))) is distinct from '811624af73992a52fa85434ccf509b6c'
  then raise exception '0368 refused: origin/main onboarding predecessor bodies changed';end if;
end
$guard$;

-- Eligibility is captured on the company row, not inferred from board age.
alter table atum_private.company_workspaces
  add column onboarding_seed_version smallint,
  add column onboarding_locale text;

create function atum_private.company_onboarding_locale_normalize(p_locale text)
returns text language sql immutable set search_path='' as $$
  select case
    when p_locale is null or btrim(p_locale)='' then 'vi'
    when lower(replace(p_locale,'_','-'))~'^vi(-|$)' then 'vi'
    when lower(replace(p_locale,'_','-'))~'^ja(-|$)' then 'ja'
    when lower(replace(p_locale,'_','-'))~'^zh-(tw|hk|mo|hant)(-|$)'
      or lower(replace(p_locale,'_','-'))~'^zh-hant(-|$)' then 'zh-hant'
    when lower(replace(p_locale,'_','-'))~'^zh(-|$)' then 'zh'
    else 'en' end
$$;

create function atum_private.company_onboarding_creator_locale(p_creator uuid)
returns text language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select atum_private.company_onboarding_locale_normalize((
    select c.locale from atum_private.app_bot_consents c
    where c.principal=p_creator and c.revoked_at is null
    order by c.accepted_at desc,c.app_id limit 1))
$$;

update atum_private.company_workspaces w set
  onboarding_seed_version=1,
  onboarding_locale=atum_private.company_onboarding_creator_locale(w.created_by);
alter table atum_private.company_workspaces
  alter column onboarding_seed_version set default 2,
  alter column onboarding_seed_version set not null,
  -- An omitted locale must remain null until the BEFORE INSERT trigger can
  -- derive it from the creator's current consent. PostgreSQL expands column
  -- defaults before row triggers run, so a literal 'vi' default would mask an
  -- English creator locale.
  alter column onboarding_locale drop default,
  alter column onboarding_locale set not null,
  add constraint company_workspaces_onboarding_seed_version_check
    check(onboarding_seed_version in (1,2)),
  add constraint company_workspaces_onboarding_locale_check
    check(onboarding_locale in ('en','vi','ja','zh','zh-hant'));

create function atum_private.company_onboarding_before_insert() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  new.onboarding_seed_version:=coalesce(new.onboarding_seed_version,2);
  new.onboarding_locale:=atum_private.company_onboarding_locale_normalize(
    coalesce(new.onboarding_locale,atum_private.company_onboarding_creator_locale(new.created_by),'vi'));
  return new;
end $$;
create trigger company_onboarding_before_insert
before insert on atum_private.company_workspaces for each row
execute function atum_private.company_onboarding_before_insert();

-- This marker is embedded in the existing channel row. It is not a second
-- channel registry and is never projected into the frozen channel contracts.
alter table atum_private.company_channels
  add column onboarding_role text check(onboarding_role is null or onboarding_role='random');
create unique index company_channels_one_onboarding_random
  on atum_private.company_channels(company) where onboarding_role='random';

-- 0354 bounded the physical collection at 100 rows before onboarding added a
-- second server-created channel. Keep the user-creatable allowance at 100:
-- #chung/#general and #linhtinh/#random are platform-owned defaults, not user
-- capacity. The legacy create body is replaced explicitly so its pre-insert
-- check and the table guard enforce the same definition under the company lock.
alter function atum.company_channel_command_pre_0278(uuid,text,uuid,uuid,jsonb)
  rename to company_channel_command_pre_0278_pre_0368;

create function atum.company_channel_command_pre_0278(
  p_actor uuid,p_operation text,p_company uuid,p_channel uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare role_name text; request_id uuid; name_value text; project_id uuid;
  prior atum_private.company_channel_requests; channel_id uuid:=p_channel;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or octet_length(p_input::text)>4096 or p_company is null then
    raise exception 'matrix_invalid';
  end if;
  role_name:=atum_private.company_role(p_actor,p_company);

  if p_operation='list' then
    if p_channel is not null or p_input<>'{}'::jsonb then raise exception 'matrix_invalid'; end if;
    return jsonb_build_object('schemaVersion',1,'channels',coalesce((
      select jsonb_agg(atum_private.company_channel_projection(p_actor,p_company,c.id) order by c.id)
      from atum_private.company_channels c where c.company=p_company
    ),'[]'::jsonb));
  end if;
  if p_operation='read' then
    if p_channel is null or p_input<>'{}'::jsonb then raise exception 'matrix_invalid'; end if;
    return atum_private.company_channel_projection(p_actor,p_company,p_channel);
  end if;
  if p_operation not in ('create','archive','restore')
    or jsonb_typeof(p_input->'requestId')<>'string'
    or p_input->>'requestId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then
    raise exception 'matrix_invalid';
  end if;
  if role_name<>'admin' then raise exception 'matrix_denied'; end if;
  request_id:=(p_input->>'requestId')::uuid;
  perform pg_advisory_xact_lock(hashtextextended('company-channel-actor:'||p_actor::text,174));
  perform 1 from atum_private.company_workspaces where principal=p_company for update;
  select * into prior from atum_private.company_channel_requests
    where actor=p_actor and request=request_id;
  if found then
    if (prior.operation,prior.company,prior.requested_channel,prior.input)
      is distinct from (p_operation,p_company,p_channel,p_input) then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    return atum_private.company_channel_projection(p_actor,p_company,prior.result_channel);
  end if;

  if p_operation='create' then
    if p_channel is not null or not p_input ? 'displayName'
      or (select count(*) from jsonb_object_keys(p_input)) not in (2,3)
      or not p_input ?& array['requestId','displayName']
      or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('requestId','displayName','projectId'))
      or jsonb_typeof(p_input->'displayName')<>'string' then raise exception 'matrix_invalid'; end if;
    name_value:=p_input->>'displayName';
    if length(name_value) not between 1 and 80 or name_value<>btrim(name_value)
      or name_value ~ '[[:cntrl:]]' then raise exception 'matrix_invalid'; end if;
    if p_input ? 'projectId' then
      if jsonb_typeof(p_input->'projectId')<>'string'
        or p_input->>'projectId' !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then
        raise exception 'matrix_invalid';
      end if;
      project_id:=(p_input->>'projectId')::uuid;
      perform 1 from atum_private.company_projects p
        join atum_private.company_project_members pm
          on pm.company=p.company and pm.project=p.id and pm.member=p_actor
        where p.company=p_company and p.id=project_id;
      if not found then raise exception 'matrix_denied'; end if;
    end if;
    if (select count(*) from atum_private.company_channels where company=p_company
        and system_key is null and onboarding_role is null)>=100 then
      raise exception 'matrix_company_limit' using errcode='PT429',detail='86400';
    end if;
    if exists(select 1 from atum_private.company_channels
      where company=p_company and display_name=name_value) then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
    insert into atum_private.company_channels(company,display_name,project,created_by)
      values(p_company,name_value,project_id,p_actor) returning id into channel_id;
  else
    if p_channel is null or (select count(*) from jsonb_object_keys(p_input))<>1 then
      raise exception 'matrix_invalid';
    end if;
    perform 1 from atum_private.company_channels
      where company=p_company and id=p_channel for update;
    if not found then raise exception 'matrix_not_found'; end if;
    if p_operation='archive' then
      update atum_private.company_channels
        set state='archived',generation=generation+1,archived_at=clock_timestamp()
        where company=p_company and id=p_channel and state='active';
    else
      update atum_private.company_channels
        set state='active',generation=generation+1,archived_at=null
        where company=p_company and id=p_channel and state='archived';
    end if;
    if not found then
      raise exception 'matrix_request_conflict' using errcode='PT409';
    end if;
  end if;

  insert into atum_private.company_channel_requests(
    actor,request,operation,company,requested_channel,input,result_channel
  ) values(p_actor,request_id,p_operation,p_company,p_channel,p_input,channel_id);
  return atum_private.company_channel_projection(p_actor,p_company,channel_id);
end $$;

create or replace function atum_private.company_channel_capacity_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform 1 from atum_private.company_workspaces where principal=new.company for update;
  if new.system_key is null and new.onboarding_role is null and
      (select count(*) from atum_private.company_channels where company=new.company
        and system_key is null and onboarding_role is null)>=100 then
    raise exception 'channel_limit_reached' using errcode='PT409';
  end if;
  return new;
end $$;

create function atum_private.company_onboarding_random_channel_id(p_company uuid)
returns uuid language sql immutable set search_path='' as $$
  select md5('atum.company-channel.random/1:'||p_company::text)::uuid
$$;

create function atum_private.company_onboarding_random_channel(p_company uuid)
returns uuid language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare w atum_private.company_workspaces;v_channel uuid;v_name text;
begin
  if p_company is null then raise exception 'matrix_invalid';end if;
  perform pg_advisory_xact_lock(hashtextextended('company-onboarding-random:'||p_company::text,368));
  select * into w from atum_private.company_workspaces where principal=p_company for update;
  if not found then raise exception 'matrix_denied';end if;
  select id into v_channel from atum_private.company_channels
    where company=p_company and onboarding_role='random';
  if v_channel is not null then return v_channel;end if;
  v_name:=case when w.onboarding_locale='en' then 'random' else 'linhtinh' end;
  select id into v_channel from atum_private.company_channels
    where company=p_company and project is null and lower(display_name) in ('linhtinh','random')
    order by (lower(display_name)=v_name) desc,created_at,id limit 1 for update;
  if v_channel is null then
    v_channel:=atum_private.company_onboarding_random_channel_id(p_company);
    insert into atum_private.company_channels(
      id,company,display_name,visibility,state,project,created_by,onboarding_role)
    values(v_channel,p_company,v_name,'public','provisioning',null,w.created_by,'random');
  else
    update atum_private.company_channels set onboarding_role='random',
      state=case when state='archived' then 'provisioning' else state end,
      archived_at=case when state='archived' then null else archived_at end,
      generation=generation+case when state='archived' then 1 else 0 end
      where company=p_company and id=v_channel;
  end if;
  perform atum_private.company_channel_admit(p_company,v_channel,m.member,'active')
    from atum_private.company_memberships m where m.company=p_company and m.state='active';
  return v_channel;
end $$;

-- Preserve the predecessor bodies for an unused rollback, then point the two
-- existing admission triggers at the widened default-channel behavior.
alter function atum_private.company_channel_default_admission()
  rename to company_channel_default_admission_pre_0368;
alter function atum_private.company_channel_new_default_admission()
  rename to company_channel_new_default_admission_pre_0368;

create function atum_private.company_channel_default_admission() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_channel uuid;
begin
  if new.state='active' and (tg_op='INSERT' or old.state is distinct from 'active'
      or old.admission_epoch is distinct from new.admission_epoch) then
    for v_channel in select id from atum_private.company_channels
      where company=new.company and (system_key='default' or onboarding_role='random') and state<>'archived'
    loop perform atum_private.company_channel_admit(new.company,v_channel,new.member,'active');end loop;
  elsif new.state in ('revoking','removed') and (tg_op='INSERT' or old.state is distinct from new.state) then
    update atum_private.company_channel_admissions set state='revoking',
      revoke_reason='company_removed',updated_at=clock_timestamp()
      where company=new.company and member=new.member and state in ('active','invited');
    update atum_private.company_channel_invitations set state='cancelled',completed_at=clock_timestamp()
      where company=new.company and member=new.member and state='pending';
  end if;
  return new;
end $$;

create function atum_private.company_channel_new_default_admission() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.system_key='default' or new.onboarding_role='random' then
    perform atum_private.company_channel_admit(new.company,new.id,m.member,'active')
      from atum_private.company_memberships m where m.company=new.company and m.state='active';
  end if;
  return new;
end $$;

drop trigger company_channel_default_admission on atum_private.company_memberships;
create trigger company_channel_default_admission
after insert or update of state,admission_epoch on atum_private.company_memberships
for each row execute function atum_private.company_channel_default_admission();
drop trigger company_channel_new_default_admission on atum_private.company_channels;
create trigger company_channel_new_default_admission
after insert on atum_private.company_channels
for each row execute function atum_private.company_channel_new_default_admission();

alter function atum_private.company_board_welcome_locale(uuid)
  rename to company_board_welcome_locale_pre_0368;
alter function atum_private.company_board_welcome_copy(text,text)
  rename to company_board_welcome_copy_pre_0368;
alter function atum_private.company_board_welcome_seed(uuid)
  rename to company_board_welcome_seed_pre_0368;

create function atum_private.company_board_welcome_locale(p_company uuid)
returns text language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select onboarding_locale from atum_private.company_workspaces where principal=p_company
$$;

create function atum_private.company_board_welcome_copy(p_locale text,p_key text)
returns jsonb language plpgsql immutable set search_path='' as $$
begin
  if p_key='getting_started' then
    return case p_locale
      when 'vi' then jsonb_build_object('title','Cách dùng không gian công ty','items',jsonb_build_array(
        'Mời đồng đội','Tạo một kênh','Hỏi @Trưởng ban tham mưu','Biến tin nhắn thành thẻ','Tìm kiếm bằng thanh trên cùng'))
      when 'ja' then jsonb_build_object('title','会社スペースの使い方','items',jsonb_build_array(
        'チームを招待する','チャンネルを作る','@Chief of Staff に質問する','メッセージをカードにする','上部のバーで検索する'))
      when 'zh' then jsonb_build_object('title','如何使用公司空间','items',jsonb_build_array(
        '邀请团队成员','创建频道','向 @Chief of Staff 提问','将消息转为卡片','使用顶部栏搜索'))
      when 'zh-hant' then jsonb_build_object('title','如何使用公司空間','items',jsonb_build_array(
        '邀請團隊成員','建立頻道','向 @Chief of Staff 提問','將訊息轉為卡片','使用頂部列搜尋'))
      else jsonb_build_object('title','How to use your company space','items',jsonb_build_array(
        'Invite your team','Make a channel','Ask @Chief of Staff','Turn a message into a card','Search with the top bar')) end;
  elsif p_key='how_to' then
    return case p_locale
      when 'vi' then jsonb_build_object('title','Cách dùng bảng này','description',E'Kéo thẻ giữa các cột.\nTrưởng ban tham mưu đưa việc nghe được trong các kênh vào Đề xuất; hãy nhận những việc bạn muốn.\n@nhắc tên ai đó để giao việc.\nViệc có hạn sẽ được nhắc một lần trong luồng gốc.')
      when 'ja' then jsonb_build_object('title','このボードの使い方','description','カードを列の間で移動し、提案された仕事を受け入れ、@メンションで担当者を割り当てます。')
      when 'zh' then jsonb_build_object('title','如何使用此看板','description','在各列之间移动卡片，接受建议的任务，并用 @提及分配负责人。')
      when 'zh-hant' then jsonb_build_object('title','如何使用此看板','description','在各欄之間移動卡片、接受建議的工作，並用 @提及指派負責人。')
      else jsonb_build_object('title','How to use this board','description',E'Drag cards between columns.\nThe Chief of Staff adds tasks it hears in your channels to Suggested; accept the ones you want.\n@mention someone to give them a task.\nDue dates get one reminder in the original thread.') end;
  elsif p_key='suggestion' then
    return case p_locale
      when 'vi' then jsonb_build_object('title','Ví dụ: một việc Trưởng ban tham mưu nghe được trong kênh','description','Nhận thẻ để chuyển sang Cần làm, hoặc lưu trữ thẻ.')
      when 'ja' then jsonb_build_object('title','例：Chief of Staff がチャンネルで見つけた仕事','description','受け入れて「To do」に移すか、アーカイブします。')
      when 'zh' then jsonb_build_object('title','示例：Chief of Staff 从频道中发现的任务','description','接受后移到“待办”，或将其归档。')
      when 'zh-hant' then jsonb_build_object('title','範例：Chief of Staff 從頻道中發現的工作','description','接受後移到「待辦」，或將它封存。')
      else jsonb_build_object('title','Example: a task the Chief of Staff picked up from a channel','description','Accept it to move it to To do, or archive it.') end;
  end if;
  return atum_private.company_board_welcome_copy_pre_0368(p_locale,p_key);
end $$;

create function atum_private.company_board_welcome_seed(p_company uuid)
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
        'text',item.text,'order',item.ordinal-1,'done',false,'completedBy',null,'completedAt',null)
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

drop trigger company_board_welcome_seed on atum_private.company_boards;
create trigger company_board_welcome_seed
after insert on atum_private.company_boards for each row
execute function atum_private.company_board_welcome_seed_trigger();

create table atum_private.company_onboarding_welcomes(
  id uuid primary key,company uuid not null unique references atum_private.company_workspaces(principal) on delete cascade,
  channel uuid not null,board uuid not null,card uuid not null,agent uuid not null,executor uuid not null,
  locale text not null check(locale in ('en','vi','ja','zh','zh-hant')),
  body text not null check(char_length(body) between 1 and 240),
  transaction_id text not null unique check(transaction_id~'^atum-company-welcome-[a-f0-9]{32}$'),
  state text not null default 'pending' check(state in ('pending','published','suppressed')),
  published_event text check(published_event is null or
    char_length(published_event) between 2 and 512 and published_event~'^\$[!-~]+$'),
  created_at timestamptz not null default clock_timestamp(),published_at timestamptz,
  foreign key(company,channel) references atum_private.company_channels(company,id),
  foreign key(company,board) references atum_private.company_boards(company,id),
  foreign key(company,card) references atum_private.company_board_cards(company,id),
  foreign key(agent) references atum.principals(id),
  check((state='published')=(published_event is not null and published_at is not null))
);
alter table atum_private.company_onboarding_welcomes enable row level security;
revoke all on atum_private.company_onboarding_welcomes
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.company_onboarding_channel_insert() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare w atum_private.company_workspaces;b atum_private.company_boards;j atum_private.company_ai_identity_jobs;
  v_card uuid;v_body text;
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
  v_body:=case when w.onboarding_locale='vi'
    then 'Chào mừng bạn! Bắt đầu với thẻ ‘Cách dùng không gian công ty’ trên bảng.'
    else 'Welcome! Start with ‘How to use your company space’ on the board.' end;
  insert into atum_private.company_onboarding_welcomes(
    id,company,channel,board,card,agent,executor,locale,body,transaction_id)
  values(md5('atum.company-welcome/1:'||new.company::text)::uuid,new.company,new.id,b.id,v_card,
    j.agent,j.executor,w.onboarding_locale,v_body,
    'atum-company-welcome-'||md5('atum.company-welcome/1:txn:'||new.company::text))
  on conflict(company) do nothing;
  return new;
end $$;
create trigger company_onboarding_channel_insert
after insert on atum_private.company_channels for each row
execute function atum_private.company_onboarding_channel_insert();

create function atum_private.company_onboarding_welcome_ready(p_company uuid)
returns boolean language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select exists(
    select 1 from atum_private.company_onboarding_welcomes welcome
    join atum_private.company_workspaces workspace on workspace.principal=welcome.company and workspace.retired_at is null
    join atum_private.company_ai_agents ai on ai.company=welcome.company and ai.agent=welcome.agent and ai.executor=welcome.executor
    join atum.matrix_agents matrix_agent on matrix_agent.owner=ai.company and matrix_agent.principal=ai.agent
    join atum_private.company_ai_channel_memberships membership on membership.company=welcome.company
      and membership.channel=welcome.channel and membership.agent=welcome.agent and membership.desired
    join atum_private.company_ai_service_observations observation on observation.company=membership.company
      and observation.channel=membership.channel and observation.principal=membership.agent
      and observation.kind='company_cos' and observation.membership='join'
    where welcome.company=p_company and welcome.state='pending' and ai.enabled
      and atum_private.company_ai_current_state(ai)='ready'
      and membership.assignment_epoch=ai.assignment_epoch
      and observation.user_id=matrix_agent.matrix_user
      and membership.room=observation.room
      and membership.reconciled_scope_digest=observation.combined_scope_digest
      and membership.policy_witness=observation.policy_witness
      and (atum_private.company_channel_room_projection(welcome.company,welcome.channel)->>'state')='ready'
      and (atum_private.company_channel_room_projection(welcome.company,welcome.channel)->>'roomId')=observation.room
      and exists(select 1 from atum_private.company_board_cards card
        where card.company=welcome.company and card.id=welcome.card)
  )
$$;

create function atum.company_onboarding_welcome_work(
  p_controller uuid,p_credential_digest text,p_cursor uuid default null
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_items jsonb;v_next uuid;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied';end if;
  with page as (
    select welcome.*,room.room,matrix_agent.matrix_user,
      case when card.archived then null else card.id end target_card,
      row_number() over(order by welcome.company) ordinal
    from atum_private.company_onboarding_welcomes welcome
    join atum_private.company_ai_identity_jobs job on job.company=welcome.company and job.controller=p_controller
    join atum.matrix_agents matrix_agent on matrix_agent.owner=welcome.company and matrix_agent.principal=welcome.agent
    join atum_private.company_channel_rooms room on room.company=welcome.company and room.channel=welcome.channel
    join atum_private.company_board_cards card on card.company=welcome.company and card.id=welcome.card
    where welcome.state='pending' and (p_cursor is null or welcome.company>p_cursor)
      and atum_private.company_onboarding_welcome_ready(welcome.company)
    order by welcome.company limit 101
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'schemaVersion',1,'intentId',id,'companyId',company,'executorId',executor,
      'agentPrincipal',agent,'agentUserId',matrix_user,'channelId',channel,'roomId',room,
      'transactionId',transaction_id,'locale',locale,'body',body,
      'boardTarget',jsonb_build_object('companyId',company,'boardId',board,'cardId',target_card))
      order by company) filter(where ordinal<=100),'[]'::jsonb),
    case when count(*)>100 then (array_agg(company order by company) filter(where ordinal<=100))[100] else null end
    into v_items,v_next from page;
  return jsonb_build_object('schemaVersion',1,'items',v_items,'nextCursor',v_next);
end $$;

create function atum.company_onboarding_welcome_commit(
  p_controller uuid,p_credential_digest text,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare welcome atum_private.company_onboarding_welcomes;job atum_private.company_ai_identity_jobs;v_room text;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or p_input is null or not atum_private.json_keys_exact(p_input,
      array['schemaVersion','intentId','transactionId','roomId','eventId'])
    or p_input->>'schemaVersion'<>'1' or not atum_private.json_uuid(p_input->'intentId')
    or p_input->>'transactionId'!~'^atum-company-welcome-[a-f0-9]{32}$'
    or p_input->>'roomId'!~'^![!-9;-~]{1,255}:[!-~]{1,255}$'
    or char_length(p_input->>'eventId') not between 2 and 512
    or p_input->>'eventId'!~'^\$[!-~]+$' then raise exception 'matrix_invalid';end if;
  select * into welcome from atum_private.company_onboarding_welcomes
    where id=(p_input->>'intentId')::uuid for update;
  select * into job from atum_private.company_ai_identity_jobs where company=welcome.company;
  if welcome.id is null or job.controller<>p_controller or welcome.transaction_id<>p_input->>'transactionId'
    then raise exception 'matrix_denied';end if;
  if welcome.state='published' then
    if welcome.published_event<>p_input->>'eventId' then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
    return jsonb_build_object('schemaVersion',1,'intentId',welcome.id,'state','published','duplicate',true);
  end if;
  if welcome.state<>'pending' or not atum_private.company_onboarding_welcome_ready(welcome.company)
    then raise exception 'matrix_denied';end if;
  v_room:=atum_private.company_channel_room_projection(welcome.company,welcome.channel)->>'roomId';
  if v_room<>p_input->>'roomId' then raise exception 'matrix_denied';end if;
  update atum_private.company_onboarding_welcomes set state='published',published_event=p_input->>'eventId',
    published_at=clock_timestamp() where id=welcome.id;
  return jsonb_build_object('schemaVersion',1,'intentId',welcome.id,'state','published','duplicate',false);
end $$;

create function atum_private.company_onboarding_welcome_suppress() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if old.enabled and not new.enabled then
    update atum_private.company_onboarding_welcomes set state='suppressed'
      where company=new.company and state='pending';
  end if;
  return new;
end $$;
create trigger company_onboarding_welcome_suppress
after update of enabled on atum_private.company_ai_agents for each row
execute function atum_private.company_onboarding_welcome_suppress();

-- Backfill only the random channel. Existing companies remain welcome/1 and
-- receive no public message intent or welcome/2 checklist.
select atum_private.company_onboarding_random_channel(principal)
from atum_private.company_workspaces order by principal;

revoke all on function
  atum_private.company_onboarding_locale_normalize(text),
  atum_private.company_onboarding_creator_locale(uuid),
  atum_private.company_onboarding_before_insert(),
  atum_private.company_onboarding_random_channel_id(uuid),
  atum_private.company_onboarding_random_channel(uuid),
  atum.company_channel_command_pre_0278(uuid,text,uuid,uuid,jsonb),
  atum.company_channel_command_pre_0278_pre_0368(uuid,text,uuid,uuid,jsonb),
  atum_private.company_channel_default_admission(),
  atum_private.company_channel_new_default_admission(),
  atum_private.company_channel_default_admission_pre_0368(),
  atum_private.company_channel_new_default_admission_pre_0368(),
  atum_private.company_board_welcome_locale(uuid),
  atum_private.company_board_welcome_copy(text,text),
  atum_private.company_board_welcome_seed(uuid),
  atum_private.company_board_welcome_locale_pre_0368(uuid),
  atum_private.company_board_welcome_copy_pre_0368(text,text),
  atum_private.company_board_welcome_seed_pre_0368(uuid),
  atum_private.company_onboarding_channel_insert(),
  atum_private.company_onboarding_welcome_ready(uuid),
  atum_private.company_onboarding_welcome_suppress(),
  atum.company_onboarding_welcome_work(uuid,text,uuid),
  atum.company_onboarding_welcome_commit(uuid,text,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.company_onboarding_welcome_work(uuid,text,uuid),
  atum.company_onboarding_welcome_commit(uuid,text,jsonb) to service_role;

commit;
