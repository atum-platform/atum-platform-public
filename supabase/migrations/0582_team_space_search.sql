begin;

-- Shell maps a user's search to current company admissions before contacting Matrix.
create function atum.team_space_search_scope(p_actor uuid, p_company uuid) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  return jsonb_build_object(
    'matrixUser',(select hu.matrix_user from atum_private.human_matrix_users hu
      join atum_private.company_workspaces w on w.issuer=hu.issuer
      where w.principal=p_company and hu.principal=p_actor),
    'rooms',coalesce((select jsonb_agg(to_jsonb(t) order by t."roomId") from (
      select r.room "roomId",c.id "targetId",c.display_name "displayName",'channel' "kind",null::jsonb peer
      from atum_private.company_channel_rooms r join atum_private.company_channels c
        on (c.company,c.id)=(r.company,r.channel)
      where r.company=p_company and r.room is not null and atum_private.company_channel_audience(p_actor,p_company,r.channel)
      union all
      select r.room,c.id,null,c.kind,(select jsonb_build_object('matrixUser',hu.matrix_user,'handle',a.handle)
        from atum_private.company_conversation_participants cp
        join atum_private.company_workspaces w on w.principal=cp.company
        left join atum_private.human_matrix_users hu on hu.principal=cp.member and hu.issuer=w.issuer
        left join lateral (select aliases.handle from atum_private.aliases aliases
          where aliases.principal=cp.member and aliases.state='assigned' order by aliases.handle limit 1) a on true
        where c.kind='dm' and (cp.company,cp.conversation)=(r.company,r.conversation) and cp.member<>p_actor limit 1) from atum_private.company_conversation_rooms r
      join atum_private.company_conversations c on (c.company,c.id)=(r.company,r.conversation)
      where r.company=p_company and r.room is not null and atum_private.company_conversation_audience(p_actor,p_company,r.conversation)
    ) t),'[]'::jsonb),
    'members',coalesce((select jsonb_agg(jsonb_build_object('memberRef',r.member_ref,'matrixUser',hu.matrix_user,'handle',a.handle))
      from atum_private.company_member_refs r
      join atum_private.company_workspaces w on w.principal=r.company
      join atum_private.human_matrix_users hu on hu.principal=r.member and hu.issuer=w.issuer
      left join lateral (select aliases.handle from atum_private.aliases aliases
        where aliases.principal=r.member and aliases.state='assigned' order by aliases.handle limit 1) a on true
      where r.company=p_company),'[]'::jsonb)
  );
end $$;

-- Store only the search vector, scoped to the immutable content hash and Drive file.
create table atum_private.team_space_file_search_text (
  company uuid not null,
  file uuid not null,
  version integer not null check (version in (1,2)),
  sha256 text not null check (sha256 ~ '^[0-9a-f]{64}$'),
  document tsvector not null,
  primary key (company,version,file)
);
alter table atum_private.team_space_file_search_text enable row level security;
revoke all on atum_private.team_space_file_search_text from public,anon,authenticated,service_role;
create index team_space_file_document_gin on atum_private.team_space_file_search_text using gin(document);

create index team_space_v1_file_name_trgm on atum_private.company_drive_files
  using gin(lower(name) extensions.gin_trgm_ops) where state='published';
create index team_space_v2_file_name_trgm on atum_private.company_drive_files_v12
  using gin(lower(name) extensions.gin_trgm_ops) where state='ready';

-- Bind writes and cleanup to the existing file/workspace lifecycle.
create function atum_private.team_space_file_document_retention() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if tg_argv[0]='company' then
    if tg_op='DELETE' or new.retired_at is not null then
      delete from atum_private.team_space_file_search_text where company=old.principal;
    end if;
  elsif tg_op='DELETE' or old.sha256 is distinct from new.sha256 or old.etag is distinct from new.etag
      or old.resource is distinct from new.resource or not (new.state=any(string_to_array(tg_argv[1],','))) then
    delete from atum_private.team_space_file_search_text
      where (company,version,file)=(old.company,tg_argv[0]::integer,old.id);
  end if;
  return null;
