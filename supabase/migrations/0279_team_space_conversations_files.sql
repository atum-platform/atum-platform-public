-- 0279: Team Space C3 company conversations plus shared file/room target authority.
begin;
set local lock_timeout='10s';
do $guard$ begin
  if to_regclass('atum_private.company_conversations') is not null
    or to_regclass('atum_private.company_drive_files_v12') is not null
    or to_regprocedure('atum.company_room_target_reconciled_v12(uuid,text,uuid,jsonb,jsonb)') is not null then
    raise exception '0279 apply refused: already applied or partial state';
  end if;
  if to_regprocedure('atum.company_channel_command_v14(uuid,uuid,uuid,jsonb)') is null then
    raise exception '0279 refused: apply 0278 first';
  end if;
end $guard$;

create table atum_private.company_conversations(
  id uuid primary key default gen_random_uuid(),company uuid not null references atum_private.company_workspaces(principal),
  kind text not null check(kind in ('dm','group_dm')),state text not null default 'provisioning'
    check(state in ('provisioning','active','read_only')),
  participant_digest text not null check(participant_digest~'^[a-f0-9]{64}$'),
  generation bigint not null default 1 check(generation>0),created_by uuid not null references atum.principals(id),
  created_at timestamptz not null default clock_timestamp(),unique(company,participant_digest),unique(company,id)
);
create table atum_private.company_conversation_participants(
  company uuid not null,conversation uuid not null,member uuid not null,admission_epoch bigint not null check(admission_epoch>0),
  primary key(company,conversation,member),
  foreign key(company,conversation) references atum_private.company_conversations(company,id),
  foreign key(company,member) references atum_private.company_memberships(company,member)
);
create table atum_private.company_conversation_hidden(
  conversation uuid not null references atum_private.company_conversations(id),member uuid not null references atum.principals(id),
  hidden boolean not null,updated_at timestamptz not null default clock_timestamp(),primary key(conversation,member)
);
create table atum_private.company_conversation_requests(
  actor uuid not null references atum.principals(id),request uuid not null,operation text not null,
  company uuid not null,conversation uuid,input jsonb not null,result jsonb not null,
  created_at timestamptz not null default clock_timestamp(),primary key(actor,request),unique(request)
);
create table atum_private.company_conversation_rooms(
  company uuid not null,conversation uuid not null,room text unique,
  reconciled_authority_generation bigint not null default 0 check(reconciled_authority_generation>=0),
  reconciled_generation bigint not null default 0 check(reconciled_generation>=0),
  reconciled_manager_epoch bigint not null default 0 check(reconciled_manager_epoch>=0),
  reconciled_state text check(reconciled_state is null or reconciled_state in ('active','read_only')),
  reconciled_members uuid[] not null default '{}',reconciled_exclusions uuid[] not null default '{}',
  policy_witness text check(policy_witness is null or policy_witness~'^[a-f0-9]{64}$'),
  updated_at timestamptz not null default clock_timestamp(),
  primary key(company,conversation),foreign key(company,conversation) references atum_private.company_conversations(company,id)
);
create table atum_private.company_drive_files_v12(
  id uuid primary key default gen_random_uuid(),company uuid not null references atum_private.company_workspaces(principal),
  audience_kind text not null check(audience_kind in ('channel','conversation')),audience_target uuid not null,
  channel_visibility text check(channel_visibility is null or channel_visibility in ('public','private')),
  uploader uuid not null references atum.principals(id),uploader_epoch bigint not null check(uploader_epoch>0),reserve_request uuid not null,
  reserve_hash text not null check(reserve_hash~'^[a-f0-9]{64}$'),revision integer not null default 1 check(revision=1),
  name text not null check(length(name) between 1 and 255 and btrim(name)<>'' and name!~'[[:cntrl:]]'),
  content_type text not null check(content_type~'^[A-Za-z0-9!#$&^_.+-]{1,64}/[A-Za-z0-9!#$&^_.+-]{1,63}$'),
  byte_size integer not null check(byte_size between 0 and 20971520),sha256 text not null check(sha256~'^[a-f0-9]{64}$'),
  audience_generation bigint not null check(audience_generation>0),upload_session uuid not null unique default gen_random_uuid(),
  upload_expires_at timestamptz not null default clock_timestamp()+interval '15 minutes',
  state text not null default 'reserved' check(state in ('reserved','uploading','uploaded','ready','failed')),
  resource jsonb,etag text check(etag is null or length(etag) between 1 and 512 and etag~'^[!-~]+$'),
  created_at timestamptz not null default clock_timestamp(),updated_at timestamptz not null default clock_timestamp(),
  ready_at timestamptz,unique(uploader,reserve_request),unique(company,id),
  check((audience_kind='channel')=(channel_visibility is not null)),check((state='ready')=(ready_at is not null)),
  check((resource is null)=(etag is null)),check(atum_private.company_drive_resource_valid(resource)),
  check((state in ('uploaded','ready'))=(resource is not null))
);
create index company_drive_files_v12_target_idx
  on atum_private.company_drive_files_v12(company,audience_kind,audience_target,created_at,id);
create table atum_private.company_drive_file_v12_requests(
  actor uuid not null references atum.principals(id),request uuid not null,operation text not null,
  file uuid not null references atum_private.company_drive_files_v12(id),input jsonb not null,result jsonb not null,
  created_at timestamptz not null default clock_timestamp(),primary key(actor,request),unique(request)
);
create table atum_private.company_drive_file_download_grants_v12(
  id uuid primary key default gen_random_uuid(),file uuid not null references atum_private.company_drive_files_v12(id),
  actor uuid not null references atum.principals(id),viewer_epoch bigint not null check(viewer_epoch>0),
  audience_generation bigint not null check(audience_generation>=0),created_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz not null default clock_timestamp()+interval '120 seconds'
);
create table atum_private.company_drive_file_previews_v12(
  id uuid primary key default gen_random_uuid(),file uuid not null references atum_private.company_drive_files_v12(id),
  actor uuid not null references atum.principals(id),viewer_epoch bigint not null check(viewer_epoch>0),
  audience_generation bigint not null check(audience_generation>0),transform_version bigint not null check(transform_version>0),
  scope_digest text not null check(scope_digest~'^[a-f0-9]{64}$'),state text not null default 'pending'
    check(state in ('pending','ready','failed')),content_type text,byte_size integer,
  created_at timestamptz not null default clock_timestamp(),updated_at timestamptz not null default clock_timestamp(),
  unique(file,actor,viewer_epoch,audience_generation,transform_version),
  check((state='ready')=(content_type is not null and byte_size is not null)),
  check(content_type is null or content_type~'^[A-Za-z0-9!#$&^_.+-]{1,64}/[A-Za-z0-9!#$&^_.+-]{1,63}$'),
  check(byte_size is null or byte_size between 0 and 20971520)
);
alter table atum_private.company_conversations enable row level security;
alter table atum_private.company_conversation_participants enable row level security;
alter table atum_private.company_conversation_hidden enable row level security;
alter table atum_private.company_conversation_requests enable row level security;
alter table atum_private.company_conversation_rooms enable row level security;
alter table atum_private.company_drive_files_v12 enable row level security;
alter table atum_private.company_drive_file_v12_requests enable row level security;
alter table atum_private.company_drive_file_download_grants_v12 enable row level security;
alter table atum_private.company_drive_file_previews_v12 enable row level security;
revoke all on atum_private.company_conversations,atum_private.company_conversation_participants,
  atum_private.company_conversation_hidden,atum_private.company_conversation_requests,
  atum_private.company_conversation_rooms,atum_private.company_drive_files_v12,
  atum_private.company_drive_file_v12_requests,atum_private.company_drive_file_download_grants_v12,
  atum_private.company_drive_file_previews_v12 from public,anon,authenticated,service_role;

