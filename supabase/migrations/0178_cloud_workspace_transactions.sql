-- Drive workspace transactions (S1 build plan §3.6; contract spec/workspace-transactions/v1).
-- Reserved for S1 WS-5 at C0; 0179-0182 (WS-1) landed past it and nothing here depends on them.
--
-- A cloud turn publishes files to Atum Drive as a transaction, not a blind write. The owner's
-- workspace grant names one folder of the owner's personal space ("/Agents/<name>"); every use
-- of it is bound, at call time, to the agent's live cloud lease (its token and generation), never
-- to a time window. The Drive broker (services/drive-ingress) does the CS3 work; this file is the
-- authority it consults before every step:
--
--   ws_grant     the controller finds the agent's live grant (no lease needed: a lookup).
--   ws_manifest  opens the task under the current lease term; the broker lists and hydrates.
--   ws_read      one ETag-pinned read inside the task's workspace.
--   ws_stage     records one staged artifact (sha256, size) the broker writes if_not_exist under
--                <ws>/.atum/artifacts/<task>/; at most 16, 32 MiB each, 64 MiB in all.
--   ws_commit    admits the task's one commit: every placement names an artifact staged for this
--                task with the same sha256, and no path is excluded. A task commits once; an
--                identical repeat of a finished commit returns what was recorded (never a retry).
--   ws_place     the broker's write-side steps: `activate` (the grant's folder now exists),
--                `guard` (before each write: the lease is still the admitting term), `finish`
--                (records the outcome, also after the lease ended: what happened is recorded),
--                `record` (admits, once, the controller's transaction manifest the broker then
--                writes if_not_exist to <ws>/.atum/tasks/<task>.json: it must state the recorded
--                result, input manifest and output states).
--
-- Workspace denials after input validation are returned as {"state":"denied","reason":...} so a
-- tombstone written before them stays committed and the broker can answer the contract's ws.error
-- reasons; an invalid input or a stale controller credential raises as every controller resource
-- does. The owner creates a grant with POST /api/matrix/v1/cloud/workspaces
-- (atum.cloud_workspace_grant_request, idempotent): the grant starts `pending` and the broker's
-- first manifest creates the folder and activates it. The controller's `files` resource reaches
-- all of this through atum.cloud_controller_file_operation, which now dispatches ws_* operations
-- here and every other operation to 0161's body, moved unchanged to
-- atum_private.cloud_task_file_operation.
-- Rollback: supabase/rollbacks/0178_cloud_workspace_transactions.down.sql.
begin;

create table atum_private.cloud_workspace_grants (
  grant_id uuid primary key default gen_random_uuid(),
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  label text not null check (label ~ '^/[!-~ ]+$' and length(label)<=255),
  workspace_resource jsonb check (workspace_resource is null or (jsonb_typeof(workspace_resource)='object'
    and workspace_resource ?& array['opaque','space','storage'])),
  state text not null check (state in ('pending','active','revoked')),
  created_at timestamptz not null default clock_timestamp(),
  activated_at timestamptz,
  revoked_at timestamptz,
  check (state<>'active' or (workspace_resource is not null and activated_at is not null)),
  check (state<>'pending' or workspace_resource is null),
  check ((state='revoked')=(revoked_at is not null)),
  check (owner_principal<>agent_principal)
);
-- One live grant per agent, and no two live grants of one owner share a folder.
create unique index cloud_workspace_grants_live on atum_private.cloud_workspace_grants(owner_principal,agent_principal) where state in ('pending','active');
create unique index cloud_workspace_grants_folder on atum_private.cloud_workspace_grants(owner_principal,lower(label)) where state in ('pending','active');