end $$;
revoke all on function atum_private.team_space_file_document_retention() from public,anon,authenticated,service_role;
create trigger team_space_v1_file_document_retention
  after update of state,sha256,etag,resource or delete on atum_private.company_drive_files
  for each row execute function atum_private.team_space_file_document_retention('1','ready,published');
create trigger team_space_v2_file_document_retention
  after update of state,sha256,etag,resource or delete on atum_private.company_drive_files_v12
  for each row execute function atum_private.team_space_file_document_retention('2','uploaded,ready');
create trigger team_space_file_workspace_retention
  after update of retired_at or delete on atum_private.company_workspaces
  for each row execute function atum_private.team_space_file_document_retention('company');

-- The broker writes only after upload settlement, with the original upload authority.
create function atum.team_space_index_file(p_file uuid,p_version integer,p_credential text,
  p_sha256 text,p_text text) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_company uuid; v_hash text; v_type text;
begin
  if p_text is null or octet_length(p_text)>524288 or p_version is null or p_version not in (1,2) then
    raise exception 'matrix_invalid';
  end if;
  v_company:=case p_version when 1 then (select company from atum_private.company_drive_files where id=p_file)
    else (select company from atum_private.company_drive_files_v12 where id=p_file) end;
  perform 1 from atum_private.company_workspaces where principal=v_company and retired_at is null for share;
  if not found then raise exception 'matrix_denied'; end if;
  if p_version=1 then
    select f.sha256,f.content_type into v_hash,v_type from atum_private.company_drive_files f
    where (f.company,f.id)=(v_company,p_file) and f.state in ('ready','published')
      and exists(select 1 from atum_private.company_drive_file_grants g where g.file=f.id
        and g.actor=f.uploader and g.operation='upload' and g.token_digest=p_credential
        and g.expires_at>clock_timestamp())
    for share;
  else
    select f.sha256,f.content_type into v_hash,v_type from atum_private.company_drive_files_v12 f
    where (f.company,f.id)=(v_company,p_file) and f.upload_session::text=p_credential
      and f.upload_expires_at>clock_timestamp() and f.state in ('uploaded','ready') for share;
  end if;
  if v_hash is null or v_hash is distinct from p_sha256 or
    v_type not in ('text/plain','text/markdown','text/csv','text/tab-separated-values',
      'application/json','application/xml','text/xml') then raise exception 'matrix_denied'; end if;
  if not exists(select 1 from atum_private.team_space_file_search_text
      where (company,version,file,sha256)=(v_company,p_version,p_file,p_sha256)) then
    insert into atum_private.team_space_file_search_text(company,file,version,sha256,document)
      values(v_company,p_file,p_version,p_sha256,to_tsvector('simple',p_text))
      on conflict(company,version,file) do nothing;
  end if;
  return true;
end $$;

-- Unpublished derivatives expire even when there is no later client status call.
-- Pruning locks each index row and rechecks the file state in the same statement.
create function atum.team_space_file_index_prune() returns bigint
language sql security definer set search_path=pg_catalog,pg_temp as $$
  with pruned as (delete from atum_private.team_space_file_search_text d where
    (d.version=1 and exists(select 1 from atum_private.company_drive_files f
      where (f.company,f.id)=(d.company,d.file) and f.state='ready'
        and not exists(select 1 from atum_private.company_drive_file_grants g
          where g.file=f.id and g.operation='upload' and g.expires_at>statement_timestamp()) for share))
    or (d.version=2 and exists(select 1 from atum_private.company_drive_files_v12 f
      where (f.company,f.id)=(d.company,d.file) and f.state='uploaded'
        and f.upload_expires_at<=statement_timestamp() for share))
    returning 1)
  select count(*) from pruned
$$;