create function atum_private.company_conversation_digest(p_company uuid,p_kind text,p_members uuid[])
returns text language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare v_preimage text;
begin
  select 'atum.company-conversation-participant-set/1'||chr(10)||
    'companyId='||p_company::text||chr(10)||'kind='||p_kind||chr(10)||
    string_agg('member='||r.member_ref||':'||m.admission_epoch::text||chr(10),'' order by convert_to(r.member_ref,'UTF8'))
    into v_preimage from unnest(p_members) u(member)
    join atum_private.company_memberships m on m.company=p_company and m.member=u.member
    join atum_private.company_member_refs r on r.company=m.company and r.member=m.member;
  return encode(extensions.digest(convert_to(v_preimage,'UTF8'),'sha256'),'hex');
end $$;

create function atum_private.company_conversation_audience(p_actor uuid,p_company uuid,p_conversation uuid)
returns boolean language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum_private.company_conversation_participants p
    join atum_private.company_memberships m on m.company=p.company and m.member=p.member
    where p.company=p_company and p.conversation=p_conversation and p.member=p_actor
      and m.state='active' and m.admission_epoch=p.admission_epoch)
$$;

create function atum_private.company_conversation_membership_changed() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  update atum_private.company_conversations c set state='read_only',generation=generation+1
    where c.company=new.company and c.state<>'read_only'
      and exists(select 1 from atum_private.company_conversation_participants p
        where p.company=c.company and p.conversation=c.id and p.member=new.member)
      and (select count(*) from atum_private.company_conversation_participants p
        join atum_private.company_memberships m on m.company=p.company and m.member=p.member
          and m.state='active' and m.admission_epoch=p.admission_epoch
        where p.company=c.company and p.conversation=c.id)<2;
  return new;
end $$;
create trigger company_conversation_membership_changed
after update of state,admission_epoch on atum_private.company_memberships
for each row execute function atum_private.company_conversation_membership_changed();