-- The index of transaction manifests: one row per task, bound to the lease term that opened it.
create table atum_private.cloud_workspace_tasks (
  task_id uuid primary key,
  grant_id uuid not null references atum_private.cloud_workspace_grants(grant_id) on delete restrict,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  executor uuid not null,
  invocation_id uuid,
  lease_generation bigint not null check (lease_generation >= 1),
  lease_token_hash text not null check (lease_token_hash ~ '^[A-Za-z0-9_-]{43}$'),
  workspace_resource jsonb,
  state text not null check (state in ('open','staged','abandoned','checking','committed','committed_with_siblings','stale_inputs','unknown')),
  input_manifest_hash text check (input_manifest_hash ~ '^[a-f0-9]{64}$'),
  commit_admission uuid unique,
  commit_request_hash text check (commit_request_hash ~ '^[a-f0-9]{64}$'),
  placements jsonb,
  result jsonb,
  record_sha256 text check (record_sha256 ~ '^[a-f0-9]{64}$'),
  opened_at timestamptz not null default clock_timestamp(),
  checking_at timestamptz,
  finished_at timestamptz,
  check ((state in ('checking','committed','committed_with_siblings','stale_inputs','unknown'))
    =(commit_admission is not null and commit_request_hash is not null and input_manifest_hash is not null and placements is not null)),
  check ((state in ('committed','committed_with_siblings','stale_inputs','unknown'))=(result is not null and finished_at is not null)),
  check (record_sha256 is null or result is not null)
);
create index cloud_workspace_tasks_agent on atum_private.cloud_workspace_tasks(agent_principal,opened_at);
create table atum_private.cloud_workspace_artifacts (
  task_id uuid not null references atum_private.cloud_workspace_tasks(task_id) on delete restrict,
  artifact_id uuid not null,
  sha256 text not null check (sha256 ~ '^[a-f0-9]{64}$'),
  size bigint not null check (size between 0 and 33554432),
  staged_at timestamptz not null default clock_timestamp(),
  primary key (task_id,artifact_id)
);

alter table atum_private.cloud_workspace_grants enable row level security;
alter table atum_private.cloud_workspace_tasks enable row level security;
alter table atum_private.cloud_workspace_artifacts enable row level security;
revoke all on atum_private.cloud_workspace_grants,atum_private.cloud_workspace_tasks,atum_private.cloud_workspace_artifacts
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- ── Helpers ───────────────────────────────────────────────────────────────────────────
-- An agent's folder name: its display name folded to printable ASCII ("Trợ lý" → "Tro ly"),
-- path characters replaced, no leading dot (a hidden folder would never sync), at most 64.
create function atum_private.cloud_workspace_folder(p_name text,p_agent uuid) returns text
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select coalesce(nullif(btrim(left(btrim(regexp_replace(regexp_replace(regexp_replace(regexp_replace(
      normalize(translate(coalesce(p_name,''),'đĐ','dD'),NFD),
      '[^ -~]','','g'),'[/\\:*?"<>|]+','-','g'),'\s+',' ','g'),'^[. ]+','')),64)),''),
    'Agent '||left(p_agent::text,8))
