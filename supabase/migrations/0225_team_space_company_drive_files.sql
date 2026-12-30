-- Team Space T2b: company-owned OpenCloud Space and immutable file references.
-- Matrix carries metadata only. All tables are private; service routes derive the
-- MAS actor, and the narrow Drive ingress role rechecks current authority before I/O.
begin;

create function atum_private.company_drive_resource_valid(p_resource jsonb) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select p_resource is null or jsonb_typeof(p_resource)='object'
    and (select count(*) from jsonb_object_keys(p_resource))=3
    and p_resource ?& array['storage','space','opaque']
    and not exists(select 1 from jsonb_each(p_resource) x
      where jsonb_typeof(x.value)<>'string' or length(x.value#>>'{}') not between 1 and 255
        or x.value#>>'{}' !~ '^[!-~]+$')
$$;

create table atum_private.company_drive_spaces (
  company uuid primary key references atum_private.company_workspaces(principal),
  state text not null default 'provisioning'
    check (state in ('provisioning','active','reconciling','attention')),
  desired_generation bigint not null default 1 check (desired_generation > 0),
  reconciled_generation bigint not null default 0 check (reconciled_generation >= 0),
  space_id text unique check (space_id is null or length(space_id) between 1 and 512 and space_id ~ '^[!-~]+$'),
  root_resource jsonb,
  quota_bytes bigint check (quota_bytes is null or quota_bytes between 1048576 and 17592186044416),
  reconciled_members uuid[] not null default '{}',
  last_error_code text check (last_error_code is null or last_error_code ~ '^[a-z0-9_]{1,128}$'),
  updated_at timestamptz not null default clock_timestamp(),
  check ((space_id is null)=(root_resource is null)),
  check ((space_id is null)=(quota_bytes is null)),
  check (atum_private.company_drive_resource_valid(root_resource)),
  check (state in ('provisioning','attention') or space_id is not null),
  check (reconciled_generation <= desired_generation)
);

create table atum_private.company_drive_space_outbox (
  id uuid primary key default gen_random_uuid(),
  company uuid not null references atum_private.company_drive_spaces(company),
  generation bigint not null check (generation > 0),
  action text not null check (action in ('provision','reconcile')),
  attempts integer not null default 0 check (attempts >= 0),
  next_attempt_at timestamptz not null default clock_timestamp(),
  lease_token uuid,
  lease_expires_at timestamptz,
  completed_at timestamptz,
  blocked_reason text check (blocked_reason is null or blocked_reason ~ '^[a-z0-9_]{1,128}$'),
  last_error_code text check (last_error_code is null or last_error_code ~ '^[a-z0-9_]{1,128}$'),
  created_at timestamptz not null default clock_timestamp(),
  unique(company,generation),
  check ((lease_token is null)=(lease_expires_at is null))
);
create index company_drive_space_outbox_pending_idx on atum_private.company_drive_space_outbox
  (next_attempt_at,company,generation) where completed_at is null and blocked_reason is null;

create table atum_private.company_drive_files (
  id uuid primary key default gen_random_uuid(),
  company uuid not null,
  channel uuid not null,
  uploader uuid not null references atum.principals(id),
  request_id uuid not null,
  request_hash text not null check (request_hash ~ '^[a-f0-9]{64}$'),
  revision integer not null default 1 check (revision=1),
  name text not null check (length(name) between 1 and 255 and btrim(name)<>'' and name !~ '[[:cntrl:]]'),
  content_type text not null check (length(content_type) between 3 and 128
    and content_type ~ '^[A-Za-z0-9!#$&^_.+-]{1,64}/[A-Za-z0-9!#$&^_.+-]{1,63}$'),
  byte_size integer not null check (byte_size between 0 and 20971520),
  sha256 text not null check (sha256 ~ '^[a-f0-9]{64}$'),
  state text not null default 'reserved'
    check (state in ('reserved','writing','unknown','ready','published','cancelled')),
  resource jsonb,
  etag text check (etag is null or length(etag) between 1 and 512 and etag ~ '^[!-~]+$'),
  room text check (room is null or room ~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'),
  event text check (event is null or length(event) between 2 and 512 and event ~ '^\$[!-~]+$'),
  matrix_transaction text check (matrix_transaction is null or matrix_transaction ~ '^atum-cf-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'),
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  published_at timestamptz,
  unique(uploader,request_id),
  unique(company,channel,id),
  foreign key(company,channel) references atum_private.company_channels(company,id),
  check ((resource is null)=(etag is null)),
  check (atum_private.company_drive_resource_valid(resource)),
  check ((state in ('ready','published'))=(resource is not null)),
  check ((state='published')=(published_at is not null)),
  check ((room is null)=(event is null)),
  check ((room is null)=(matrix_transaction is null)),
  check ((state='published')=(room is not null))
);
create index company_drive_files_channel_idx on atum_private.company_drive_files(company,channel,created_at,id);

create table atum_private.company_drive_file_grants (
  id uuid primary key default gen_random_uuid(),
  file uuid not null references atum_private.company_drive_files(id),
  actor uuid not null references atum.principals(id),
  operation text not null check (operation in ('upload','download')),
  token_digest text not null unique check (token_digest ~ '^[a-f0-9]{64}$'),
  created_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz not null default clock_timestamp()+interval '120 seconds'
);
create index company_drive_file_grants_live_idx
  on atum_private.company_drive_file_grants(file,actor,operation,expires_at);

alter table atum_private.company_drive_spaces enable row level security;
alter table atum_private.company_drive_space_outbox enable row level security;
alter table atum_private.company_drive_files enable row level security;
alter table atum_private.company_drive_file_grants enable row level security;
revoke all on atum_private.company_drive_spaces,atum_private.company_drive_space_outbox,
  atum_private.company_drive_files,atum_private.company_drive_file_grants
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.company_drive_authority(
  p_actor uuid,p_company uuid,p_channel uuid,p_write boolean
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare projection jsonb; channel_state text;
begin
  perform atum_private.company_role(p_actor,p_company);
  projection:=atum_private.company_channel_projection(p_actor,p_company,p_channel);
  channel_state:=projection#>>'{channel,state}';
  if projection#>>'{room,state}'<>'ready' or projection#>>'{room,roomId}' is null
    or channel_state not in ('active','archived') or p_write and channel_state<>'active' then
    raise exception 'matrix_denied';
  end if;
  return jsonb_build_object(
    'companyId',p_company,'channelId',p_channel,'roomId',projection#>>'{room,roomId}',
    'authorityGeneration',(projection#>>'{channel,authorityGeneration}')::bigint,
    'channelGeneration',(projection#>>'{channel,channelGeneration}')::bigint,
    'channelState',channel_state
  );
end $$;

create function atum_private.company_drive_space_enqueue(p_company uuid) returns atum_private.company_drive_spaces
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.company_drive_spaces;
begin
  perform 1 from atum_private.company_workspaces where principal=p_company for update;
  if not found then raise exception 'matrix_denied'; end if;
  insert into atum_private.company_drive_spaces(company) values(p_company)
    on conflict (company) do nothing;
  select * into s from atum_private.company_drive_spaces where company=p_company for update;
  insert into atum_private.company_drive_space_outbox(company,generation,action)
    values(s.company,s.desired_generation,case when s.space_id is null then 'provision' else 'reconcile' end)
    on conflict (company,generation) do nothing;
  return s;
end $$;

create function atum_private.company_drive_membership_changed() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare company_id uuid; next_generation bigint; has_space boolean;
begin
  if tg_op='UPDATE' and old.state is not distinct from new.state
    and old.role is not distinct from new.role then return new; end if;
  company_id:=case when tg_op='DELETE' then old.company else new.company end;
  select exists(select 1 from atum_private.company_drive_spaces where company=company_id) into has_space;
  if has_space then
    update atum_private.company_drive_spaces set desired_generation=desired_generation+1,
      state=case when space_id is null then 'provisioning' else 'reconciling' end,
      last_error_code=null,updated_at=clock_timestamp()
      where company=company_id returning desired_generation into next_generation;
    insert into atum_private.company_drive_space_outbox(company,generation,action)
      select company_id,next_generation,case when space_id is null then 'provision' else 'reconcile' end
      from atum_private.company_drive_spaces where company=company_id
      on conflict (company,generation) do nothing;
  end if;
  if tg_op='DELETE' then return old; end if;
  return new;
end $$;
create trigger company_drive_membership_changed
after insert or update of state,role or delete on atum_private.company_memberships
for each row execute function atum_private.company_drive_membership_changed();

create function atum_private.company_drive_mapping_changed() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare company_id uuid; next_generation bigint;
begin
  if tg_op='UPDATE' and old.state is not distinct from new.state
    and old.opencloud_user_id is not distinct from new.opencloud_user_id then return new; end if;
  for company_id in
    select m.company from atum_private.company_memberships m
    join atum_private.company_drive_spaces s on s.company=m.company
    where m.member=new.principal and m.state='active'
    order by m.company
  loop
    update atum_private.company_drive_spaces set desired_generation=desired_generation+1,
      state=case when space_id is null then 'provisioning' else 'reconciling' end,
      last_error_code=null,updated_at=clock_timestamp()
      where company=company_id returning desired_generation into next_generation;
    insert into atum_private.company_drive_space_outbox(company,generation,action)
      select company_id,next_generation,case when space_id is null then 'provision' else 'reconcile' end
      from atum_private.company_drive_spaces where company=company_id
      on conflict (company,generation) do nothing;
  end loop;
  return new;
end $$;
create trigger company_drive_mapping_changed
after insert or update of state,opencloud_user_id on atum_private.drive_mappings
for each row execute function atum_private.company_drive_mapping_changed();

create function atum_private.company_drive_member_projection(p_company uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'principal',q.principal,'opencloudUserId',q.opencloud_user_id
  ) order by q.principal),'[]'::jsonb)
  from (
    select m.member principal,d.opencloud_user_id
    from atum_private.company_memberships m
    join atum.principals p on p.id=m.member and p.kind='human' and p.state='active'
    join atum_private.drive_mappings d on d.principal=m.member and d.state='active'
    where m.company=p_company and m.state='active'
      and d.opencloud_user_id is not null
    order by m.member
    limit 101
  ) q
$$;

create function atum.company_drive_space_claim() returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.company_drive_space_outbox; s atum_private.company_drive_spaces;
  w atum_private.company_workspaces; members jsonb;
begin
  select o.* into e from atum_private.company_drive_space_outbox o
    join atum_private.company_drive_spaces x on x.company=o.company and x.desired_generation=o.generation
    where o.completed_at is null and o.blocked_reason is null and o.next_attempt_at<=clock_timestamp()
      and (o.lease_expires_at is null or o.lease_expires_at<=clock_timestamp())
      and not exists(select 1 from atum_private.company_drive_space_outbox live
        where live.company=o.company and live.id<>o.id and live.completed_at is null
          and live.lease_expires_at>clock_timestamp())
    order by o.created_at,o.id for update of o skip locked limit 1;
  if not found then return null; end if;
  select * into w from atum_private.company_workspaces where principal=e.company for share;
  perform 1 from atum.principals where id=e.company and kind='organization' and state='active' for share;
  if not found then
    update atum_private.company_drive_space_outbox set blocked_reason='company_inactive',
      last_error_code='company_inactive' where id=e.id;
    update atum_private.company_drive_spaces set state='attention',last_error_code='company_inactive',
      updated_at=clock_timestamp() where company=e.company;
    return null;
  end if;
  update atum_private.company_drive_space_outbox set lease_token=gen_random_uuid(),
      lease_expires_at=clock_timestamp()+interval '180 seconds',attempts=attempts+1
    where id=e.id returning * into e;
  select * into s from atum_private.company_drive_spaces where company=e.company;
  members:=atum_private.company_drive_member_projection(e.company);
  if jsonb_array_length(members)>100 then raise exception 'matrix_limit' using errcode='PT429'; end if;
  return jsonb_strip_nulls(jsonb_build_object(
    'schemaVersion',1,'id',e.id,'leaseToken',e.lease_token,'action',e.action,
    'companyId',e.company,'companyGeneration',w.generation,'spaceGeneration',e.generation,
    'displayName',w.display_name,'spaceAlias','project/atum-company-'||e.company::text,
    'spaceId',s.space_id,'rootResource',s.root_resource,'quotaBytes',s.quota_bytes,
    'members',members
  ));
end $$;

create function atum.company_drive_space_guard(p_id uuid,p_lease_token uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.company_drive_space_outbox; s atum_private.company_drive_spaces;
  w atum_private.company_workspaces; members jsonb;
begin
  select * into e from atum_private.company_drive_space_outbox
    where id=p_id and lease_token=p_lease_token and completed_at is null and blocked_reason is null
      and lease_expires_at>clock_timestamp()+interval '15 seconds';
  if not found then return null; end if;
  select * into s from atum_private.company_drive_spaces
    where company=e.company and desired_generation=e.generation for share;
  if not found then return null; end if;
  select * into w from atum_private.company_workspaces where principal=e.company for share;
  perform 1 from atum.principals where id=e.company and kind='organization' and state='active' for share;
  if not found then return null; end if;
  members:=atum_private.company_drive_member_projection(e.company);
  return jsonb_strip_nulls(jsonb_build_object(
    'companyId',e.company,'companyGeneration',w.generation,'spaceGeneration',e.generation,
    'spaceId',s.space_id,'rootResource',s.root_resource,'quotaBytes',s.quota_bytes,
    'members',members
  ));
end $$;

create function atum.company_drive_space_settle(
  p_id uuid,p_lease_token uuid,p_result text,p_error_code text default null,
  p_space_id text default null,p_root_resource jsonb default null,p_quota_bytes bigint default null,
  p_member_principals uuid[] default null
) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.company_drive_space_outbox; s atum_private.company_drive_spaces;
  expected_members uuid[];
begin
  if coalesce(p_result,'') not in ('complete','retry','blocked') or p_id is null or p_lease_token is null
    or p_error_code is not null and p_error_code !~ '^[a-z0-9_]{1,128}$' then raise exception 'matrix_invalid'; end if;
  select * into e from atum_private.company_drive_space_outbox where id=p_id for update;
  if not found or e.lease_token is distinct from p_lease_token
    or e.lease_expires_at<=clock_timestamp() then return false; end if;
  select * into s from atum_private.company_drive_spaces where company=e.company for update;
  if p_result='complete' then
    if s.desired_generation<>e.generation then return false; end if;
    select coalesce(array_agg((x->>'principal')::uuid order by (x->>'principal')::uuid),'{}'::uuid[])
      into expected_members from jsonb_array_elements(atum_private.company_drive_member_projection(e.company)) x;
    if p_member_principals is null or p_member_principals<>expected_members then raise exception 'matrix_conflict'; end if;
    if e.action='provision' then
      if p_space_id is null or length(p_space_id) not between 1 and 512 or p_space_id !~ '^[!-~]+$'
        or p_root_resource is null or not atum_private.company_drive_resource_valid(p_root_resource)
        or p_quota_bytes is null or p_quota_bytes not between 1048576 and 17592186044416 then raise exception 'matrix_invalid'; end if;
      if s.space_id is not null and (s.space_id<>p_space_id or s.root_resource<>p_root_resource) then
        raise exception 'matrix_conflict';
      end if;
      update atum_private.company_drive_spaces set space_id=p_space_id,root_resource=p_root_resource,
        quota_bytes=p_quota_bytes,state='active',reconciled_generation=e.generation,
        reconciled_members=expected_members,last_error_code=null,updated_at=clock_timestamp()
        where company=e.company;
    else
      if s.space_id is null or p_space_id is distinct from s.space_id
        or p_root_resource is distinct from s.root_resource or p_quota_bytes is distinct from s.quota_bytes then
        raise exception 'matrix_conflict';
      end if;
      update atum_private.company_drive_spaces set state='active',reconciled_generation=e.generation,
        reconciled_members=expected_members,last_error_code=null,updated_at=clock_timestamp()
        where company=e.company;
    end if;
    update atum_private.company_drive_space_outbox set completed_at=clock_timestamp(),
      lease_token=null,lease_expires_at=null,last_error_code=null where id=e.id;
  elsif p_result='blocked' then
    update atum_private.company_drive_space_outbox set blocked_reason=coalesce(p_error_code,'provider_effect_unknown'),
      last_error_code=coalesce(p_error_code,'provider_effect_unknown'),lease_token=null,lease_expires_at=null where id=e.id;
    update atum_private.company_drive_spaces set state='attention',
      last_error_code=coalesce(p_error_code,'provider_effect_unknown'),updated_at=clock_timestamp() where company=e.company;
  else
    update atum_private.company_drive_space_outbox set next_attempt_at=clock_timestamp()+least(
      interval '1 hour',interval '5 seconds'*power(2,least(attempts,9))),
      last_error_code=coalesce(p_error_code,'provider_unavailable'),lease_token=null,lease_expires_at=null where id=e.id;
    update atum_private.company_drive_spaces set last_error_code=coalesce(p_error_code,'provider_unavailable'),
      updated_at=clock_timestamp() where company=e.company;
  end if;
  return true;
end $$;

create function atum_private.company_drive_file_ref(f atum_private.company_drive_files) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp immutable as $$
  select jsonb_build_object(
    'v',1,'company_id',f.company,'channel_id',f.channel,'file_id',f.id,'revision',f.revision,
    'name',f.name,'content_type',f.content_type,'size',f.byte_size,'sha256',f.sha256
  )
$$;

create function atum_private.company_drive_issue_file_grant(
  p_file uuid,p_actor uuid,p_operation text,p_token_digest text
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.company_drive_file_grants;
begin
  if coalesce(p_operation,'') not in ('upload','download')
    or coalesce(p_token_digest,'') !~ '^[a-f0-9]{64}$' then raise exception 'matrix_invalid'; end if;
  if (select count(*) from atum_private.company_drive_file_grants
    where file=p_file and actor=p_actor and expires_at>clock_timestamp())>=20 then
    raise exception 'matrix_limit' using errcode='PT429';
  end if;
  insert into atum_private.company_drive_file_grants(file,actor,operation,token_digest)
    values(p_file,p_actor,p_operation,p_token_digest) returning * into g;
  return jsonb_build_object('expiresAtMs',floor(extract(epoch from g.expires_at)*1000));
end $$;

create function atum.company_drive_file_reserve(
  p_actor uuid,p_company uuid,p_channel uuid,p_input jsonb,p_token_digest text
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.company_drive_spaces; f atum_private.company_drive_files;
  prior atum_private.company_drive_files; fingerprint text; grant_value jsonb;
begin
  perform atum_private.company_drive_authority(p_actor,p_company,p_channel,true);
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>4096
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['contentType','name','requestId','sha256','size']
    or coalesce(p_input->>'requestId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or jsonb_typeof(p_input->'name')<>'string' or length(p_input->>'name') not between 1 and 255
    or btrim(p_input->>'name')='' or p_input->>'name' ~ '[[:cntrl:]]'
    or coalesce(p_input->>'contentType','') !~ '^[A-Za-z0-9!#$&^_.+-]{1,64}/[A-Za-z0-9!#$&^_.+-]{1,63}$'
    or jsonb_typeof(p_input->'size')<>'number' or coalesce(p_input->>'size','') !~ '^(0|[1-9][0-9]{0,8})$'
    or (p_input->>'size')::integer>20971520 or coalesce(p_input->>'sha256','') !~ '^[a-f0-9]{64}$'
    or coalesce(p_token_digest,'') !~ '^[a-f0-9]{64}$' then raise exception 'matrix_invalid'; end if;
  s:=atum_private.company_drive_space_enqueue(p_company);
  if s.state<>'active' or s.space_id is null or s.reconciled_generation<>s.desired_generation then
    return jsonb_build_object('schemaVersion',1,'state','space_preparing');
  end if;
  fingerprint:=encode(extensions.digest(p_input::text,'sha256'),'hex');
  perform pg_advisory_xact_lock(hashtextextended('company-drive-file:'||p_actor::text,224));
  select * into prior from atum_private.company_drive_files
    where uploader=p_actor and request_id=(p_input->>'requestId')::uuid for update;
  if found then
    if prior.company<>p_company or prior.channel<>p_channel or prior.request_hash<>fingerprint
      then raise exception 'matrix_conflict' using errcode='PT409'; end if;
    f:=prior;
  else
    if (select count(*) from atum_private.company_drive_files where company=p_company)>=100000 then
      raise exception 'matrix_limit' using errcode='PT429'; end if;
    insert into atum_private.company_drive_files(
      company,channel,uploader,request_id,request_hash,name,content_type,byte_size,sha256
    ) values(p_company,p_channel,p_actor,(p_input->>'requestId')::uuid,fingerprint,
      p_input->>'name',p_input->>'contentType',(p_input->>'size')::integer,p_input->>'sha256')
      returning * into f;
  end if;
  if f.state in ('ready','published') then
    return jsonb_strip_nulls(jsonb_build_object('schemaVersion',1,'state',f.state,'requestId',f.request_id,
      'file',atum_private.company_drive_file_ref(f),'resource',f.resource,'etag',f.etag,
      'roomId',f.room,'eventId',f.event,'matrixTransactionId',f.matrix_transaction));
  end if;
  if f.state='cancelled' then raise exception 'matrix_conflict' using errcode='PT409'; end if;
  grant_value:=atum_private.company_drive_issue_file_grant(f.id,p_actor,'upload',p_token_digest);
  return jsonb_build_object('schemaVersion',1,'state','reserved','requestId',f.request_id,
    'file',atum_private.company_drive_file_ref(f),'uploadGrant',grant_value);
end $$;

create function atum.company_drive_file_status(
  p_actor uuid,p_company uuid,p_channel uuid,p_request uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare f atum_private.company_drive_files;
begin
  perform atum_private.company_drive_authority(p_actor,p_company,p_channel,false);
  select * into f from atum_private.company_drive_files
    where company=p_company and channel=p_channel and uploader=p_actor and request_id=p_request;
  if not found then raise exception 'matrix_not_found'; end if;
  return jsonb_strip_nulls(jsonb_build_object(
    'schemaVersion',1,'state',f.state,'requestId',f.request_id,
    'file',atum_private.company_drive_file_ref(f),'resource',f.resource,'etag',f.etag,
    'roomId',f.room,'eventId',f.event,'matrixTransactionId',f.matrix_transaction
  ));
end $$;

create function atum.company_drive_file_publish(
  p_actor uuid,p_company uuid,p_channel uuid,p_file uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare f atum_private.company_drive_files; authority jsonb; expected_transaction text;
begin
  authority:=atum_private.company_drive_authority(p_actor,p_company,p_channel,true);
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['eventId','fileId','matrixTransactionId','requestId','revision','roomId']
    or coalesce(p_input->>'requestId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or coalesce(p_input->>'fileId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or p_input->>'revision'<>'1' or coalesce(p_input->>'roomId','') !~ '^![!-9;-~]{1,255}:[!-~]{1,255}$'
    or length(coalesce(p_input->>'eventId','')) not between 2 and 512
    or coalesce(p_input->>'eventId','') !~ '^\$[!-~]+$'
    or coalesce(p_input->>'matrixTransactionId','') !~ '^atum-cf-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
    then raise exception 'matrix_invalid'; end if;
  expected_transaction:='atum-cf-'||(p_input->>'requestId');
  if p_input->>'fileId'<>p_file::text or p_input->>'matrixTransactionId'<>expected_transaction
    or p_input->>'roomId'<>authority->>'roomId' then raise exception 'matrix_denied'; end if;
  select * into f from atum_private.company_drive_files
    where id=p_file and company=p_company and channel=p_channel and uploader=p_actor for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if f.request_id<>(p_input->>'requestId')::uuid then raise exception 'matrix_conflict' using errcode='PT409'; end if;
  if f.state='published' then
    if (f.room,f.event,f.matrix_transaction) is distinct from
      (p_input->>'roomId',p_input->>'eventId',p_input->>'matrixTransactionId') then
      raise exception 'matrix_conflict' using errcode='PT409'; end if;
  elsif f.state='ready' then
    update atum_private.company_drive_files set state='published',room=p_input->>'roomId',
      event=p_input->>'eventId',matrix_transaction=p_input->>'matrixTransactionId',
      published_at=clock_timestamp(),updated_at=clock_timestamp() where id=f.id returning * into f;
  else raise exception 'matrix_conflict' using errcode='PT409',detail='upload_incomplete'; end if;
  return jsonb_build_object('schemaVersion',1,'state','published',
    'file',atum_private.company_drive_file_ref(f),'roomId',f.room,'eventId',f.event,
    'matrixTransactionId',f.matrix_transaction);
end $$;

create function atum.company_drive_file_download_grant(
  p_actor uuid,p_company uuid,p_channel uuid,p_file uuid,p_revision integer,p_token_digest text
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare f atum_private.company_drive_files; grant_value jsonb;
begin
  perform atum_private.company_drive_authority(p_actor,p_company,p_channel,false);
  if p_revision is distinct from 1 or coalesce(p_token_digest,'') !~ '^[a-f0-9]{64}$' then raise exception 'matrix_invalid'; end if;
  select * into f from atum_private.company_drive_files
    where id=p_file and company=p_company and channel=p_channel and revision=p_revision and state='published';
  if not found then raise exception 'matrix_not_found'; end if;
  grant_value:=atum_private.company_drive_issue_file_grant(f.id,p_actor,'download',p_token_digest);
  return jsonb_build_object('schemaVersion',1,'state','ready',
    'file',atum_private.company_drive_file_ref(f),'downloadGrant',grant_value);
end $$;

create function atum.company_drive_file_ingress_check(
  p_token_digest text,p_file uuid,p_operation text
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.company_drive_file_grants; f atum_private.company_drive_files;
  s atum_private.company_drive_spaces; authority jsonb;
begin
  if coalesce(p_token_digest,'') !~ '^[a-f0-9]{64}$'
    or coalesce(p_operation,'') not in ('upload','download') then raise exception 'matrix_invalid'; end if;
  select * into g from atum_private.company_drive_file_grants
    where token_digest=p_token_digest and file=p_file and operation=p_operation
      and expires_at>clock_timestamp() for update;
  if not found then raise exception 'matrix_denied'; end if;
  select * into f from atum_private.company_drive_files where id=p_file for update;
  authority:=atum_private.company_drive_authority(g.actor,f.company,f.channel,p_operation='upload');
  select * into s from atum_private.company_drive_spaces where company=f.company and state='active'
    and reconciled_generation=desired_generation for share;
  if not found or s.space_id is null then raise exception 'matrix_unavailable' using errcode='PT503'; end if;
  if p_operation='upload' then
    if g.actor<>f.uploader or f.state not in ('reserved','writing','unknown') then raise exception 'matrix_denied'; end if;
    if f.state<>'writing' then update atum_private.company_drive_files
      set state='writing',updated_at=clock_timestamp() where id=f.id returning * into f; end if;
  elsif f.state<>'published' then raise exception 'matrix_denied'; end if;
  return jsonb_build_object(
    'schemaVersion',1,'operation',p_operation,'fileId',f.id,'revision',f.revision,
    'companyId',f.company,'channelId',f.channel,'roomId',authority->>'roomId',
    'spaceId',s.space_id,'rootResource',s.root_resource,
    'targetPath','Attachments/'||f.channel::text||'/'||f.id::text,
    'name',f.name,'contentType',f.content_type,'size',f.byte_size,'sha256',f.sha256,
    'resource',f.resource,'etag',f.etag
  );
end $$;

create function atum.company_drive_file_ingress_settle(
  p_token_digest text,p_file uuid,p_result text,p_resource jsonb default null,
  p_etag text default null,p_observed_size integer default null,
  p_observed_content_type text default null,p_observed_sha256 text default null
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.company_drive_file_grants; f atum_private.company_drive_files;
begin
  if coalesce(p_token_digest,'') !~ '^[a-f0-9]{64}$'
    or coalesce(p_result,'') not in ('ready','unknown') then raise exception 'matrix_invalid'; end if;
  select * into g from atum_private.company_drive_file_grants
    where token_digest=p_token_digest and file=p_file and operation='upload' for update;
  if not found then raise exception 'matrix_denied'; end if;
  select * into f from atum_private.company_drive_files where id=p_file for update;
  if not found then raise exception 'matrix_denied'; end if;
  perform atum_private.company_drive_authority(g.actor,f.company,f.channel,true);
  if p_result='ready' and (p_resource is null or not atum_private.company_drive_resource_valid(p_resource)
    or p_etag is null or length(p_etag) not between 1 and 512 or p_etag !~ '^[!-~]+$'
    or p_observed_size is distinct from f.byte_size
    or p_observed_content_type is distinct from f.content_type
    or p_observed_sha256 is distinct from f.sha256) then raise exception 'matrix_invalid'; end if;
  if f.state in ('ready','published') then
    if p_result='ready' and (f.resource is distinct from p_resource or f.etag is distinct from p_etag)
      then raise exception 'matrix_conflict' using errcode='PT409'; end if;
    return jsonb_build_object('schemaVersion',1,'state',f.state,'requestId',f.request_id,
      'file',atum_private.company_drive_file_ref(f),'resource',f.resource,'etag',f.etag);
  end if;
  if f.state not in ('writing','unknown','reserved') then raise exception 'matrix_denied'; end if;
  if p_result='unknown' then
    update atum_private.company_drive_files set state='unknown',updated_at=clock_timestamp()
      where id=f.id returning * into f;
    return jsonb_build_object('schemaVersion',1,'state','unknown','requestId',f.request_id,
      'file',atum_private.company_drive_file_ref(f));
  end if;
  update atum_private.company_drive_files set state='ready',resource=p_resource,etag=p_etag,
    updated_at=clock_timestamp() where id=f.id returning * into f;
  return jsonb_build_object('schemaVersion',1,'state','ready','requestId',f.request_id,
    'file',atum_private.company_drive_file_ref(f),'resource',f.resource,'etag',f.etag);
end $$;

revoke all on function atum_private.company_drive_resource_valid(jsonb),
  atum_private.company_drive_authority(uuid,uuid,uuid,boolean),
  atum_private.company_drive_space_enqueue(uuid),atum_private.company_drive_membership_changed(),
  atum_private.company_drive_mapping_changed(),
  atum_private.company_drive_member_projection(uuid),atum_private.company_drive_file_ref(atum_private.company_drive_files),
  atum_private.company_drive_issue_file_grant(uuid,uuid,text,text),
  atum.company_drive_space_claim(),atum.company_drive_space_guard(uuid,uuid),
  atum.company_drive_space_settle(uuid,uuid,text,text,text,jsonb,bigint,uuid[]),
  atum.company_drive_file_reserve(uuid,uuid,uuid,jsonb,text),
  atum.company_drive_file_status(uuid,uuid,uuid,uuid),
  atum.company_drive_file_publish(uuid,uuid,uuid,uuid,jsonb),
  atum.company_drive_file_download_grant(uuid,uuid,uuid,uuid,integer,text),
  atum.company_drive_file_ingress_check(text,uuid,text),
  atum.company_drive_file_ingress_settle(text,uuid,text,jsonb,text,integer,text,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

grant execute on function atum.company_drive_space_claim(),
  atum.company_drive_space_guard(uuid,uuid),
  atum.company_drive_space_settle(uuid,uuid,text,text,text,jsonb,bigint,uuid[]),
  atum.company_drive_file_reserve(uuid,uuid,uuid,jsonb,text),
  atum.company_drive_file_status(uuid,uuid,uuid,uuid),
  atum.company_drive_file_publish(uuid,uuid,uuid,uuid,jsonb),
  atum.company_drive_file_download_grant(uuid,uuid,uuid,uuid,integer,text)
  to service_role;
grant execute on function atum.company_drive_file_ingress_check(text,uuid,text),
  atum.company_drive_file_ingress_settle(text,uuid,text,jsonb,text,integer,text,text)
  to service_role;

commit;
