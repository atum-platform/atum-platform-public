-- Resume only identical admitted workspace intent, after fencing the previous attempt.
alter table atum_private.cloud_workspace_tasks add column if not exists recovery_after timestamptz;

create or replace function atum_private.cloud_workspace_operation(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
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
    if (t.lease_token_hash<>v_hash or (v_live and t.lease_generation<>v_gen)) and not
      (op='ws_commit' and v_live and t.executor=e.executor and t.state in ('checking','committed','committed_with_siblings','stale_inputs','unknown')) then return atum_private.cloud_workspace_denied('stale_term'); end if;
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
      if (t.commit_request_hash=v_request or (t.placements=p_input->'placements' and t.input_manifest_hash=p_input->>'inputManifestHash' and p_input->'dependencies'='[]'::jsonb)) then return jsonb_build_object('state','terminal','result',t.result); end if;
      return atum_private.cloud_workspace_denied('conflict');
    end if;
    if t.state='checking' then
      if not (t.commit_request_hash=v_request or (t.placements=p_input->'placements' and t.input_manifest_hash=p_input->>'inputManifestHash' and p_input->'dependencies'='[]'::jsonb)) then return atum_private.cloud_workspace_denied('conflict'); end if;
      -- A preceding upload ticket has a 120s client deadline. Wait twice that after its last
      -- guard before replacing the admission; old guards/finish calls are then fenced out.
      if coalesce(t.recovery_after,t.checking_at+interval '240 seconds')>v_now then
        return atum_private.cloud_workspace_denied('unknown');
      end if;
    end if;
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
    update atum_private.cloud_workspace_tasks set lease_token_hash=v_hash,lease_generation=v_gen,state='checking',commit_admission=gen_random_uuid(),commit_request_hash=v_request,recovery_after=v_now+interval '240 seconds',
        input_manifest_hash=p_input->>'inputManifestHash',placements=p_input->'placements',checking_at=coalesce(checking_at,v_now)
      where task_id=t.task_id returning * into t;
    return jsonb_build_object('state','active','authorization',v_auth||jsonb_build_object('leaseGeneration',v_gen),'admissionId',t.commit_admission,'commitAt',floor(extract(epoch from t.checking_at)*1000),'artifacts',v_artifacts);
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
    update atum_private.cloud_workspace_tasks set recovery_after=v_now+interval '240 seconds' where task_id=t.task_id;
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