$$;
-- A workspace-relative path: no leading slash, no empty, "." or ".." segment, no backslash or
-- control character, at most 1024 bytes and 16 levels.
create function atum_private.cloud_workspace_path_valid(p jsonb) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select jsonb_typeof(p)='string' and octet_length(p#>>'{}') between 1 and 1024
    and p#>>'{}' !~ '[[:cntrl:]\\]' and p#>>'{}' !~ '^/' and p#>>'{}' !~ '/$'
    and not exists(select 1 from unnest(string_to_array(p#>>'{}','/')) s where s in ('','.','..'))
    and array_length(string_to_array(p#>>'{}','/'),1)<=16
$$;
-- The engine's exclusion list (spec/workspace-transactions/v1 `exclusions`): .hermes/, .atum/,
-- .git/, credential folders, caches and virtualenvs at any depth; .env*, keys, databases and
-- their WAL/journal files, engine journals and system droppings by name. Never hydrated, never
-- written. Case-insensitive, as the Mac's file system is.
create function atum_private.cloud_workspace_excluded(p_path text) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from unnest(string_to_array(lower(p_path),'/')) s where s in ('.hermes','.atum','.git','.ssh','.gnupg','.aws','.kube',
      '.docker','node_modules','__pycache__','.venv','venv','.tox','.cache','.pytest_cache','.mypy_cache','.trash','.trashes','.fseventsd',
      '.spotlight-v100','.temporaryitems','.documentrevisions-v100'))
    or lower(regexp_replace(p_path,'^.*/','')) ~ ('^\.env|^\.(netrc|npmrc|pypirc|git-credentials)$|^id_(rsa|dsa|ecdsa|ed25519)'
      ||'|\.(pem|key|p12|pfx|jks|keystore|kdbx)$|\.(db|sqlite|sqlite3)$|\.(db|sqlite|sqlite3)-|-(wal|shm|journal)$'
      ||'|^\.ds_store$|^\._|^~\$|^\.~lock\.|\.(part|filepart|crdownload|sock|socket)$|~$|^\..*\.sw[a-p]$'
      ||'|^\.atum-drive|^\._?sync_.*\.db|^\.csync_journal\.db|^\.owncloudsync\.log|^\.sync-exclude\.lst$')
$$;
-- A CS3 resource {storage,space,opaque} inside the given personal space.
create function atum_private.cloud_workspace_resource_valid(p jsonb,p_space text) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select jsonb_typeof(p)='object' and (select array_agg(k order by k) from jsonb_object_keys(p) k)=array['opaque','space','storage']
    and not exists(select 1 from jsonb_each(p) x where jsonb_typeof(x.value)<>'string' or x.value#>>'{}' !~ '^[!-~]{1,255}$')
    and position('$' in p->>'storage')=0 and position('$' in p->>'space')=0
    and p_space is not null and (p->>'storage')||'$'||(p->>'space')=p_space
$$;
create function atum_private.cloud_workspace_etag_valid(p jsonb) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select jsonb_typeof(p)='string' and p#>>'{}' ~ '^[!-~]+$' and length(p#>>'{}')<=512
$$;
create function atum_private.cloud_workspace_grant_json(g atum_private.cloud_workspace_grants) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('grantId',g.grant_id,'agentPrincipal',g.agent_principal,'label',g.label,
    'createdAt',floor(extract(epoch from g.created_at)*1000)::bigint)
$$;
create function atum_private.cloud_workspace_denied(p_reason text) returns jsonb
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('state','denied','reason',p_reason)
$$;

-- ── POST /api/matrix/v1/cloud/workspaces (the owner) ─────────────────────────────────
-- Create-or-get: the agent's live grant when one exists, else a pending grant whose folder the
-- broker creates on the agent's first manifest. Owner-facing refusals raise as cloud routes do.
create function atum.cloud_workspace_grant_request(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_agent uuid; v_name text; v_folder text; v_label text; n integer:=1; g atum_private.cloud_workspace_grants;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array['agentPrincipal']) or not atum_private.json_uuid(p_input->'agentPrincipal')
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_agent:=(p_input->>'agentPrincipal')::uuid;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select a.display_name into v_name from atum.assistants a join atum.principals p on p.id=a.principal and p.state='active'
    join atum.matrix_agents ma on ma.principal=a.principal and ma.owner=p_owner and ma.app_id is null
    where a.owner_principal=p_owner and a.principal=v_agent and a.status='active' for share of a,p,ma;
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  if not exists(select 1 from atum_private.drive_mappings m where m.principal=p_owner and m.state='active' and m.personal_space_id is not null)
    then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into g from atum_private.cloud_workspace_grants where owner_principal=p_owner and agent_principal=v_agent and state in ('pending','active');
  if found then return atum_private.cloud_workspace_grant_json(g); end if;
  v_folder:=atum_private.cloud_workspace_folder(v_name,v_agent);
  v_label:='/Agents/'||v_folder;
  while exists(select 1 from atum_private.cloud_workspace_grants where owner_principal=p_owner and lower(label)=lower(v_label) and state in ('pending','active')) loop
    n:=n+1;
    if n>99 then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
    v_label:='/Agents/'||v_folder||' '||n;
  end loop;
  insert into atum_private.cloud_workspace_grants(owner_principal,agent_principal,label,state) values(p_owner,v_agent,v_label,'pending') returning * into g;
  return atum_private.cloud_workspace_grant_json(g);
end $$;

-- The owner withdraws an agent's workspace. Its tasks are refused from the next step on; a commit
-- already placing files still records what it did. (No route yet: an operational control.)
create function atum.cloud_workspace_grant_revoke(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare g atum_private.cloud_workspace_grants;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,array['grantId']) or not atum_private.json_uuid(p_input->'grantId')
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  update atum_private.cloud_workspace_grants set state='revoked',revoked_at=clock_timestamp()
    where grant_id=(p_input->>'grantId')::uuid and owner_principal=p_owner and state in ('pending','active') returning * into g;
  if not found then
    select * into g from atum_private.cloud_workspace_grants where grant_id=(p_input->>'grantId')::uuid and owner_principal=p_owner;
    if not found then raise exception 'matrix_not_found'; end if;
  end if;
  return atum_private.cloud_workspace_grant_json(g)||jsonb_build_object('state',g.state);
end $$;

-- ── The controller's ws_* operations (dispatched from cloud_controller_file_operation) ──
create function atum_private.cloud_workspace_operation(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare op text:=p_input->>'operation'; step text:=p_input->>'step'; e atum_private.cloud_enrollments; l atum_private.matrix_executor_leases;
  g atum_private.cloud_workspace_grants; t atum_private.cloud_workspace_tasks; m atum_private.drive_mappings; v_gen bigint; v_hash text;
  v_now timestamptz:=clock_timestamp(); v_live boolean; v_ok boolean; v_count integer; v_total bigint; v_paths text[]; v_artifacts jsonb;
  v_request text; x jsonb; v_auth jsonb; v_task uuid:=nullif(p_input->>'taskId','')::uuid; v_result jsonb;
begin
  -- 1. The exact shape of each operation (spec/workspace-transactions/v1 messages; ws_grant and
  --    the ws_place steps are this provider's own).
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or op is null
    or p_input->>'executorId' is distinct from p_executor::text then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_ok:=case op
    when 'ws_grant' then atum_private.json_keys_exact(p_input,array['executorId','operation'])
    when 'ws_abandon' then atum_private.json_keys_exact(p_input,array['executorId','operation','leaseToken','grantId','taskId'])
    when 'ws_manifest' then atum_private.json_keys_exact(p_input,array['executorId','operation','leaseToken','grantId','taskId'])
    when 'ws_read' then atum_private.json_keys_exact(p_input,array['executorId','operation','leaseToken','grantId','taskId','resource','etag'])
      and atum_private.cloud_workspace_resource_valid(p_input->'resource',(p_input->'resource'->>'storage')||'$'||(p_input->'resource'->>'space'))
      and atum_private.cloud_workspace_etag_valid(p_input->'etag')
    when 'ws_stage' then atum_private.json_keys_exact(p_input,array['executorId','operation','leaseToken','grantId','taskId','artifactId','sha256','size'])
      and atum_private.json_uuid(p_input->'artifactId') and atum_private.json_text(p_input->'sha256','^[a-f0-9]{64}$',64)
      and atum_private.json_int(p_input->'size',0,33554432) is not null
    when 'ws_commit' then atum_private.json_keys_exact(p_input,array['executorId','operation','leaseToken','grantId','taskId','inputManifestHash',
        'dependencies','placements'])
      and atum_private.json_text(p_input->'inputManifestHash','^[a-f0-9]{64}$',64)
      and jsonb_typeof(p_input->'dependencies')='array' and jsonb_array_length(p_input->'dependencies')<=5000
      and jsonb_typeof(p_input->'placements')='array' and jsonb_array_length(p_input->'placements')<=16
      and not exists(select 1 from jsonb_array_elements(p_input->'dependencies') d where not (
        atum_private.json_keys_exact(d,array['resource','path','etag']) and atum_private.cloud_workspace_path_valid(d->'path')
        and atum_private.cloud_workspace_etag_valid(d->'etag') and jsonb_typeof(d->'resource')='object'))
      and not exists(select 1 from jsonb_array_elements(p_input->'placements') x2 where not (
        atum_private.json_keys_exact(x2,array['path','mode','baseEtag','artifactId','sha256']) and atum_private.cloud_workspace_path_valid(x2->'path')
        and x2->>'mode' in ('create','replace') and atum_private.json_uuid(x2->'artifactId')
        and atum_private.json_text(x2->'sha256','^[a-f0-9]{64}$',64)
        and (jsonb_typeof(x2->'baseEtag')='null' or atum_private.cloud_workspace_etag_valid(x2->'baseEtag'))
        and (x2->>'mode'='replace' or jsonb_typeof(x2->'baseEtag')='null')))
    when 'ws_place' then case step
      when 'activate' then atum_private.json_keys_exact(p_input,array['executorId','operation','leaseToken','grantId','taskId','step','resource'],array['previous'])
        and jsonb_typeof(p_input->'resource')='object' and (not p_input ? 'previous' or jsonb_typeof(p_input->'previous')='object')
      when 'guard' then atum_private.json_keys_exact(p_input,array['executorId','operation','leaseToken','grantId','taskId','step','admissionId'])
        and atum_private.json_uuid(p_input->'admissionId')
      when 'finish' then atum_private.json_keys_exact(p_input,array['executorId','operation','leaseToken','grantId','taskId','step','admissionId','result'])
        and atum_private.json_uuid(p_input->'admissionId') and jsonb_typeof(p_input->'result')='object'
      when 'record' then atum_private.json_keys_exact(p_input,array['executorId','operation','leaseToken','grantId','taskId','step','recordSha256','summary'])
        and atum_private.json_text(p_input->'recordSha256','^[a-f0-9]{64}$',64)
        and atum_private.json_keys_exact(p_input->'summary',array['result','inputManifestHash','outputs'])
        and jsonb_typeof(p_input->'summary'->'outputs')='array' and jsonb_array_length(p_input->'summary'->'outputs')<=16
        and not exists(select 1 from jsonb_array_elements(p_input->'summary'->'outputs') o where not (
          atum_private.json_keys_exact(o,array['path','state']) and jsonb_typeof(o->'path')='string' and jsonb_typeof(o->'state')='string'))
      else false end
    else false end
    and (op='ws_grant' or (atum_private.json_uuid(p_input->'leaseToken') and atum_private.json_uuid(p_input->'grantId') and atum_private.json_uuid(p_input->'taskId')));
  if v_ok is not true then raise exception 'matrix_invalid' using detail='invalid'; end if;

  -- 2. The controller, then the owner serial before any row lock, then the trusted enrollment.
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller))
    then return atum_private.cloud_workspace_denied('not_eligible'); end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for share;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' or e.agent is null then return atum_private.cloud_workspace_denied('not_eligible'); end if;
  if not exists(select 1 from atum.assistants a join atum.principals p on p.id=a.principal and p.state='active'
      join atum.matrix_agents ma on ma.principal=a.principal and ma.owner=e.owner and ma.app_id is null
      where a.owner_principal=e.owner and a.principal=e.agent and a.status='active')
    then return atum_private.cloud_workspace_denied('not_eligible'); end if;

  -- 3. A lookup needs no lease.
  if op='ws_grant' then
    select * into g from atum_private.cloud_workspace_grants where owner_principal=e.owner and agent_principal=e.agent and state in ('pending','active');
    if not found then return jsonb_build_object('state','none'); end if;
    return atum_private.cloud_workspace_grant_json(g)||jsonb_build_object('state',g.state)
      ||case when g.state='active' then jsonb_build_object('resource',g.workspace_resource) else '{}'::jsonb end;
  end if;

  -- 4. The live lease term (a finish records what happened even after the term ended).
  select * into l from atum_private.matrix_executor_leases where agent=e.agent for share;
  select lg.generation into v_gen from atum_private.cloud_lease_generations lg where lg.agent=e.agent;
  v_hash:=atum_private.lease_token_hash(p_input->>'leaseToken');
  v_live:=l.executor is not distinct from e.executor and l.token::text is not distinct from p_input->>'leaseToken' and l.expires_at>v_now and v_gen is not null;
  if not v_live and not (op='ws_place' and step='finish') then return atum_private.cloud_workspace_denied('stale_term'); end if;

  -- 5. The grant (the agent's own), and the owner's Drive.
  select * into g from atum_private.cloud_workspace_grants where grant_id=(p_input->>'grantId')::uuid
    and owner_principal=e.owner and agent_principal=e.agent for update;
  if not found then return atum_private.cloud_workspace_denied('not_found'); end if;
  -- Provider recovery operation: the current writer can close an old term's task before
  -- any placement was admitted. It touches no Drive bytes and can run after grant revocation.
  -- Checking/terminal tasks keep their existing record; unknown effects never become retryable.
  if op='ws_abandon' then
    select * into t from atum_private.cloud_workspace_tasks where task_id=v_task and grant_id=g.grant_id
      and owner_principal=e.owner and agent_principal=e.agent for update;
    if not found then return atum_private.cloud_workspace_denied('not_found'); end if;
    if t.state='abandoned' then return jsonb_build_object('state','abandoned'); end if;
    if t.state not in ('open','staged') then return atum_private.cloud_workspace_denied('conflict'); end if;
    if t.lease_generation=v_gen and t.lease_token_hash=v_hash then return atum_private.cloud_workspace_denied('conflict'); end if;
    update atum_private.cloud_workspace_tasks set state='abandoned',finished_at=v_now where task_id=t.task_id;
    return jsonb_build_object('state','abandoned');
  end if;
  if g.state='revoked' and not (op='ws_place' and step='finish') then return atum_private.cloud_workspace_denied('grant_revoked'); end if;
  select * into m from atum_private.drive_mappings where principal=e.owner and state='active' and personal_space_id is not null for share;
  if not found and not (op='ws_place' and step='finish') then return atum_private.cloud_workspace_denied('not_eligible'); end if;
  if g.state='active' and not atum_private.cloud_workspace_resource_valid(g.workspace_resource,m.personal_space_id)
    and not (op='ws_place' and step='finish') then return atum_private.cloud_workspace_denied('not_eligible'); end if;

  -- 6. The task: opened by ws_manifest under this term; every later step is the same term's.
  select * into t from atum_private.cloud_workspace_tasks where task_id=v_task for update;
  if op='ws_manifest' then
    if not found then
      insert into atum_private.cloud_workspace_tasks(task_id,grant_id,owner_principal,agent_principal,executor,invocation_id,lease_generation,
          lease_token_hash,workspace_resource,state)
        values(v_task,g.grant_id,e.owner,e.agent,e.executor,
          (select i.fence from atum.matrix_invocations i where i.fence=v_task and i.agent=e.agent and i.owner=e.owner),
          v_gen,v_hash,g.workspace_resource,'open')
        returning * into t;
    elsif t.grant_id<>g.grant_id or t.agent_principal<>e.agent or t.lease_generation<>v_gen or t.lease_token_hash<>v_hash then
      return atum_private.cloud_workspace_denied('stale_term');
    elsif t.state<>'open' then return atum_private.cloud_workspace_denied('conflict');
    end if;
  else
    if not found or t.grant_id<>g.grant_id or t.agent_principal<>e.agent then return atum_private.cloud_workspace_denied('not_found'); end if;
    if t.lease_token_hash<>v_hash or (v_live and t.lease_generation<>v_gen) then return atum_private.cloud_workspace_denied('stale_term'); end if;
  end if;

  v_auth:=jsonb_build_object('principal',e.owner,'agent',e.agent,'userId',m.opencloud_user_id,'username',m.username,
    'personalSpaceId',m.personal_space_id,'grantId',g.grant_id,'workspace',jsonb_build_object('resource',g.workspace_resource,'label',g.label),
    'taskId',t.task_id,'leaseGeneration',t.lease_generation,'invocationId',t.invocation_id);

  if op='ws_manifest' then
    return jsonb_build_object('state','active','authorization',v_auth);
  end if;

  if op='ws_read' then
    if t.state not in ('open','staged') then return atum_private.cloud_workspace_denied('conflict'); end if;
    if g.state<>'active' then return atum_private.cloud_workspace_denied('not_eligible'); end if;
    if not atum_private.cloud_workspace_resource_valid(p_input->'resource',m.personal_space_id) then return atum_private.cloud_workspace_denied('not_found'); end if;
    return jsonb_build_object('state','active','authorization',v_auth,'read',jsonb_build_object('resource',p_input->'resource','etag',p_input->'etag'));
  end if;

  if op='ws_stage' then
    if t.state not in ('open','staged') then return atum_private.cloud_workspace_denied('conflict'); end if;
    if g.state<>'active' or t.workspace_resource is distinct from g.workspace_resource then return atum_private.cloud_workspace_denied('not_eligible'); end if;
    select to_jsonb(a) into x from atum_private.cloud_workspace_artifacts a where a.task_id=t.task_id and a.artifact_id=(p_input->>'artifactId')::uuid;
    if x is not null then
      if x->>'sha256'<>p_input->>'sha256' or (x->>'size')::bigint<>(p_input->>'size')::bigint then return atum_private.cloud_workspace_denied('conflict'); end if;
    else
      select count(*),coalesce(sum(size),0) into v_count,v_total from atum_private.cloud_workspace_artifacts where task_id=t.task_id;
      if v_count>=16 then return atum_private.cloud_workspace_denied('too_many'); end if;
      if v_total+(p_input->>'size')::bigint>67108864 then return atum_private.cloud_workspace_denied('too_large'); end if;
      insert into atum_private.cloud_workspace_artifacts(task_id,artifact_id,sha256,size)
        values(t.task_id,(p_input->>'artifactId')::uuid,p_input->>'sha256',(p_input->>'size')::bigint);
      if t.state='open' then update atum_private.cloud_workspace_tasks set state='staged' where task_id=t.task_id; end if;
    end if;
    return jsonb_build_object('state','active','authorization',v_auth,'artifactId',p_input->>'artifactId',
      'artifact',jsonb_build_object('sha256',p_input->>'sha256','size',(p_input->>'size')::bigint));
  end if;

  if op='ws_commit' then
    v_request:=encode(extensions.digest(p_input::text,'sha256'),'hex');
    if t.state in ('committed','committed_with_siblings','stale_inputs','unknown') then
      -- A finished commit is never run again: the identical request learns what it did.
      if t.commit_request_hash=v_request then return jsonb_build_object('state','terminal','result',t.result); end if;
      return atum_private.cloud_workspace_denied('conflict');
    end if;
    if t.state='checking' then return atum_private.cloud_workspace_denied('conflict'); end if;
    if g.state<>'active' or t.workspace_resource is distinct from g.workspace_resource then return atum_private.cloud_workspace_denied('not_eligible'); end if;
    if exists(select 1 from jsonb_array_elements(p_input->'dependencies') d where d->'resource' is distinct from g.workspace_resource)
      then return atum_private.cloud_workspace_denied('invalid'); end if;
    select array_agg(x2->>'path') into v_paths from jsonb_array_elements(p_input->'placements') x2;
    if coalesce(array_length(v_paths,1),0)<>(select count(distinct lower(p)) from unnest(coalesce(v_paths,'{}')) p)
      then return atum_private.cloud_workspace_denied('invalid'); end if;
    if exists(select 1 from unnest(coalesce(v_paths,'{}')) p where atum_private.cloud_workspace_excluded(p))
      then return atum_private.cloud_workspace_denied('excluded_name'); end if;
    -- Every placement is an artifact staged for this task, byte for byte.
    if exists(select 1 from jsonb_array_elements(p_input->'placements') x2 where not exists(select 1 from atum_private.cloud_workspace_artifacts a
        where a.task_id=t.task_id and a.artifact_id=(x2->>'artifactId')::uuid and a.sha256=x2->>'sha256'))
      or (select count(distinct x2->>'artifactId') from jsonb_array_elements(p_input->'placements') x2)<>jsonb_array_length(p_input->'placements')
      then return atum_private.cloud_workspace_denied('not_found'); end if;
    select coalesce(jsonb_agg(jsonb_build_object('artifactId',a.artifact_id,'sha256',a.sha256,'size',a.size) order by a.artifact_id),'[]'::jsonb),
        coalesce(sum(a.size),0) into v_artifacts,v_total
      from atum_private.cloud_workspace_artifacts a where a.task_id=t.task_id
        and a.artifact_id in (select (x2->>'artifactId')::uuid from jsonb_array_elements(p_input->'placements') x2);
    if v_total>67108864 then return atum_private.cloud_workspace_denied('too_large'); end if;
    update atum_private.cloud_workspace_tasks set state='checking',commit_admission=gen_random_uuid(),commit_request_hash=v_request,
        input_manifest_hash=p_input->>'inputManifestHash',placements=p_input->'placements',checking_at=v_now
      where task_id=t.task_id returning * into t;
    return jsonb_build_object('state','active','authorization',v_auth,'admissionId',t.commit_admission,'artifacts',v_artifacts);
  end if;

  -- ws_place
  if step='activate' then
    if t.state<>'open' then return atum_private.cloud_workspace_denied('conflict'); end if;
    if not atum_private.cloud_workspace_resource_valid(p_input->'resource',m.personal_space_id) then return atum_private.cloud_workspace_denied('invalid'); end if;
    if g.state='pending' then
      update atum_private.cloud_workspace_grants set state='active',workspace_resource=p_input->'resource',activated_at=v_now
        where grant_id=g.grant_id returning * into g;
    elsif g.workspace_resource is distinct from p_input->'resource' then
      -- The broker found the folder gone and made it again at the grant's label.
      if not p_input ? 'previous' or p_input->'previous' is distinct from g.workspace_resource then return atum_private.cloud_workspace_denied('conflict'); end if;
      update atum_private.cloud_workspace_grants set workspace_resource=p_input->'resource',activated_at=v_now where grant_id=g.grant_id returning * into g;
    end if;
    update atum_private.cloud_workspace_tasks set workspace_resource=g.workspace_resource where task_id=t.task_id;
    return jsonb_build_object('state','active','authorization',v_auth||jsonb_build_object('workspace',jsonb_build_object('resource',g.workspace_resource,'label',g.label)));
  end if;
  if step='guard' then
    if t.state<>'checking' or t.commit_admission<>(p_input->>'admissionId')::uuid then return atum_private.cloud_workspace_denied('conflict'); end if;
    return jsonb_build_object('state','active','authorization',v_auth,'admissionId',t.commit_admission);
  end if;
  if step='finish' then
    if t.commit_admission is distinct from (p_input->>'admissionId')::uuid then return atum_private.cloud_workspace_denied('conflict'); end if;
    v_result:=p_input->'result';
    if not (atum_private.json_keys_exact(v_result,array['result','dependencyCheck','outputs'])
        and v_result->>'result' in ('committed','committed_with_siblings','stale_inputs','unknown')
        and atum_private.json_keys_exact(v_result->'dependencyCheck',array['at','changed'])
        and atum_private.json_int(v_result->'dependencyCheck'->'at',0,9007199254740991) is not null
        and jsonb_typeof(v_result->'dependencyCheck'->'changed')='array' and jsonb_array_length(v_result->'dependencyCheck'->'changed')<=5000
        and not exists(select 1 from jsonb_array_elements(v_result->'dependencyCheck'->'changed') c where not (
          atum_private.json_keys_exact(c,array['path','expected','actual']) and atum_private.cloud_workspace_path_valid(c->'path')
          and atum_private.cloud_workspace_etag_valid(c->'expected') and atum_private.cloud_workspace_etag_valid(c->'actual')))
        and jsonb_typeof(v_result->'outputs')='array'
        and not exists(select 1 from jsonb_array_elements(v_result->'outputs') o where not (
          atum_private.json_keys_exact(o,array['path','state','placed','siblingPath'])
          and o->>'state' in ('placed','sibling','unknown','not_attempted')
          and (jsonb_typeof(o->'placed')='null' or (atum_private.json_keys_exact(o->'placed',array['resource','etag'])
            and atum_private.cloud_workspace_etag_valid(o->'placed'->'etag') and jsonb_typeof(o->'placed'->'resource')='object'))
          and (jsonb_typeof(o->'siblingPath')='null' or atum_private.cloud_workspace_path_valid(o->'siblingPath'))))
        -- The outputs are exactly the admitted placements.
        and (select coalesce(array_agg(o->>'path' order by o->>'path'),'{}') from jsonb_array_elements(v_result->'outputs') o)
          =(select coalesce(array_agg(x2->>'path' order by x2->>'path'),'{}') from jsonb_array_elements(t.placements) x2))
      then raise exception 'matrix_invalid' using detail='invalid'; end if;
    if t.state='checking' then
      update atum_private.cloud_workspace_tasks set state=v_result->>'result',result=v_result,finished_at=v_now where task_id=t.task_id;
      return jsonb_build_object('state','recorded');
    end if;
    if t.result=v_result then return jsonb_build_object('state','recorded'); end if;
    return atum_private.cloud_workspace_denied('conflict');
  end if;
  if step='record' then
    -- The controller's transaction manifest must say what DA recorded: its result, its input
    -- manifest and each output's state. Only then may the broker write it, once.
    if t.result is null or p_input->'summary'->>'result' is distinct from t.result->>'result'
      or p_input->'summary'->>'inputManifestHash' is distinct from t.input_manifest_hash
      or (select coalesce(array_agg((o->>'path')||'|'||(o->>'state') order by o->>'path'),'{}') from jsonb_array_elements(p_input->'summary'->'outputs') o)
        is distinct from (select coalesce(array_agg((o->>'path')||'|'||(o->>'state') order by o->>'path'),'{}') from jsonb_array_elements(t.result->'outputs') o)
      then return atum_private.cloud_workspace_denied('conflict'); end if;
    if t.record_sha256 is not null and t.record_sha256<>p_input->>'recordSha256' then return atum_private.cloud_workspace_denied('conflict'); end if;
    if t.record_sha256 is null then update atum_private.cloud_workspace_tasks set record_sha256=p_input->>'recordSha256' where task_id=t.task_id; end if;
    return jsonb_build_object('state','active','authorization',v_auth);
  end if;
  raise exception 'matrix_invalid' using detail='invalid';
end $$;

-- ── The files resource: ws_* here, everything else to 0161's body, unchanged ─────────
alter function atum.cloud_controller_file_operation(uuid,text,uuid,jsonb) rename to cloud_task_file_operation;
alter function atum.cloud_task_file_operation(uuid,text,uuid,jsonb) set schema atum_private;
revoke all on function atum_private.cloud_task_file_operation(uuid,text,uuid,jsonb) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create function atum.cloud_controller_file_operation(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if jsonb_typeof(p_input)='object' and p_input->>'operation' like 'ws\_%' then
    return atum_private.cloud_workspace_operation(p_controller,p_credential_digest,p_executor,p_input);
  end if;
  return atum_private.cloud_task_file_operation(p_controller,p_credential_digest,p_executor,p_input);
end $$;

revoke all on function atum.cloud_controller_file_operation(uuid,text,uuid,jsonb),atum.cloud_workspace_grant_request(uuid,jsonb),
  atum.cloud_workspace_grant_revoke(uuid,jsonb) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_file_operation(uuid,text,uuid,jsonb),atum.cloud_workspace_grant_request(uuid,jsonb),
  atum.cloud_workspace_grant_revoke(uuid,jsonb) to service_role;
revoke all on function atum_private.cloud_workspace_operation(uuid,text,uuid,jsonb),atum_private.cloud_workspace_grant_json(atum_private.cloud_workspace_grants),
  atum_private.cloud_workspace_folder(text,uuid),atum_private.cloud_workspace_path_valid(jsonb),atum_private.cloud_workspace_excluded(text),
  atum_private.cloud_workspace_resource_valid(jsonb,text),atum_private.cloud_workspace_etag_valid(jsonb),atum_private.cloud_workspace_denied(text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
commit;
