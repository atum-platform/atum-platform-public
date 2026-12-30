-- G8 task files. Extends 0160 identity and 0159 dispatched model authority;
-- no new authentication, answering lease, queue or funding authority.
begin;
create table atum_private.cloud_file_grants (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null references atum.principals(id) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  room text not null, event text not null,
  mode text not null check (mode in ('read','create','replace')),
  resource jsonb not null check (jsonb_typeof(resource)='object'),
  etag text, leaf_name text, size integer not null check(size between 0 and 5242880),
  request_id uuid not null, request_hash text not null,
  invocation uuid references atum.matrix_invocations(fence) on delete restrict,
  created_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz not null default clock_timestamp()+interval '15 minutes',
  consumed_at timestamptz,
  unique(owner,request_id)
);
create index cloud_file_grants_turn on atum_private.cloud_file_grants(owner,agent,room,event);
create table atum_private.cloud_artifacts (
  id uuid primary key, grant_id uuid not null unique references atum_private.cloud_file_grants(id) on delete restrict,
  admission_id uuid not null unique default gen_random_uuid(),
  sha256 text not null check(sha256 ~ '^[a-f0-9]{64}$'), size integer not null check(size between 0 and 5242880),
  state text not null check(state in ('admitted','committed','conflict','unknown')),
  admitted_at timestamptz not null default clock_timestamp(), receipt jsonb
);
alter table atum_private.cloud_file_grants enable row level security;
alter table atum_private.cloud_artifacts enable row level security;
revoke all on atum_private.cloud_file_grants,atum_private.cloud_artifacts from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum.cloud_file_grant_issue(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.drive_mappings; g atum_private.cloud_file_grants; fingerprint text; mode text; keys text[];
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' then raise exception 'matrix_invalid'; end if;
  mode:=p_input->>'mode';
  keys:=array['requestId','agentPrincipal','roomId','eventId','mode','resource','size'];
  if mode='create' then keys:=keys||array['leafName']; else keys:=keys||array['etag']; end if;
  if coalesce(mode,'') not in ('read','create','replace')
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k) is distinct from (select array_agg(k order by k) from unnest(keys) k)
    or coalesce(p_input->>'requestId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or coalesce(p_input->>'agentPrincipal','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or coalesce(p_input->>'roomId','') !~ '^![!-~]{1,254}$' or coalesce(p_input->>'eventId','') !~ '^\$[!-~]{1,254}$'
    or jsonb_typeof(p_input->'size') is distinct from 'number' or coalesce(p_input->>'size','') !~ '^(0|[1-9][0-9]{0,6})$'
    or (p_input->>'size')::integer>5242880 or jsonb_typeof(p_input->'resource') is distinct from 'object'
  then raise exception 'matrix_invalid'; end if;
  if (select array_agg(k order by k) from jsonb_object_keys(p_input->'resource') k) is distinct from array['opaque','space','storage']
    or exists(select 1 from jsonb_each(p_input->'resource') x where jsonb_typeof(x.value)<>'string' or x.value#>>'{}' !~ '^[!-~]{1,255}$')
    or position('$' in p_input->'resource'->>'storage')>0 or position('$' in p_input->'resource'->>'space')>0
    or (mode<>'create' and (jsonb_typeof(p_input->'etag') is distinct from 'string'
      or length(coalesce(p_input->>'etag','')) not between 1 and 512 or coalesce(p_input->>'etag','') !~ '^[!-~]+$'))
    or (mode='create' and (jsonb_typeof(p_input->'leafName') is distinct from 'string'
      or length(p_input->>'leafName') not between 1 and 128 or p_input->>'leafName' in ('.','..')
      or p_input->>'leafName' ~ '[[:cntrl:]/\\]'))
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform 1 from atum.assistants a join atum.principals p on p.id=a.principal and p.state='active'
    join atum.matrix_agents ma on ma.principal=a.principal and ma.app_id is null
    where a.owner_principal=p_owner and a.principal=(p_input->>'agentPrincipal')::uuid and a.status='active' for share of a,p,ma;
  if not found or exists(select 1 from atum_private.cloud_turn_stops where owner=p_owner
    and agent=(p_input->>'agentPrincipal')::uuid and room=p_input->>'roomId' and event=p_input->>'eventId') then raise exception 'matrix_denied'; end if;
  select * into m from atum_private.drive_mappings where principal=p_owner and state='active' for share;
  if not found or m.personal_space_id<>(p_input->'resource'->>'storage')||'$'||(p_input->'resource'->>'space') then raise exception 'matrix_denied'; end if;
  fingerprint:=encode(extensions.digest(p_input::text,'sha256'),'hex');
  select * into g from atum_private.cloud_file_grants where owner=p_owner and request_id=(p_input->>'requestId')::uuid for update;
  if found then
    if g.request_hash<>fingerprint then raise exception 'matrix_conflict'; end if;
    return jsonb_build_object('grantId',g.id,'mode',g.mode,'expiresAt',floor(extract(epoch from g.expires_at)*1000));
  end if;
  if (select count(*) from atum_private.cloud_file_grants where owner=p_owner and agent=(p_input->>'agentPrincipal')::uuid
    and room=p_input->>'roomId' and event=p_input->>'eventId')>=4 then raise exception 'matrix_denied'; end if;
  insert into atum_private.cloud_file_grants(owner,agent,room,event,mode,resource,etag,leaf_name,size,request_id,request_hash)
    values(p_owner,(p_input->>'agentPrincipal')::uuid,p_input->>'roomId',p_input->>'eventId',mode,p_input->'resource',
      p_input->>'etag',p_input->>'leafName',(p_input->>'size')::integer,(p_input->>'requestId')::uuid,fingerprint) returning * into g;
  return jsonb_build_object('grantId',g.id,'mode',g.mode,'expiresAt',floor(extract(epoch from g.expires_at)*1000));
end $$;

-- This transaction also retains a revoked admitted effect as unknown. Returning
-- a denial instead of raising keeps that tombstone committed.
create function atum.cloud_controller_file_operation(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.cloud_file_grants; a atum_private.cloud_artifacts; m atum_private.drive_mappings;
  model atum_private.cloud_model_grants; i atum.matrix_invocations; op text; keys text[]; live jsonb; v_receipt jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' then raise exception 'matrix_invalid'; end if;
  op:=p_input->>'operation'; keys:=array['operation','grantId','invocationId'];
  if op='admit' then keys:=keys||array['artifactId','sha256','size'];
  elsif op='check' then keys:=keys||array['artifactId','admissionId'];
  elsif op='finish' then keys:=keys||array['artifactId','admissionId','state'];
    if p_input->>'state'='committed' then keys:=keys||array['receipt']; end if;
  end if;
  if coalesce(op,'') not in ('read','admit','check','finish')
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k) is distinct from (select array_agg(k order by k) from unnest(keys) k)
    or coalesce(p_input->>'grantId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or coalesce(p_input->>'invocationId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
    or (op<>'read' and coalesce(p_input->>'artifactId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$')
    or (op in ('check','finish') and coalesce(p_input->>'admissionId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$')
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into g from atum_private.cloud_file_grants where id=(p_input->>'grantId')::uuid;
  if not found then return jsonb_build_object('state','revoked'); end if;
  -- The immutable owner is used only to take the existing owner fence first.
  perform atum_private.cloud_owner_serial(g.owner);
  select * into g from atum_private.cloud_file_grants where id=g.id for update;
  select * into model from atum_private.cloud_model_grants where invocation=(p_input->>'invocationId')::uuid
    and executor=p_executor and controller=p_controller and owner=g.owner and agent=g.agent;
  if not found then return jsonb_build_object('state','revoked'); end if;
  select * into i from atum.matrix_invocations where fence=model.invocation;
  if i.room<>g.room or i.event<>g.event or (g.invocation is not null and g.invocation<>i.fence) then return jsonb_build_object('state','revoked'); end if;
  live:=atum.cloud_model_grant_check(model.token_digest,p_controller,p_credential_digest);
  select * into m from atum_private.drive_mappings where principal=g.owner and state='active' for share;
  if live->>'state' is distinct from 'active' or m.principal is null or g.expires_at<=clock_timestamp()
    or i.expires_at<=clock_timestamp() or m.personal_space_id<>(g.resource->>'storage')||'$'||(g.resource->>'space') then
    update atum_private.cloud_artifacts set state='unknown' where grant_id=g.id and state='admitted';
    return jsonb_build_object('state','revoked');
  end if;
  if g.invocation is null then update atum_private.cloud_file_grants set invocation=i.fence where id=g.id; end if;
  if op='read' then
    if g.mode<>'read' then raise exception 'matrix_invalid'; end if;
  elsif op='admit' then
    if g.mode='read' or g.consumed_at is not null then raise exception 'matrix_conflict'; end if;
    if coalesce(p_input->>'sha256','') !~ '^[a-f0-9]{64}$' or jsonb_typeof(p_input->'size') is distinct from 'number'
      or coalesce(p_input->>'size','') !~ '^(0|[1-9][0-9]{0,6})$' or (p_input->>'size')::integer>g.size then raise exception 'matrix_invalid'; end if;
    insert into atum_private.cloud_artifacts(id,grant_id,sha256,size,state) values((p_input->>'artifactId')::uuid,g.id,p_input->>'sha256',(p_input->>'size')::integer,'admitted') returning * into a;
    update atum_private.cloud_file_grants set consumed_at=clock_timestamp() where id=g.id;
  else
    select * into a from atum_private.cloud_artifacts where id=(p_input->>'artifactId')::uuid and grant_id=g.id
      and admission_id=(p_input->>'admissionId')::uuid for update;
    if not found then return jsonb_build_object('state','revoked'); end if;
    if op='finish' then
      if coalesce(p_input->>'state','') not in ('committed','conflict','unknown') then raise exception 'matrix_invalid'; end if;
      if a.state<>'admitted' then return jsonb_build_object('state',a.state,'artifactId',a.id,'receipt',a.receipt); end if;
      if p_input->>'state'='committed' then
        v_receipt:=p_input->'receipt';
        if jsonb_typeof(v_receipt) is distinct from 'object'
          or (select array_agg(k order by k) from jsonb_object_keys(v_receipt) k) is distinct from array['etag','resource','sha256','size']
          or jsonb_typeof(v_receipt->'resource') is distinct from 'object'
          or (select array_agg(k order by k) from jsonb_object_keys(v_receipt->'resource') k) is distinct from array['opaque','space','storage']
          or exists(select 1 from jsonb_each(v_receipt->'resource') x where jsonb_typeof(x.value)<>'string')
          or coalesce(v_receipt->>'sha256','')<>a.sha256 or jsonb_typeof(v_receipt->'sha256') is distinct from 'string'
          or coalesce(v_receipt->>'size','')<>a.size::text or jsonb_typeof(v_receipt->'size') is distinct from 'number'
          or (jsonb_typeof(v_receipt->'etag') is distinct from 'string'
            or length(coalesce(v_receipt->>'etag','')) not between 1 and 512 or coalesce(v_receipt->>'etag','') !~ '^[!-~]+$')
          or coalesce(v_receipt->'resource'->>'opaque','') !~ '^[!-~]{1,255}$'
          or coalesce(v_receipt->'resource'->>'storage','')<>g.resource->>'storage' or coalesce(v_receipt->'resource'->>'space','')<>g.resource->>'space'
          or (g.mode='replace' and (v_receipt->'resource'<>g.resource or v_receipt->>'etag'=g.etag))
        then raise exception 'matrix_invalid'; end if;
      end if;
      update atum_private.cloud_artifacts set state=p_input->>'state',receipt=v_receipt where id=a.id;
      return jsonb_build_object('state',p_input->>'state','artifactId',a.id,'receipt',v_receipt);
    end if;
    if a.state<>'admitted' then return jsonb_build_object('state','revoked'); end if;
  end if;
  return jsonb_build_object('state','active','artifactId',a.id,'admissionId',a.admission_id,
    'authorization',jsonb_strip_nulls(jsonb_build_object('principal',g.owner,'userId',m.opencloud_user_id,'username',m.username,
      'personalSpaceId',m.personal_space_id,'resource',g.resource,'etag',g.etag,'mode',g.mode,
      'leafName',g.leaf_name,'size',case when g.mode='read' then g.size else a.size end))||jsonb_build_object('etag',g.etag));
end $$;

revoke all on function atum.cloud_file_grant_issue(uuid,jsonb),atum.cloud_controller_file_operation(uuid,text,uuid,jsonb) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_file_grant_issue(uuid,jsonb),atum.cloud_controller_file_operation(uuid,text,uuid,jsonb) to service_role;
commit;