create function atum.team_space_file_search(p_actor uuid,p_company uuid,p_query text,p_limit integer,
  p_after uuid default null,p_after_version integer default null) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare terms tsquery; name_pattern text;
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  if p_query is null or length(btrim(p_query)) not between 1 and 256
    or p_limit is null or p_limit not between 1 and 50
    or (p_after is null)<>(p_after_version is null)
    or p_after_version not in (1,2) then raise exception 'matrix_invalid'; end if;
  if not exists(select 1 from atum_private.company_drive_spaces s
      where s.company=p_company and s.state='active' and s.reconciled_generation=s.desired_generation and s.space_id is not null)
    then return '{"items":[],"next":null}'::jsonb; end if;
  terms:=websearch_to_tsquery('simple',p_query);
  name_pattern:='%'||replace(replace(replace(lower(p_query),chr(92),chr(92)||chr(92)),
    '%',chr(92)||'%'),'_',chr(92)||'_')||'%';
  return (with matched as (
      select f.id,1 version from atum_private.company_drive_files f
        where f.company=p_company and f.state='published' and lower(f.name) like name_pattern
      union
      select f.id,2 from atum_private.company_drive_files_v12 f
        where f.company=p_company and f.state='ready' and lower(f.name) like name_pattern
      union
      select d.file,d.version from atum_private.team_space_file_search_text d
        where d.company=p_company and numnode(terms)>0 and querytree(terms)<>'T' and d.document @@ terms
  ), admitted_channels as materialized (
    select c.id, c.visibility='public' and c.state in ('active','archived')
      and atum_private.company_channel_room_projection(c.company,c.id)->>'state'='ready' as legacy
    from atum_private.company_channels c where c.company=p_company
      and atum_private.company_channel_audience(p_actor,p_company,c.id)
  ), admitted_conversations as materialized (
    select c.id from atum_private.company_conversations c where c.company=p_company
      and (atum_private.company_conversation_audience(p_actor,p_company,c.id)
        or (c.converted_at is not null and c.id in (select id from admitted_channels)))
  ), candidates as materialized (
    -- Match text/name with GIN, and compute the audience once per target. Page
    -- only over authorized matches so cursors never expose private file IDs.
    select x.id,x.version from matched x
    left join atum_private.company_drive_files_v12 v2 on x.version=2 and (v2.company,v2.id)=(p_company,x.id)
    left join atum_private.company_drive_files v1 on x.version=1 and (v1.company,v1.id)=(p_company,x.id)
    where (p_after is null or (x.id,x.version)>(p_after,p_after_version))
      and case x.version when 2 then v2.state='ready' and case v2.audience_kind
          when 'channel' then v2.audience_target in (select id from admitted_channels)
          else v2.audience_target in (select id from admitted_conversations) end
        else v1.state='published' and v1.channel in (select id from admitted_channels where legacy) end
    order by x.id,x.version limit p_limit+1
  ), page as (
    select * from candidates order by id,version limit p_limit
  ), projected as (
    select x.id,x.version,case when x.version=2 then jsonb_build_object(
        'file',atum_private.company_drive_file_ref_v12(v2),'viewerAdmissionEpoch',m.admission_epoch,
        'audienceGeneration',v2.audience_generation)
      else jsonb_build_object('file',atum_private.company_drive_file_ref(v1),'roomId',v1.room,'eventId',v1.event)
      end hit
    from page x join atum_private.company_memberships m
      on m.company=p_company and m.member=p_actor and m.state='active'
    left join atum_private.company_drive_files_v12 v2 on x.version=2 and (v2.company,v2.id)=(p_company,x.id)
    left join atum_private.company_drive_files v1 on x.version=1 and (v1.company,v1.id)=(p_company,x.id)
  )
  select jsonb_build_object(
    'items',coalesce((select jsonb_agg(hit order by id,version) from projected),'[]'::jsonb),
    'next',case when (select count(*) from candidates)>p_limit then
      (select jsonb_build_object('id',id,'version',version) from page order by id desc,version desc limit 1) end));
end $$;

revoke all on function atum.team_space_search_scope(uuid,uuid),
  atum.team_space_file_search(uuid,uuid,text,integer,uuid,integer),
  atum.team_space_index_file(uuid,integer,text,text,text),atum.team_space_file_index_prune() from public,anon,authenticated,service_role;
grant execute on function atum.team_space_search_scope(uuid,uuid),
  atum.team_space_file_search(uuid,uuid,text,integer,uuid,integer) to service_role;