create function atum_private.company_conversation_projection(p_actor uuid,p_company uuid,p_conversation uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_conversations; v_participants jsonb;
begin
  if not atum_private.company_conversation_audience(p_actor,p_company,p_conversation)
    then raise exception 'conversation_unavailable'; end if;
  select * into c from atum_private.company_conversations where company=p_company and id=p_conversation;
  select coalesce(jsonb_agg(jsonb_build_object('memberRef',r.member_ref,'admissionEpoch',p.admission_epoch,
    'handle',case when m.state='active' and m.admission_epoch=p.admission_epoch then atum_private.company_member_handle(p.member) end,
    'displayName',null) order by convert_to(r.member_ref,'UTF8')),'[]'::jsonb)
    into v_participants from atum_private.company_conversation_participants p
    join atum_private.company_member_refs r on r.company=p.company and r.member=p.member
    join atum_private.company_memberships m on m.company=p.company and m.member=p.member
    where p.company=p_company and p.conversation=p_conversation;
  return jsonb_build_object('id',c.id,'companyId',c.company,'kind',c.kind,'state',c.state,
    'participants',v_participants,'participantSetDigest',c.participant_digest,
    'authorityGeneration',(select generation from atum_private.company_workspaces where principal=c.company),
    'conversationGeneration',c.generation,
    'room',(select case when cr.room is null then jsonb_build_object('state','not_provisioned','roomId',null)
      else jsonb_build_object('state','ready','roomId',cr.room) end
      from atum_private.company_conversation_rooms cr where cr.company=c.company and cr.conversation=c.id),
    'hidden',coalesce((select hidden from atum_private.company_conversation_hidden
      where conversation=c.id and member=p_actor),false));
end $$;

create function atum.company_conversation_read_v15(p_actor uuid,p_operation text,p_company uuid,p_conversation uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  if p_operation='directory' then
    return jsonb_build_object('schemaVersion',6,'conversations',coalesce((select jsonb_agg(
      atum_private.company_conversation_projection(p_actor,p_company,p.conversation) order by p.conversation)
      from atum_private.company_conversation_participants p
      join atum_private.company_memberships m on m.company=p.company and m.member=p.member
      where p.company=p_company and p.member=p_actor and m.state='active' and m.admission_epoch=p.admission_epoch),'[]'::jsonb));
  elsif p_operation='read' then return jsonb_build_object('schemaVersion',6,
    'conversation',atum_private.company_conversation_projection(p_actor,p_company,p_conversation),'replayed',false);
  end if;
  raise exception 'matrix_invalid';
end $$;

create function atum.company_conversation_command_v15(p_actor uuid,p_operation text,p_company uuid,p_conversation uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_request uuid; v_prior atum_private.company_conversation_requests; v_refs text[]; v_members uuid[];
  v_kind text; v_digest text; v_id uuid; v_result jsonb;
begin
  if p_actor is null or p_company is null or p_input is null or jsonb_typeof(p_input)<>'object'
    or octet_length(p_input::text)>8192
    or coalesce(p_input->>'requestId','')!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    then raise exception 'matrix_invalid'; end if;
  if p_operation in ('open','expand') then
    if (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
        is distinct from array['participantMemberRefs','requestId']::text[]
      or jsonb_typeof(p_input->'participantMemberRefs')<>'array'
      or p_operation='open' and p_conversation is not null
      or p_operation='expand' and p_conversation is null
      then raise exception 'matrix_invalid'; end if;
  elsif p_operation='hidden' then
    if (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
        is distinct from array['hidden','requestId']::text[]
      or jsonb_typeof(p_input->'hidden')<>'boolean' or p_conversation is null
      then raise exception 'matrix_invalid'; end if;
  else raise exception 'matrix_invalid'; end if;
  perform atum_private.company_role_v13(p_actor,p_company);
  if p_operation in ('expand','hidden')
    and not atum_private.company_conversation_audience(p_actor,p_company,p_conversation)
    then raise exception 'conversation_unavailable'; end if;
  v_request:=(p_input->>'requestId')::uuid;
  perform pg_advisory_xact_lock(hashtextextended('conversation:'||p_actor::text||':'||v_request::text,279));
  if exists(select 1 from atum_private.company_conversation_requests where request=v_request and actor<>p_actor)
    then raise exception 'participant_set_conflict' using errcode='PT409'; end if;
  select * into v_prior from atum_private.company_conversation_requests where actor=p_actor and request=v_request;
  if found then
    if (v_prior.operation,v_prior.company,v_prior.input) is distinct from
      (p_operation,p_company,p_input) then raise exception 'participant_set_conflict' using errcode='PT409'; end if;
    if v_prior.conversation is not null and not atum_private.company_conversation_audience(p_actor,p_company,v_prior.conversation)
      then raise exception 'conversation_unavailable'; end if;
    return jsonb_set(v_prior.result,'{replayed}','true'::jsonb);
  end if;
  if p_operation in ('open','expand') then
    select array_agg(distinct value order by value) into v_refs from jsonb_array_elements_text(p_input->'participantMemberRefs');
    if coalesce(array_length(v_refs,1),0) not between 2 and 9
      or array_length(v_refs,1)<>jsonb_array_length(p_input->'participantMemberRefs') then raise exception 'participant_limit' using errcode='PT409'; end if;
    select array_agg(r.member order by convert_to(r.member_ref,'UTF8')) into v_members
      from atum_private.company_member_refs r join atum_private.company_memberships m
        on m.company=r.company and m.member=r.member
      join atum.principals h on h.id=m.member
      where r.company=p_company and r.member_ref=any(v_refs) and m.state='active' and m.admission_epoch>0
        and h.kind='human' and h.state='active';
    if coalesce(array_length(v_members,1),0)<>coalesce(array_length(v_refs,1),0)
      or not coalesce(p_actor=any(v_members),false)
      then raise exception 'participant_unavailable'; end if;
    if p_operation='expand' then
      if not (select array_agg(member order by member)<@v_members from atum_private.company_conversation_participants
          where company=p_company and conversation=p_conversation) then raise exception 'participant_set_conflict' using errcode='PT409'; end if;
    end if;
    v_kind:=case when array_length(v_members,1)=2 then 'dm' else 'group_dm' end;
    v_digest:=atum_private.company_conversation_digest(p_company,v_kind,v_members);
    insert into atum_private.company_conversations(company,kind,participant_digest,created_by)
      values(p_company,v_kind,v_digest,p_actor)
      on conflict(company,participant_digest) do update
        set participant_digest=excluded.participant_digest
      returning id into v_id;
    insert into atum_private.company_conversation_participants(company,conversation,member,admission_epoch)
      select p_company,v_id,m.member,m.admission_epoch from atum_private.company_memberships m
      where m.company=p_company and m.member=any(v_members)
      on conflict(company,conversation,member) do nothing;
    insert into atum_private.company_conversation_rooms(company,conversation) values(p_company,v_id)
      on conflict(company,conversation) do nothing;
    v_result:=jsonb_build_object('schemaVersion',6,'conversation',
      atum_private.company_conversation_projection(p_actor,p_company,v_id),'replayed',false);
  elsif p_operation='hidden' then
    insert into atum_private.company_conversation_hidden(conversation,member,hidden)
      values(p_conversation,p_actor,(p_input->>'hidden')::boolean)
      on conflict(conversation,member) do update set hidden=excluded.hidden,updated_at=clock_timestamp();
    v_id:=p_conversation;
    v_result:=jsonb_build_object('schemaVersion',6,'conversationId',p_conversation,
      'hidden',(p_input->>'hidden')::boolean,'replayed',false);
  end if;
  insert into atum_private.company_conversation_requests(actor,request,operation,company,conversation,input,result)
    values(p_actor,v_request,p_operation,p_company,v_id,p_input,v_result);
  return v_result;
end $$;

create function atum.company_file_audience_v12(p_actor uuid,p_company uuid,p_kind text,p_target uuid,
  p_viewer_epoch bigint,p_audience_generation bigint) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum_private.company_memberships m where m.company=p_company and m.member=p_actor
    and m.state='active' and m.admission_epoch=p_viewer_epoch)
    and p_audience_generation>0
    and case when p_kind='channel' then atum_private.company_channel_audience(p_actor,p_company,p_target)
      when p_kind='conversation' then atum_private.company_conversation_audience(p_actor,p_company,p_target)
      else false end
$$;

create function atum_private.company_file_reader_fence_v12(
  p_actor uuid,p_company uuid,p_kind text,p_target uuid
) returns bigint language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select case when p_kind='channel' then coalesce((select a.generation
      from atum_private.company_channel_admissions a
      join atum_private.company_memberships m on m.company=a.company and m.member=a.member
        and m.state='active' and m.admission_epoch=a.membership_epoch
      where a.company=p_company and a.channel=p_target and a.member=p_actor and a.state='active'),0)
    when p_kind='conversation' and atum_private.company_conversation_audience(p_actor,p_company,p_target)
      then 0 else -1 end
$$;

create function atum_private.company_file_target_assert_v12(p_actor uuid,p_company uuid,p_audience jsonb,
  p_viewer_epoch bigint,p_audience_generation bigint,p_write boolean) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_epoch bigint; v_kind text; v_target uuid; c atum_private.company_channels;
  cv atum_private.company_conversations;
begin
  if p_actor is null or p_company is null or p_audience is null or jsonb_typeof(p_audience)<>'object'
    or p_viewer_epoch is null or p_viewer_epoch<1 or p_audience_generation is null or p_audience_generation<1
    then raise exception 'target_mismatch' using errcode='PT409'; end if;
  select admission_epoch into v_epoch from atum_private.company_memberships
    where company=p_company and member=p_actor and state='active';
  if not found then raise exception 'audience_revoked' using errcode='42501'; end if;
  if v_epoch<>p_viewer_epoch then raise exception 'admission_epoch_stale' using errcode='PT409'; end if;
  v_kind:=p_audience->>'kind';
  if v_kind='channel' then
    if (select array_agg(k order by k) from jsonb_object_keys(p_audience) k)
        is distinct from array['channel_id','kind','visibility']::text[]
      or coalesce(p_audience->>'channel_id','')!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      or p_audience->>'visibility' not in ('public','private') then
      raise exception 'target_mismatch' using errcode='PT409';
    end if;
    v_target:=(p_audience->>'channel_id')::uuid;
    if not atum_private.company_channel_audience(p_actor,p_company,v_target)
      then raise exception 'audience_revoked' using errcode='42501'; end if;
    select * into c from atum_private.company_channels where company=p_company and id=v_target;
    if not found or c.visibility<>p_audience->>'visibility' then
      raise exception 'target_mismatch' using errcode='PT409';
    end if;
    if p_write and c.state<>'active' then
      raise exception 'audience_revoked' using errcode='42501';
    end if;
  elsif v_kind='conversation' then
    if (select array_agg(k order by k) from jsonb_object_keys(p_audience) k)
        is distinct from array['conversation_id','kind']::text[]
      or coalesce(p_audience->>'conversation_id','')!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then
      raise exception 'target_mismatch' using errcode='PT409';
    end if;
    v_target:=(p_audience->>'conversation_id')::uuid;
    if not atum_private.company_conversation_audience(p_actor,p_company,v_target)
      then raise exception 'audience_revoked' using errcode='42501'; end if;
    select * into cv from atum_private.company_conversations where company=p_company and id=v_target;
    if not found then raise exception 'target_mismatch' using errcode='PT409'; end if;
    if p_write and cv.state='read_only' then
      raise exception 'audience_revoked' using errcode='42501';
    end if;
  else raise exception 'target_mismatch' using errcode='PT409'; end if;
end $$;

create function atum_private.company_drive_file_ref_v12(f atum_private.company_drive_files_v12) returns jsonb
language sql immutable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('v',2,'company_id',f.company,'audience',case when f.audience_kind='channel'
    then jsonb_build_object('kind','channel','channel_id',f.audience_target,'visibility',f.channel_visibility)
    else jsonb_build_object('kind','conversation','conversation_id',f.audience_target) end,
    'file_id',f.id,'revision',f.revision,'name',f.name,'content_type',f.content_type,
    'size',f.byte_size,'sha256',f.sha256)
$$;

create function atum_private.company_drive_file_assert_v12(p_actor uuid,p_file jsonb,
  p_viewer_epoch bigint,p_audience_generation bigint,p_write boolean default false)
returns atum_private.company_drive_files_v12
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare f atum_private.company_drive_files_v12; v_audience jsonb; v_company uuid; v_current_generation bigint;
begin
  if p_file is null or jsonb_typeof(p_file)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_file) k)
      is distinct from array['audience','company_id','content_type','file_id','name','revision','sha256','size','v']::text[]
    or p_file->>'v'<>'2' or p_file->>'revision'<>'1'
    or coalesce(p_file->>'company_id','')!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or coalesce(p_file->>'file_id','')!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' then
    raise exception 'target_mismatch' using errcode='PT409';
  end if;
  v_company:=(p_file->>'company_id')::uuid;
  v_audience:=p_file->'audience';
  perform atum_private.company_file_target_assert_v12(p_actor,v_company,v_audience,
    p_viewer_epoch,p_audience_generation,p_write);
  select * into f from atum_private.company_drive_files_v12 where id=(p_file->>'file_id')::uuid;
  if not found or atum_private.company_drive_file_ref_v12(f)<>p_file then
    raise exception 'target_mismatch' using errcode='PT409';
  end if;
  v_current_generation:=case when f.audience_kind='channel' then
      (select generation from atum_private.company_channels where company=f.company and id=f.audience_target)
    else (select generation from atum_private.company_conversations where company=f.company and id=f.audience_target) end;
  if p_audience_generation<>f.audience_generation
    and p_audience_generation is distinct from v_current_generation then
    raise exception 'audience_generation_stale' using errcode='PT409';
  end if;
  if f.state in ('reserved','uploading') and f.upload_expires_at<=clock_timestamp() then
    update atum_private.company_drive_files_v12 set state='failed',updated_at=clock_timestamp()
      where id=f.id returning * into f;
  end if;
  return f;
end $$;

create function atum_private.company_drive_file_request_v12(p_actor uuid,p_request uuid,p_operation text,
  p_file uuid,p_input jsonb,p_result jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  insert into atum_private.company_drive_file_v12_requests(actor,request,operation,file,input,result)
    values(p_actor,p_request,p_operation,p_file,p_input,p_result);
  return p_result;
end $$;

create function atum.company_drive_file_reserve_v12(p_actor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_request uuid; v_company uuid; v_kind text; v_target uuid; v_hash text;
  v_prior atum_private.company_drive_file_v12_requests; f atum_private.company_drive_files_v12;
  s atum_private.company_drive_spaces; v_result jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>8192
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['audience','audienceGeneration','companyId','contentType','name','requestId','sha256','size','viewerAdmissionEpoch']::text[]
    or coalesce(p_input->>'requestId','')!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or coalesce(p_input->>'companyId','')!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or jsonb_typeof(p_input->'viewerAdmissionEpoch')<>'number' or jsonb_typeof(p_input->'audienceGeneration')<>'number'
    or jsonb_typeof(p_input->'name')<>'string' or length(p_input->>'name') not between 1 and 255
    or btrim(p_input->>'name')='' or p_input->>'name'~'[[:cntrl:]]'
    or coalesce(p_input->>'contentType','')!~'^[A-Za-z0-9!#$&^_.+-]{1,64}/[A-Za-z0-9!#$&^_.+-]{1,63}$'
    or jsonb_typeof(p_input->'size')<>'number' or (p_input->>'size')::bigint not between 0 and 20971520
    or coalesce(p_input->>'sha256','')!~'^[a-f0-9]{64}$' then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid; v_company:=(p_input->>'companyId')::uuid;
  perform atum_private.company_file_target_assert_v12(p_actor,v_company,p_input->'audience',
    (p_input->>'viewerAdmissionEpoch')::bigint,(p_input->>'audienceGeneration')::bigint,true);
  perform pg_advisory_xact_lock(hashtextextended('company-file-v12:'||p_actor::text||':'||v_request::text,279));
  if exists(select 1 from atum_private.company_drive_file_v12_requests where request=v_request and actor<>p_actor)
    then raise exception 'target_mismatch' using errcode='PT409'; end if;
  select * into v_prior from atum_private.company_drive_file_v12_requests where actor=p_actor and request=v_request;
  if found then
    if v_prior.operation<>'reserve' or v_prior.input<>p_input then raise exception 'target_mismatch' using errcode='PT409'; end if;
    return jsonb_set(v_prior.result,'{replayed}','true'::jsonb);
  end if;
  s:=atum_private.company_drive_space_enqueue(v_company);
  if s.state<>'active' or s.space_id is null or s.reconciled_generation<>s.desired_generation
    then raise exception 'provider_unavailable' using errcode='PT503'; end if;
  v_kind:=p_input#>>'{audience,kind}';
  v_target:=case when v_kind='channel' then (p_input#>>'{audience,channel_id}')::uuid
    else (p_input#>>'{audience,conversation_id}')::uuid end;
  if (p_input->>'audienceGeneration')::bigint is distinct from (case when v_kind='channel' then
      (select generation from atum_private.company_channels where company=v_company and id=v_target)
    else (select generation from atum_private.company_conversations where company=v_company and id=v_target) end)
    then raise exception 'audience_generation_stale' using errcode='PT409'; end if;
  v_hash:=encode(extensions.digest(convert_to(p_input::text,'UTF8'),'sha256'),'hex');
  insert into atum_private.company_drive_files_v12(company,audience_kind,audience_target,channel_visibility,
    uploader,uploader_epoch,reserve_request,reserve_hash,name,content_type,byte_size,sha256,audience_generation)
    values(v_company,v_kind,v_target,case when v_kind='channel' then p_input#>>'{audience,visibility}' end,
      p_actor,(p_input->>'viewerAdmissionEpoch')::bigint,v_request,v_hash,p_input->>'name',p_input->>'contentType',(p_input->>'size')::integer,
      p_input->>'sha256',(p_input->>'audienceGeneration')::bigint) returning * into f;
  v_result:=jsonb_build_object('schemaVersion',2,'file',atum_private.company_drive_file_ref_v12(f),
    'uploadSessionId',f.upload_session,'audienceGeneration',f.audience_generation,'replayed',false);
  return atum_private.company_drive_file_request_v12(p_actor,v_request,'reserve',f.id,p_input,v_result);
end $$;

create function atum.company_drive_file_publish_v12(p_actor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_request uuid; v_prior atum_private.company_drive_file_v12_requests;
  f atum_private.company_drive_files_v12; v_result jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['audienceGeneration','file','requestId','viewerAdmissionEpoch']::text[]
    or coalesce(p_input->>'requestId','')!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or jsonb_typeof(p_input->'viewerAdmissionEpoch')<>'number' or jsonb_typeof(p_input->'audienceGeneration')<>'number'
    then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid;
  f:=atum_private.company_drive_file_assert_v12(p_actor,p_input->'file',
    (p_input->>'viewerAdmissionEpoch')::bigint,(p_input->>'audienceGeneration')::bigint,true);
  if f.uploader<>p_actor then raise exception 'audience_revoked' using errcode='42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('company-file-v12:'||p_actor::text||':'||v_request::text,279));
  select * into v_prior from atum_private.company_drive_file_v12_requests where actor=p_actor and request=v_request;
  if found then
    if v_prior.operation<>'publish' or v_prior.file<>f.id or v_prior.input<>p_input
      then raise exception 'target_mismatch' using errcode='PT409'; end if;
    return jsonb_set(v_prior.result,'{replayed}','true'::jsonb);
  end if;
  if exists(select 1 from atum_private.company_drive_file_v12_requests where request=v_request)
    then raise exception 'target_mismatch' using errcode='PT409'; end if;
  if f.state='uploaded' then
    update atum_private.company_drive_files_v12 set state='ready',ready_at=clock_timestamp(),updated_at=clock_timestamp()
      where id=f.id returning * into f;
  elsif f.state<>'ready' then raise exception 'provider_unavailable' using errcode='PT503'; end if;
  v_result:=jsonb_build_object('schemaVersion',2,'file',atum_private.company_drive_file_ref_v12(f),
    'status','ready','audienceGeneration',f.audience_generation,'replayed',false);
  return atum_private.company_drive_file_request_v12(p_actor,v_request,'publish',f.id,p_input,v_result);
end $$;

create function atum.company_drive_file_status_v12(p_actor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare f atum_private.company_drive_files_v12;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['audienceGeneration','file','viewerAdmissionEpoch']::text[]
    or jsonb_typeof(p_input->'viewerAdmissionEpoch')<>'number' or jsonb_typeof(p_input->'audienceGeneration')<>'number'
    then raise exception 'matrix_invalid'; end if;
  f:=atum_private.company_drive_file_assert_v12(p_actor,p_input->'file',
    (p_input->>'viewerAdmissionEpoch')::bigint,(p_input->>'audienceGeneration')::bigint,false);
  return jsonb_build_object('schemaVersion',2,'fileId',f.id,'status',case when f.state='uploaded' then 'uploading' else f.state end,
    'audienceGeneration',f.audience_generation,'viewerAdmissionEpoch',(p_input->>'viewerAdmissionEpoch')::bigint);
end $$;

create function atum.company_drive_file_download_grant_v12(p_actor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_request uuid; v_prior atum_private.company_drive_file_v12_requests;
  f atum_private.company_drive_files_v12; g atum_private.company_drive_file_download_grants_v12; v_result jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['audienceGeneration','file','requestId','viewerAdmissionEpoch']::text[]
    or coalesce(p_input->>'requestId','')!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid;
  f:=atum_private.company_drive_file_assert_v12(p_actor,p_input->'file',
    (p_input->>'viewerAdmissionEpoch')::bigint,(p_input->>'audienceGeneration')::bigint,false);
  if f.state<>'ready' then raise exception 'provider_unavailable' using errcode='PT503'; end if;
  perform pg_advisory_xact_lock(hashtextextended('company-file-v12:'||p_actor::text||':'||v_request::text,279));
  select * into v_prior from atum_private.company_drive_file_v12_requests where actor=p_actor and request=v_request;
  if found then
    if v_prior.operation<>'download_grant' or v_prior.file<>f.id or v_prior.input<>p_input
      then raise exception 'target_mismatch' using errcode='PT409'; end if;
    return jsonb_set(v_prior.result,'{replayed}','true'::jsonb);
  end if;
  if exists(select 1 from atum_private.company_drive_file_v12_requests where request=v_request)
    then raise exception 'target_mismatch' using errcode='PT409'; end if;
  insert into atum_private.company_drive_file_download_grants_v12(file,actor,viewer_epoch,audience_generation)
    values(f.id,p_actor,(p_input->>'viewerAdmissionEpoch')::bigint,
      atum_private.company_file_reader_fence_v12(p_actor,f.company,f.audience_kind,f.audience_target)) returning * into g;
  v_result:=jsonb_build_object('schemaVersion',2,'fileId',f.id,'downloadGrantId',g.id,
    'expiresAt',floor(extract(epoch from g.expires_at))::bigint,'audienceGeneration',f.audience_generation,
    'viewerAdmissionEpoch',g.viewer_epoch,'replayed',false);
  return atum_private.company_drive_file_request_v12(p_actor,v_request,'download_grant',f.id,p_input,v_result);
end $$;

create function atum.company_drive_file_preview_v12(p_actor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_request uuid; v_prior atum_private.company_drive_file_v12_requests;
  f atum_private.company_drive_files_v12; p atum_private.company_drive_file_previews_v12;
  v_scope text; v_result jsonb; v_prior_found boolean;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['audienceGeneration','file','requestId','transformVersion','viewerAdmissionEpoch']::text[]
    or coalesce(p_input->>'requestId','')!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or jsonb_typeof(p_input->'transformVersion')<>'number' or (p_input->>'transformVersion')::bigint<1
    then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid;
  f:=atum_private.company_drive_file_assert_v12(p_actor,p_input->'file',
    (p_input->>'viewerAdmissionEpoch')::bigint,(p_input->>'audienceGeneration')::bigint,false);
  if f.state<>'ready' then raise exception 'preview_unavailable' using errcode='PT503'; end if;
  perform pg_advisory_xact_lock(hashtextextended('company-file-v12:'||p_actor::text||':'||v_request::text,279));
  select * into v_prior from atum_private.company_drive_file_v12_requests where actor=p_actor and request=v_request;
  v_prior_found:=found;
  if v_prior_found then
    if v_prior.operation<>'preview' or v_prior.file<>f.id or v_prior.input<>p_input
      then raise exception 'preview_scope_mismatch' using errcode='PT409'; end if;
    if not v_prior.result ? '_error' then return v_prior.result; end if;
  end if;
  if not v_prior_found and exists(select 1 from atum_private.company_drive_file_v12_requests where request=v_request)
    then raise exception 'preview_scope_mismatch' using errcode='PT409'; end if;
  v_scope:=encode(extensions.digest(convert_to('atum.company-file-preview/1'||chr(10)||'file='||f.id::text||chr(10)||
    'actor='||p_actor::text||chr(10)||'epoch='||(p_input->>'viewerAdmissionEpoch')||chr(10)||
    'audienceGeneration='||f.audience_generation::text||chr(10)||'transform='||(p_input->>'transformVersion')||chr(10),'UTF8'),'sha256'),'hex');
  insert into atum_private.company_drive_file_previews_v12(file,actor,viewer_epoch,audience_generation,transform_version,scope_digest)
    values(f.id,p_actor,(p_input->>'viewerAdmissionEpoch')::bigint,f.audience_generation,
      (p_input->>'transformVersion')::bigint,v_scope)
    on conflict(file,actor,viewer_epoch,audience_generation,transform_version) do update
      set scope_digest=excluded.scope_digest,updated_at=clock_timestamp() returning * into p;
  if p.state<>'ready' then
    if not v_prior_found then
      perform atum_private.company_drive_file_request_v12(p_actor,v_request,'preview',f.id,p_input,
        jsonb_build_object('_error','preview_unavailable'));
    end if;
    return jsonb_build_object('_error','preview_unavailable');
  end if;
  v_result:=jsonb_build_object('schemaVersion',2,'fileId',f.id,'previewId',p.id,'contentType',p.content_type,
    'size',p.byte_size,'scopeDigest',p.scope_digest,'audienceGeneration',p.audience_generation,
    'viewerAdmissionEpoch',p.viewer_epoch);
  if v_prior_found then
    update atum_private.company_drive_file_v12_requests set result=v_result
      where actor=p_actor and request=v_request;
    return v_result;
  end if;
  return atum_private.company_drive_file_request_v12(p_actor,v_request,'preview',f.id,p_input,v_result);
end $$;

create function atum.company_drive_file_preview_settle_v12(p_preview uuid,p_scope_digest text,
  p_content_type text,p_size integer) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_scope_digest!~'^[a-f0-9]{64}$'
    or p_content_type!~'^[A-Za-z0-9!#$&^_.+-]{1,64}/[A-Za-z0-9!#$&^_.+-]{1,63}$'
    or p_size not between 0 and 20971520 then raise exception 'matrix_invalid'; end if;
  update atum_private.company_drive_file_previews_v12 set state='ready',content_type=p_content_type,
    byte_size=p_size,updated_at=clock_timestamp() where id=p_preview and scope_digest=p_scope_digest and state='pending';
  return found;
end $$;

create function atum.company_drive_file_ingress_check_v12(p_upload_session uuid,p_file uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare f atum_private.company_drive_files_v12; s atum_private.company_drive_spaces; v_audience jsonb;
begin
  select * into f from atum_private.company_drive_files_v12
    where id=p_file and upload_session=p_upload_session and upload_expires_at>clock_timestamp() for update;
  if not found or f.state not in ('reserved','uploading','uploaded') then raise exception 'matrix_denied'; end if;
  v_audience:=case when f.audience_kind='channel' then jsonb_build_object('kind','channel',
    'channel_id',f.audience_target,'visibility',f.channel_visibility)
    else jsonb_build_object('kind','conversation','conversation_id',f.audience_target) end;
  perform atum_private.company_file_target_assert_v12(f.uploader,f.company,v_audience,
    f.uploader_epoch,f.audience_generation,true);
  select * into s from atum_private.company_drive_spaces where company=f.company and state='active'
    and desired_generation=reconciled_generation for share;
  if not found or s.space_id is null then raise exception 'matrix_unavailable' using errcode='PT503'; end if;
  if f.state='reserved' then
    update atum_private.company_drive_files_v12 set state='uploading',updated_at=clock_timestamp()
      where id=f.id returning * into f;
  end if;
  return jsonb_build_object('schemaVersion',2,'fileId',f.id,'uploadSessionId',f.upload_session,
    'companyId',f.company,'audienceKind',f.audience_kind,'audienceTarget',f.audience_target,
    'spaceId',s.space_id,'rootResource',s.root_resource,
    'targetPath','Attachments/v2/'||f.audience_kind||'/'||f.audience_target::text||'/'||f.id::text,
    'name',f.name,'contentType',f.content_type,'size',f.byte_size,'sha256',f.sha256);
end $$;

create function atum.company_drive_file_ingress_settle_v12(p_upload_session uuid,p_file uuid,p_result text,
  p_resource jsonb default null,p_etag text default null,p_observed_size integer default null,
  p_observed_content_type text default null,p_observed_sha256 text default null) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare f atum_private.company_drive_files_v12; v_audience jsonb;
begin
  if p_result not in ('uploaded','failed') then raise exception 'matrix_invalid'; end if;
  select * into f from atum_private.company_drive_files_v12
    where id=p_file and upload_session=p_upload_session and upload_expires_at>clock_timestamp() for update;
  if not found then raise exception 'matrix_denied'; end if;
  v_audience:=case when f.audience_kind='channel' then jsonb_build_object('kind','channel',
    'channel_id',f.audience_target,'visibility',f.channel_visibility)
    else jsonb_build_object('kind','conversation','conversation_id',f.audience_target) end;
  perform atum_private.company_file_target_assert_v12(f.uploader,f.company,v_audience,
    f.uploader_epoch,f.audience_generation,true);
  if p_result='failed' then
    update atum_private.company_drive_files_v12 set state='failed',resource=null,etag=null,updated_at=clock_timestamp()
      where id=f.id and state in ('reserved','uploading');
    return found;
  end if;
  if p_resource is null or not atum_private.company_drive_resource_valid(p_resource)
    or p_etag is null or length(p_etag) not between 1 and 512 or p_etag!~'^[!-~]+$'
    or p_observed_size is distinct from f.byte_size or p_observed_content_type is distinct from f.content_type
    or p_observed_sha256 is distinct from f.sha256 then raise exception 'matrix_invalid'; end if;
  if f.state in ('uploaded','ready') then
    return f.resource is not distinct from p_resource and f.etag is not distinct from p_etag;
  end if;
  if f.state<>'uploading' then raise exception 'matrix_denied'; end if;
  update atum_private.company_drive_files_v12 set state='uploaded',resource=p_resource,etag=p_etag,
    updated_at=clock_timestamp() where id=f.id;
  return true;
end $$;

create function atum.company_drive_file_download_check_v12(p_grant uuid,p_file uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.company_drive_file_download_grants_v12; f atum_private.company_drive_files_v12;
  s atum_private.company_drive_spaces; v_audience jsonb;
begin
  select * into g from atum_private.company_drive_file_download_grants_v12
    where id=p_grant and file=p_file and expires_at>clock_timestamp() for update;
  if not found then raise exception 'matrix_denied'; end if;
  select * into f from atum_private.company_drive_files_v12 where id=p_file and state='ready' for share;
  if not found then raise exception 'matrix_denied'; end if;
  v_audience:=case when f.audience_kind='channel' then jsonb_build_object('kind','channel',
    'channel_id',f.audience_target,'visibility',f.channel_visibility)
    else jsonb_build_object('kind','conversation','conversation_id',f.audience_target) end;
  perform atum_private.company_file_target_assert_v12(g.actor,f.company,v_audience,g.viewer_epoch,f.audience_generation,false);
  if g.audience_generation is distinct from
      atum_private.company_file_reader_fence_v12(g.actor,f.company,f.audience_kind,f.audience_target)
    then raise exception 'audience_revoked' using errcode='42501'; end if;
  select * into s from atum_private.company_drive_spaces where company=f.company and state='active'
    and desired_generation=reconciled_generation for share;
  if not found then raise exception 'matrix_unavailable' using errcode='PT503'; end if;
  return jsonb_build_object('schemaVersion',2,'fileId',f.id,'spaceId',s.space_id,
    'rootResource',s.root_resource,'resource',f.resource,'etag',f.etag,'name',f.name,
    'contentType',f.content_type,'size',f.byte_size,'sha256',f.sha256);
end $$;

alter function atum.company_member_removal_complete(uuid,text,uuid,uuid)
  rename to company_member_removal_complete_pre_0279;
create function atum.company_member_removal_complete(
  p_controller uuid,p_credential_digest text,p_company uuid,p_member uuid
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  -- Conversation room create/bind/lifecycle is deliberately not advertised in
  -- this slice. A dormant schema row therefore cannot add an unwitnessable
  -- completion gate; platform conversation/file authority is already revoked by
  -- the company membership transition.
  return atum.company_member_removal_complete_pre_0279(
    p_controller,p_credential_digest,p_company,p_member
  );
end $$;

create function atum.company_room_target_plan_v12(p_controller uuid,p_digest text,p_company uuid,p_target jsonb,p_epoch bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.company_conversations; w atum_private.company_workspaces;
  r atum_private.company_conversation_rooms; m atum_private.company_channel_manager;
  v_channel jsonb; v_recipients jsonb; v_exclusions jsonb; v_unresolved jsonb; v_possible jsonb;
begin
  if not atum_private.cloud_controller_current(p_controller,p_digest) then raise exception 'matrix_denied'; end if;
  select * into m from atum_private.company_channel_manager where singleton and controller=p_controller
    and assignment_state='active' for share;
  if not found or p_epoch is distinct from m.assignment_epoch then raise exception 'matrix_denied'; end if;
  if p_target is null or jsonb_typeof(p_target)<>'object' then raise exception 'unsupported_target_kind' using errcode='PT409'; end if;
  if p_target->>'kind'='channel' then
    if (select array_agg(k order by k) from jsonb_object_keys(p_target) k)
        is distinct from array['channelId','kind']::text[]
      or coalesce(p_target->>'channelId','')!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
      then raise exception 'unsupported_target_kind' using errcode='PT409'; end if;
    v_channel:=atum.company_channel_room_plan_v11(p_controller,p_digest,p_company,
      (p_target->>'channelId')::uuid,p_epoch);
    return jsonb_build_object('schemaVersion',3,'companyId',p_company,'target',p_target,
      'companyGeneration',(v_channel->>'companyGeneration')::bigint,
      'targetGeneration',(v_channel->>'channelGeneration')::bigint,
      'planGeneration',(v_channel->>'planGeneration')::bigint,'desiredRecipients',v_channel->'desiredRecipients',
      'exclusions',v_channel->'exclusions','unresolvedAdmissions',v_channel->'unresolvedAdmissions',
      'possibleGrants',v_channel->'possibleGrants','action',v_channel->'action','metadata',v_channel->'metadata');
  elsif p_target->>'kind'<>'conversation' then raise exception 'unsupported_target_kind' using errcode='PT409'; end if;
  if (select array_agg(k order by k) from jsonb_object_keys(p_target) k)
      is distinct from array['conversationId','conversationKind','kind','participantSetDigest']::text[]
    or coalesce(p_target->>'conversationId','')!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_target->>'conversationKind' not in ('dm','group_dm')
    or coalesce(p_target->>'participantSetDigest','')!~'^[a-f0-9]{64}$'
    then raise exception 'unsupported_target_kind' using errcode='PT409'; end if;
  select * into w from atum_private.company_workspaces where principal=p_company for share;
  select * into c from atum_private.company_conversations where company=p_company
    and id=(p_target->>'conversationId')::uuid and participant_digest=p_target->>'participantSetDigest'
    and kind=p_target->>'conversationKind' for update;
  if not found then raise exception 'participant_digest_mismatch' using errcode='PT409'; end if;
  select * into r from atum_private.company_conversation_rooms
    where company=p_company and conversation=c.id for share;
  select coalesce(jsonb_agg(jsonb_build_object('memberRef',q.member_ref,'admissionEpoch',q.admission_epoch,
    'admissionGeneration',q.admission_epoch,'principal',q.member,'userId',q.matrix_user)
    order by q.member_ref),'[]'::jsonb) into v_recipients from (
      select p.member,p.admission_epoch,mr.member_ref,min(hu.matrix_user) matrix_user,count(*) mappings
      from atum_private.company_conversation_participants p
      join atum_private.company_memberships cm on cm.company=p.company and cm.member=p.member
        and cm.state='active' and cm.admission_epoch=p.admission_epoch
      join atum_private.company_member_refs mr on mr.company=p.company and mr.member=p.member
      join atum.principal_identities i on i.principal=p.member and i.issuer=w.issuer
      join atum_private.human_matrix_users hu on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
      where p.company=p_company and p.conversation=c.id
      group by p.member,p.admission_epoch,mr.member_ref having count(*)=1
    ) q;
  select coalesce(jsonb_agg(jsonb_build_object('memberRef',mr.member_ref,'admissionEpoch',p.admission_epoch,
    'reason','missing_matrix_mapping') order by mr.member_ref),'[]'::jsonb) into v_unresolved
    from atum_private.company_conversation_participants p
    join atum_private.company_memberships cm on cm.company=p.company and cm.member=p.member
      and cm.state='active' and cm.admission_epoch=p.admission_epoch
    join atum_private.company_member_refs mr on mr.company=p.company and mr.member=p.member
    where p.company=p_company and p.conversation=c.id
      and (select count(*) from atum.principal_identities i join atum_private.human_matrix_users hu
        on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
        where i.principal=p.member and i.issuer=w.issuer)<>1;
  select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('memberRef',mr.member_ref,
    'admissionEpoch',p.admission_epoch,'reason',case when cm.admission_epoch<>p.admission_epoch
      then 'epoch_changed' else 'company_removed' end,'principal',case when q.mappings=1 then p.member end,
    'userId',case when q.mappings=1 then q.matrix_user end)) order by mr.member_ref),'[]'::jsonb)
    into v_exclusions from atum_private.company_conversation_participants p
    join atum_private.company_memberships cm on cm.company=p.company and cm.member=p.member
    join atum_private.company_member_refs mr on mr.company=p.company and mr.member=p.member
    left join lateral (select min(hu.matrix_user) matrix_user,count(*) mappings
      from atum.principal_identities i join atum_private.human_matrix_users hu
        on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
      where i.principal=p.member and i.issuer=w.issuer) q on true
    where p.company=p_company and p.conversation=c.id
      and (cm.state<>'active' or cm.admission_epoch<>p.admission_epoch);
  select coalesce(jsonb_agg(jsonb_build_object('memberRef',mr.member_ref,'admissionEpoch',p.admission_epoch,
    'principal',p.member,'userId',hu.matrix_user,'source',case when p.member=any(r.reconciled_members)
      then 'acknowledged' else 'uncertain' end) order by mr.member_ref),'[]'::jsonb)
    into v_possible from atum_private.company_conversation_participants p
    join atum_private.company_memberships cm on cm.company=p.company and cm.member=p.member
    join atum_private.company_member_refs mr on mr.company=p.company and mr.member=p.member
    join atum.principal_identities i on i.principal=p.member and i.issuer=w.issuer
    join atum_private.human_matrix_users hu on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
    where p.company=p_company and p.conversation=c.id
      and (cm.state<>'active' or cm.admission_epoch<>p.admission_epoch)
      and (p.member=any(r.reconciled_members) or r.room is not null);
  if jsonb_array_length(v_recipients)>100 or jsonb_array_length(v_exclusions)>100
    or jsonb_array_length(v_unresolved)>100 or jsonb_array_length(v_possible)>200
    then raise exception 'plan_too_large' using errcode='PT409'; end if;
  return jsonb_build_object('schemaVersion',3,'companyId',p_company,'target',p_target,
    'companyGeneration',w.generation,'targetGeneration',c.generation,'planGeneration',c.generation,
    'desiredRecipients',v_recipients,'exclusions',v_exclusions,'unresolvedAdmissions',v_unresolved,
    'possibleGrants',v_possible,'action','reconcile','metadata',jsonb_build_object(
      'displayName',case when c.kind='dm' then 'Direct message' else 'Group message' end,'topic','',
      'posting',case when c.state='read_only' then 'participant_read_only' else 'enabled' end,
      'metadataRevision',c.generation));
end $$;

create function atum.company_room_target_reconciled_v12(
  p_controller uuid,p_digest text,p_company uuid,p_target jsonb,p_input jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.company_channel_manager; v_plan jsonb; v_expected jsonb; v_bans jsonb;
  v_possible jsonb; v_remaining integer; v_result jsonb; v_member uuid;
  v_before_generation bigint; v_after_generation bigint;
begin
  select * into m from atum_private.company_channel_manager where singleton and controller=p_controller
    and assignment_state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select count(*) from jsonb_object_keys(p_input))<>10
    or not p_input ?& array['schemaVersion','companyId','target','planGeneration','invitedMemberRefs',
      'bannedMemberRefs','witnessedPossibleGrantUserIds','metadataRevision','policyWitness','fence']
    or p_input->>'schemaVersion'<>'3' or p_input->'target' is distinct from p_target
    or p_input->>'companyId' is distinct from p_company::text
    or jsonb_typeof(p_input->'planGeneration')<>'number'
    or jsonb_typeof(p_input->'metadataRevision')<>'number'
    or jsonb_typeof(p_input->'invitedMemberRefs')<>'array'
    or jsonb_typeof(p_input->'bannedMemberRefs')<>'array'
    or jsonb_typeof(p_input->'witnessedPossibleGrantUserIds')<>'array'
    or jsonb_typeof(p_input->'policyWitness')<>'string'
    or coalesce(p_input->>'policyWitness','')!~'^[a-f0-9]{64}$'
    or jsonb_typeof(p_input->'fence')<>'object'
    or (select count(*) from jsonb_object_keys(p_input->'fence'))<>3
    or not (p_input->'fence') ?& array['assignmentEpoch','holderId','leaseToken']
    or jsonb_typeof(p_input#>'{fence,assignmentEpoch}')<>'number'
    or jsonb_typeof(p_input#>'{fence,holderId}')<>'string'
    or coalesce(p_input#>>'{fence,holderId}','')!~'^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or jsonb_typeof(p_input#>'{fence,leaseToken}')<>'string'
    or length(p_input#>>'{fence,leaseToken}') not between 32 and 512
    or coalesce(p_input#>>'{fence,leaseToken}','')!~'^[A-Za-z0-9_-]+$'
    then raise exception 'stale_plan' using errcode='PT409'; end if;
  perform atum_private.company_channel_manager_assert_term(p_controller,p_digest,m.executor,
    (p_input#>>'{fence,holderId}')::uuid,p_input#>>'{fence,leaseToken}',
    (p_input#>>'{fence,assignmentEpoch}')::bigint);
  if (p_input#>>'{fence,assignmentEpoch}')::bigint<>m.assignment_epoch
    then raise exception 'stale_plan' using errcode='PT409'; end if;
  v_plan:=atum.company_room_target_plan_v12(p_controller,p_digest,p_company,p_target,m.assignment_epoch);
  v_before_generation:=(v_plan->>'companyGeneration')::bigint;
  if (p_input->>'planGeneration')::bigint is distinct from (v_plan->>'planGeneration')::bigint
    or (p_input->>'metadataRevision')::bigint is distinct from (v_plan#>>'{metadata,metadataRevision}')::bigint
    then raise exception 'stale_plan' using errcode='PT409'; end if;
  select coalesce(jsonb_agg(to_jsonb(d->>'memberRef') order by d->>'memberRef'),'[]'::jsonb)
    into v_expected from jsonb_array_elements(v_plan->'desiredRecipients') d;
  v_bans:=atum_private.company_room_banned_member_refs(v_plan->'exclusions');
  select coalesce(jsonb_agg(to_jsonb(g->>'userId') order by g->>'userId'),'[]'::jsonb)
    into v_possible from jsonb_array_elements(v_plan->'possibleGrants') g;
  if p_input->'invitedMemberRefs' is distinct from v_expected
    or p_input->'bannedMemberRefs' is distinct from v_bans then raise exception 'target_mismatch' using errcode='PT409'; end if;
  if exists(select 1 from jsonb_array_elements_text(v_possible) x
      where not exists(select 1 from jsonb_array_elements_text(p_input->'witnessedPossibleGrantUserIds') y where y.value=x.value))
    then raise exception 'witness_incomplete' using errcode='PT409'; end if;
  v_remaining:=jsonb_array_length(v_plan->'unresolvedAdmissions');
  if p_target->>'kind'='channel' then
    v_result:=atum.company_channel_room_reconciled_v11(p_controller,p_digest,p_company,
      (p_target->>'channelId')::uuid,jsonb_build_object('schemaVersion',2,'companyId',p_company,
        'channelId',(p_target->>'channelId')::uuid,'planGeneration',(v_plan->>'planGeneration')::bigint,
        'invitedMemberRefs',p_input->'invitedMemberRefs','bannedMemberRefs',p_input->'bannedMemberRefs',
        'witnessedPossibleGrantUserIds',p_input->'witnessedPossibleGrantUserIds',
        'metadataRevision',(p_input->>'metadataRevision')::bigint,'policyWitness',p_input->>'policyWitness',
        'fence',p_input->'fence'));
    update atum_private.company_member_removal_channels x set effect_state=case when r.room is null
        then case when r.create_attempted then 'unknown' else 'none' end else 'bound' end,
      room=r.room,room_generation=case when r.room is null then null else c.generation end,
      banned_at=case when r.room is null then null else clock_timestamp() end,nothing_to_ban_at=null
      from atum_private.company_channel_rooms r join atum_private.company_channels c
        on c.company=r.company and c.id=r.channel,atum_private.company_member_refs mr
      where x.company=p_company and x.channel=(p_target->>'channelId')::uuid
        and r.company=x.company and r.channel=x.channel
        and mr.company=x.company and mr.member=x.member
        and exists(select 1 from jsonb_array_elements_text(p_input->'bannedMemberRefs') b where b.value=mr.member_ref);
  else
    update atum_private.company_conversations set state='active'
      where company=p_company and id=(p_target->>'conversationId')::uuid and state='provisioning';
    update atum_private.company_conversation_rooms cr set
      reconciled_authority_generation=(v_plan->>'companyGeneration')::bigint,
      reconciled_generation=(v_plan->>'targetGeneration')::bigint,reconciled_manager_epoch=m.assignment_epoch,
      reconciled_state=(select case when state='read_only' then 'read_only' else 'active' end
        from atum_private.company_conversations
        where company=p_company and id=(p_target->>'conversationId')::uuid),
      reconciled_members=coalesce((select array_agg((d->>'principal')::uuid order by (d->>'principal')::uuid)
        from jsonb_array_elements(v_plan->'desiredRecipients') d),'{}'::uuid[]),
      reconciled_exclusions=coalesce((select array_agg(cp.member order by cp.member)
        from atum_private.company_conversation_participants cp join atum_private.company_member_refs mr
          on mr.company=cp.company and mr.member=cp.member
        where cp.company=p_company and cp.conversation=(p_target->>'conversationId')::uuid
          and exists(select 1 from jsonb_array_elements_text(p_input->'bannedMemberRefs') b
            where b.value=mr.member_ref)),'{}'::uuid[]),
      policy_witness=p_input->>'policyWitness',updated_at=clock_timestamp()
      where cr.company=p_company and cr.conversation=(p_target->>'conversationId')::uuid;
  end if;
  for v_member in select mr.member from atum_private.company_member_refs mr
      where mr.company=p_company and exists(select 1 from jsonb_array_elements_text(p_input->'bannedMemberRefs') b
        where b.value=mr.member_ref) loop
    if exists(select 1 from atum_private.company_memberships
        where company=p_company and member=v_member and state='revoking') then
      begin
        perform atum.company_member_removal_complete(p_controller,p_digest,p_company,v_member);
      exception when raise_exception then
        if sqlerrm<>'matrix_denied' then raise; end if;
      end;
    end if;
  end loop;
  select generation into v_after_generation from atum_private.company_workspaces where principal=p_company;
  if v_after_generation>v_before_generation then
    update atum_private.company_conversation_rooms
      set reconciled_authority_generation=v_after_generation,updated_at=clock_timestamp()
      where company=p_company and reconciled_authority_generation=v_before_generation;
  end if;
  return jsonb_build_object('schemaVersion',3,'companyId',p_company,'target',p_target,
    'planGeneration',(v_plan->>'planGeneration')::bigint,
    'state',case when v_remaining=0 then 'complete' else 'pending' end,'remainingUnresolved',v_remaining);
end $$;

revoke all on function atum_private.company_conversation_digest(uuid,text,uuid[]),
  atum_private.company_conversation_audience(uuid,uuid,uuid),
  atum_private.company_conversation_membership_changed(),
  atum_private.company_conversation_projection(uuid,uuid,uuid),
  atum_private.company_file_reader_fence_v12(uuid,uuid,text,uuid),
  atum_private.company_file_target_assert_v12(uuid,uuid,jsonb,bigint,bigint,boolean),
  atum_private.company_drive_file_ref_v12(atum_private.company_drive_files_v12),
  atum_private.company_drive_file_assert_v12(uuid,jsonb,bigint,bigint,boolean),
  atum_private.company_drive_file_request_v12(uuid,uuid,text,uuid,jsonb,jsonb),
  atum.company_member_removal_complete_pre_0279(uuid,text,uuid,uuid)
  from public,anon,authenticated,service_role;
revoke all on function atum.company_conversation_read_v15(uuid,text,uuid,uuid),
  atum.company_conversation_command_v15(uuid,text,uuid,uuid,jsonb),
  atum.company_file_audience_v12(uuid,uuid,text,uuid,bigint,bigint),
  atum.company_drive_file_reserve_v12(uuid,jsonb),atum.company_drive_file_publish_v12(uuid,jsonb),
  atum.company_drive_file_status_v12(uuid,jsonb),atum.company_drive_file_download_grant_v12(uuid,jsonb),
  atum.company_drive_file_preview_v12(uuid,jsonb),atum.company_drive_file_preview_settle_v12(uuid,text,text,integer),
  atum.company_drive_file_ingress_check_v12(uuid,uuid),
  atum.company_drive_file_ingress_settle_v12(uuid,uuid,text,jsonb,text,integer,text,text),
  atum.company_drive_file_download_check_v12(uuid,uuid),
  atum.company_room_target_plan_v12(uuid,text,uuid,jsonb,bigint),
  atum.company_room_target_reconciled_v12(uuid,text,uuid,jsonb,jsonb),
  atum.company_member_removal_complete(uuid,text,uuid,uuid)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_conversation_read_v15(uuid,text,uuid,uuid),
  atum.company_conversation_command_v15(uuid,text,uuid,uuid,jsonb),
  atum.company_file_audience_v12(uuid,uuid,text,uuid,bigint,bigint),
  atum.company_drive_file_reserve_v12(uuid,jsonb),atum.company_drive_file_publish_v12(uuid,jsonb),
  atum.company_drive_file_status_v12(uuid,jsonb),atum.company_drive_file_download_grant_v12(uuid,jsonb),
  atum.company_drive_file_preview_v12(uuid,jsonb),
  atum.company_room_target_plan_v12(uuid,text,uuid,jsonb,bigint),
  atum.company_room_target_reconciled_v12(uuid,text,uuid,jsonb,jsonb),
  atum.company_member_removal_complete(uuid,text,uuid,uuid) to service_role;
grant execute on function atum.company_drive_file_ingress_check_v12(uuid,uuid),
  atum.company_drive_file_ingress_settle_v12(uuid,uuid,text,jsonb,text,integer,text,text),
  atum.company_drive_file_download_check_v12(uuid,uuid),
  atum.company_drive_file_preview_settle_v12(uuid,text,text,integer) to atum_drive_ingress;
commit;