grant execute on function atum.team_space_index_file(uuid,integer,text,text,text),
  atum.team_space_file_index_prune() to atum_drive_ingress;

-- Read only published, immutable attachments from reconciled company spaces.
create function atum.team_space_file_index_backfill(p_after uuid,p_after_version integer) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select (to_jsonb(f) - 'company') || jsonb_build_object('spaceId',s.space_id) from (
    select company,id,1 version,resource,etag,byte_size size,sha256,content_type "contentType"
      from atum_private.company_drive_files where state='published'
    union all
    select company,id,2,resource,etag,byte_size,sha256,content_type
      from atum_private.company_drive_files_v12 where state='ready'
  ) f
  join atum_private.company_drive_spaces s on s.company=f.company and s.state='active'
    and s.reconciled_generation=s.desired_generation
    and f.resource->>'storage'=split_part(s.space_id,'$',1)
    and f.resource->>'space' in ('',split_part(s.space_id,'$',2))
  join atum_private.company_workspaces w on w.principal=f.company and w.retired_at is null
  where (p_after is null or (f.id,f.version)>(p_after,p_after_version))
    and f.size<=524288 and f."contentType" in ('text/plain','text/markdown','text/csv','text/tab-separated-values',
      'application/json','application/xml','text/xml')
    and not exists(select 1 from atum_private.team_space_file_search_text d
      where (d.company,d.version,d.file,d.sha256)=(f.company,f.version,f.id,f.sha256))
  order by f.id,f.version limit 1
$$;

create function atum.team_space_file_index_backfill_settle(p_file uuid,p_version integer,p_sha256 text,p_etag text,p_text text)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_company uuid;
begin
  if p_text is null or octet_length(p_text)>524288 then raise exception 'matrix_invalid'; end if;
  select f.company into v_company from (
    select company,id,1 version,resource,etag,byte_size size,sha256,content_type
      from atum_private.company_drive_files where state='published'
    union all
    select company,id,2,resource,etag,byte_size,sha256,content_type
      from atum_private.company_drive_files_v12 where state='ready'
  ) f
  join atum_private.company_drive_spaces s on s.company=f.company and s.state='active'
    and s.reconciled_generation=s.desired_generation
    and f.resource->>'storage'=split_part(s.space_id,'$',1)
    and f.resource->>'space' in ('',split_part(s.space_id,'$',2))
  join atum_private.company_workspaces w on w.principal=f.company and w.retired_at is null
  where (f.id,f.version,f.sha256,f.etag)=(p_file,p_version,p_sha256,p_etag) and f.size<=524288
    and f.content_type in ('text/plain','text/markdown','text/csv','text/tab-separated-values',
      'application/json','application/xml','text/xml');
  if not found then return false; end if;
  perform 1 from atum_private.company_workspaces where principal=v_company and retired_at is null for share;
  if not found then return false; end if;
  if p_version=1 then
    perform 1 from atum_private.company_drive_files
      where (company,id,sha256,etag)=(v_company,p_file,p_sha256,p_etag) and state='published' for share;
  else
    perform 1 from atum_private.company_drive_files_v12
      where (company,id,sha256,etag)=(v_company,p_file,p_sha256,p_etag) and state='ready' for share;
  end if;
  if not found then return false; end if;
  if exists(select 1 from atum_private.team_space_file_search_text
      where (company,version,file,sha256)=(v_company,p_version,p_file,p_sha256)) then return true; end if;
  insert into atum_private.team_space_file_search_text(company,file,version,sha256,document)
    values(v_company,p_file,p_version,p_sha256,to_tsvector('simple',p_text))
    on conflict(company,version,file) do nothing;
  return true;
end $$;

revoke all on function atum.team_space_file_index_backfill(uuid,integer),
  atum.team_space_file_index_backfill_settle(uuid,integer,text,text,text) from public,anon,authenticated,service_role;
grant execute on function atum.team_space_file_index_backfill(uuid,integer),
  atum.team_space_file_index_backfill_settle(uuid,integer,text,text,text) to atum_drive_ingress;

commit;
