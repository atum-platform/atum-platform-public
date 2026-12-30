-- B9. Serialize admission/leases with the operator on the Bot API row.
-- Publish and configuration intentionally remain independent of serving.
begin;

create function atum_private.bot_api_serving(p_app uuid) returns boolean
language sql stable set search_path = '' as $$
  select exists (
    select from atum_private.bot_api_apps api
    join atum.apps a on a.id = api.app_id
    join atum_private.app_bots b on b.app_id = api.bot_id
    where a.id = p_app and a.status = 'active' and b.state in ('active','acceptance')
      and api.access_revoked_at is null
  )
$$;
revoke all on function atum_private.bot_api_serving(uuid) from public,anon,authenticated,service_role;

-- PG17 pg_get_functiondef digests. Change only the indicated fragment, retaining
-- the original signatures, defaults, result projection and queue semantics.
-- The 0629 duplicate replay reads an existing result, and legacy_turn has no
-- Bot API admission. Gate only new Bot API work, after its FOR UPDATE read.
do $patch$
declare
  f record;
  src text;
  changed text;
  disabled constant text := $s$a:=atum_private.bot_api_app(p_app);
 if not atum_private.bot_api_serving(p_app) then raise exception 'bot_disabled' using errcode='42501';end if;$s$;
  old_lock constant text := $s$a:=atum_private.bot_api_app(p_app);if a.access_revoked_at is not null then raise exception 'bot_api_access_revoked' using errcode='42501';end if;$s$;
begin
  for f in select * from (values
    ('atum.bot_api_ingress_admit(uuid,text,text,text,text,text,jsonb)',
     '27a8ed9b6110f5ccd99ad2e221592f5681d370d6c4614ef67dc3502756a6bec5',
     $s$if not exists(select 1 from atum_private.app_bots b where b.app_id=a.bot_id and b.state in('active','acceptance')) then raise exception 'bot_disabled' using errcode='42501';end if;$s$,
     $s$if not atum_private.bot_api_serving(p_app) then raise exception 'bot_disabled' using errcode='42501';end if;$s$),
    ('atum.bot_api_outbound_reserve(uuid,uuid,bigint,text,text,jsonb,text,text,integer)',
     'f01d9823e3d7985c311e6577dfb5c1fed73e3a70c19a0329acce9e767b4d99d3', old_lock, disabled),
    ('atum.bot_api_webhook_claim(uuid,text,integer)',
     'a21972330582679203dfaa7b629094d79f8ad9950050b787c5be4dfc8e987e07',
     'a := atum_private.bot_api_app(p_app);',
     'a := atum_private.bot_api_app(p_app);
  if not atum_private.bot_api_serving(p_app) then return items; end if;'),
    ('atum.bot_api_outbound_claim(uuid,text,integer)',
     'd200f9ecd95d28ef549d4569987ecf19752fd9996dcd8f8e7a57800174087304',
     'perform atum_private.bot_api_app(p_app);',
     'perform atum_private.bot_api_app(p_app);
 if not atum_private.bot_api_serving(p_app) then return items; end if;'),
    ('atum.bot_api_outbound_lease(uuid,uuid,text)',
     'a61a8f3a96fd27b3489d44c68e484dba0315b844a86d97f82bb89e7d81dd4b2e',
     'select * into r from atum_private.bot_api_outbound',
     $s$perform atum_private.bot_api_app(p_app);
 if not atum_private.bot_api_serving(p_app) then raise exception 'bot_api_not_reservable' using errcode='PT409';end if;
 select * into r from atum_private.bot_api_outbound$s$),
    -- Resume and reactivation now consume committed records. An authority-only
    -- login may still journal plans but cannot fabricate an executor result.
    ('atum.app_promotion_record_append(text,uuid,text,uuid,text,jsonb)',
     '3fb362041720cf15ad0ac9069671946eaa9daf82ff5ca8efa243d746d00f2187',
     '-- The body names the plan it belongs to,',
     $s$if p_kind in ('receipt','stop','open') and not has_function_privilege(session_user,
      'atum.app_registry_approval_bind(text,uuid,text,text)','EXECUTE') then
    raise exception 'app_registry_executor_required' using errcode='42501';
  end if;
  -- The body names the plan it belongs to,$s$),
    -- Check terminal state before a bind retry can return an old generation.
    ('atum.app_registry_approval_bind(text,uuid,text,text)',
     'c5d2881ac0781d6e8ca8b9ec409155821aa9f6d0db749bc7e8d267c357e856bc',
     '-- Idempotency belongs to the operation:',
     'perform atum_private.app_registry_require_not_revoked(target.id);
  -- Idempotency belongs to the operation:')
  ) as patches(signature, digest, predecessor, replacement)
  loop
    src := pg_get_functiondef(f.signature::regprocedure);
    if encode(sha256(convert_to(src,'UTF8')),'hex') is distinct from f.digest then
      raise exception '0652 predecessor drift: %', f.signature;
    end if;
    changed := replace(src, f.predecessor, f.replacement);
    if changed = src then raise exception '0652 missing patch: %', f.signature; end if;
    execute changed;
  end loop;
end $patch$;

revoke all on function atum.app_promotion_record_append(text,uuid,text,uuid,text,jsonb)
  from public,anon,authenticated,service_role,atum_app_registry_authority;
grant execute on function atum.app_promotion_record_append(text,uuid,text,uuid,text,jsonb)
  to atum_app_registry_authority;
revoke all on function atum.app_registry_approval_bind(text,uuid,text,text)
  from public,anon,authenticated,service_role,atum_app_registry_authority;
-- Bind and require_current remain executor-only. 0651 require_current already
-- checks terminal state under the registry row lock before reading approvals.
revoke all on function
  atum.bot_api_ingress_admit(uuid,text,text,text,text,text,jsonb),
  atum.bot_api_webhook_claim(uuid,text,integer),
  atum.bot_api_outbound_reserve(uuid,uuid,bigint,text,text,jsonb,text,text,integer),
  atum.bot_api_outbound_claim(uuid,text,integer),
  atum.bot_api_outbound_lease(uuid,uuid,text)
  from public,anon,authenticated,service_role;
grant execute on function
  atum.bot_api_ingress_admit(uuid,text,text,text,text,text,jsonb),
  atum.bot_api_webhook_claim(uuid,text,integer),
  atum.bot_api_outbound_reserve(uuid,uuid,bigint,text,text,jsonb,text,text,integer),
  atum.bot_api_outbound_claim(uuid,text,integer),
  atum.bot_api_outbound_lease(uuid,uuid,text)
  to service_role;

alter table atum_private.app_registry_actions drop constraint app_registry_actions_action_check,
  add constraint app_registry_actions_action_check check (action in
    ('app_reserve','draft_put','icon_approve','look_restore','bot_provision','claim_create','claim_revoke'));

create function atum.bot_api_app_provision(p_operator_label text, p_app uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  label text := atum_private.app_registry_label(p_operator_label);
  target atum.apps;
  api atum_private.bot_api_apps;
begin
  select * into api from atum_private.bot_api_apps where app_id=p_app for update;
  select * into target from atum.apps where id=p_app for update;
  perform atum_private.app_registry_require_not_revoked(p_app);
  if target.status is distinct from 'disabled' or target.active_version_id is not null
     or not exists (select from atum_private.app_bots where app_id=p_app and slug=target.slug) then
    raise exception 'refused:inactive_provisioning_required';
  end if;
  insert into atum_private.bot_api_apps(app_id,bot_id,transport_mode)
    values(p_app,p_app,'bot_api') on conflict(app_id) do nothing;
  if found then
    insert into atum_private.app_registry_actions(action,app_id,subject,authenticated_actor,operator_label)
      values ('bot_provision',p_app,'{"transport_mode":"bot_api"}',session_user,label);
  end if;
  api := atum_private.bot_api_app(p_app);
  perform atum_private.app_registry_require_not_revoked(p_app);
  if api.bot_id <> p_app or api.transport_mode <> 'bot_api' then raise exception 'refused:transport_mode'; end if;
  return jsonb_build_object('app_id',p_app,'bot_id',p_app,'mode','bot_api');
end $$;
revoke all on function atum.bot_api_app_provision(text,uuid) from public,anon,authenticated,service_role;
grant execute on function atum.bot_api_app_provision(text,uuid) to atum_app_registry_authority;

-- Reuse 0135's exact identity consistency checks in a private, status-only copy.
-- No existing launch, consent, or eligibility function calls this copy.
do $copy$
declare src text := pg_get_functiondef('atum_private.app_link_state_owned(uuid,uuid,uuid)'::regprocedure);
begin
  if encode(sha256(convert_to(src,'UTF8')),'hex') <> '2ce0c497749ceb5f56a6558f3c44db21259492efe9e0b5ed86ff9740c29f6ad2' then
    raise exception '0652 predecessor drift: app_link_state_owned';
  end if;
  src := replace(src,'CREATE OR REPLACE FUNCTION atum_private.app_link_state_owned(',
                     'CREATE FUNCTION atum_private.app_owner_link_state(');
  src := replace(src,$s$  if not exists (select 1 from atum.apps app where app.id = target_app_id and app.status = 'active') then
    return pg_catalog.jsonb_build_object('state', 'unavailable', 'reason', 'app_inactive');
  end if;
$s$,'');
  if position('app_inactive' in src)>0 then raise exception '0652 link projection failed'; end if;
  execute src;
end $copy$;
revoke all on function atum_private.app_owner_link_state(uuid,uuid,uuid) from public,anon,authenticated,service_role;

-- A scalar JSON result avoids PostgREST row truncation. Inventory visits only
-- identities belonging to this owner. A requested app may be never_linked.
create function atum.app_owner_link_states(target_user_id uuid default null,
  target_principal uuid default null, target_app_id uuid default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  item uuid;
  link jsonb;
  items jsonb := '[]';
begin
  if num_nonnulls(target_user_id,target_principal) <> 1 then raise exception 'invalid_target'; end if;
  -- Check ownership even for an empty inventory.
  if target_user_id is not null and not exists (select from atum.account_memberships
       where user_id=target_user_id and status='active') then
    return jsonb_build_object('state','unavailable','reason','membership_inactive');
  end if;
  if target_principal is not null and not exists (select from atum.principals p join atum.principal_identities i
       on i.principal=p.id where p.id=target_principal and p.kind='human' and p.state='active') then
    return jsonb_build_object('state','unavailable','reason','principal_inactive');
  end if;
  for item in
    select target_app_id where target_app_id is not null
    union select app_id from atum.app_installations where target_app_id is null
      and (user_id=target_user_id or principal=target_principal)
    union select app_id from atum.app_subjects where target_app_id is null
      and (user_id=target_user_id or principal=target_principal)
    order by 1
  loop
    link := atum_private.app_owner_link_state(target_user_id,target_principal,item);
    if link->>'state' = 'unavailable' then return link; end if;
    items := items || jsonb_build_array(jsonb_build_object('app_id',item,'state',link->>'state'));
  end loop;
  return items;
end $$;
revoke all on function atum.app_owner_link_states(uuid,uuid,uuid) from public,anon,authenticated,service_role;
grant execute on function atum.app_owner_link_states(uuid,uuid,uuid) to service_role;

-- Executor-only. Only a hash crosses the database boundary. Preserve the
-- original login and credential id independently of the operator's label.
create function atum_private.app_claim_credential(p_label text,p_app uuid,p_id uuid,p_hash text)
returns jsonb language plpgsql set search_path = '' as $$
declare
  action_name text := case when p_hash is null then 'claim_revoke' else 'claim_create' end;
  label text := atum_private.app_registry_label(p_label);
begin
  perform atum_private.bot_api_app(p_app);
  perform 1 from atum.apps where id=p_app for update;
  perform atum_private.app_registry_require_not_revoked(p_app);
  if p_hash is null then
    update atum.app_service_credentials set revoked_at=now()
    where app_id=p_app and id=p_id and direction='app_to_platform'
      and scopes=array['identity.claim.create'] and revoked_at is null;
    if not found then raise exception 'refused:claim_credential_missing'; end if;
  else
    insert into atum.app_service_credentials(id,app_id,direction,scopes,secret_hash)
      values(p_id,p_app,'app_to_platform',array['identity.claim.create'],p_hash);
  end if;
  insert into atum_private.app_registry_actions(action,app_id,subject,authenticated_actor,operator_label)
    values(action_name,p_app,jsonb_build_object('credential_id',p_id),session_user,label);
  return jsonb_build_object('action',action_name,'credential_id',p_id,'authenticated_actor',session_user);
end $$;
revoke all on function atum_private.app_claim_credential(text,uuid,uuid,text)
  from public,anon,authenticated,service_role,atum_app_registry_authority;

-- Use 0350 itself after moving a pin. A refusal aborts the entire transaction.
create function atum_private.app_check_webhook_host(p_app uuid) returns void
language plpgsql set search_path = '' as $$
begin
  if exists(select from atum_private.bot_api_webhooks w where w.app_id=p_app and w.url is not null
      and lower(split_part(split_part(w.url,'://',2),'/',1)) <> all(atum_private.bot_api_webhook_allowed_hosts(p_app))) then
    raise exception 'refused:webhook_host_not_permitted_by_target';
  end if;
end $$;
revoke all on function atum_private.app_check_webhook_host(uuid) from public,anon,authenticated,service_role;

-- A first activation commits its reviewed open block and exact credential ids
-- in its receipt. A probe cannot be reused after any webhook reconfiguration.
create function atum_private.app_bot_open(p_label text,p_app uuid,p_operation uuid,p_plan text,
  p_version uuid,p_open jsonb,p_epoch bigint,p_url text) returns jsonb
language plpgsql set search_path = '' as $$
declare
  api atum_private.bot_api_apps := atum_private.bot_api_app(p_app);
  target atum.apps;
  activation atum_private.app_promotion_records;
  approved text;
  creds jsonb;
  roster jsonb;
  elig jsonb := p_open->'eligibility';
  prior jsonb;
begin
  select * into strict target from atum.apps where id=p_app for update;
  perform atum_private.app_registry_require_not_revoked(p_app);
  prior := atum.app_promotion_record_by_operation(p_operation);
  if prior is not null then
    if prior->>'kind'='open' and prior->>'app_id'=p_app::text and prior->>'plan_sha256'=p_plan then return prior; end if;
    raise exception 'refused:operation_conflict';
  end if;
  if api.transport_mode <> 'bot_api' then raise exception 'refused:transport_mode'; end if;
  select * into activation from atum_private.app_promotion_records r
    where r.app_id=p_app and r.kind='receipt' and r.plan_sha256=p_plan
      and r.body->>'transition'='first_activate' and r.body->>'successor_version_id'=p_version::text;
  if not found or target.status <> 'active' or target.active_version_id is distinct from p_version
     or p_open is null or activation.body->'open' is distinct from p_open then
    raise exception 'refused:open_plan_mismatch';
  end if;
  if exists(select from atum_private.app_promotion_records r where r.app_id=p_app
      and r.kind='open' and r.body->>'successor_version_id'=p_version::text) then
    raise exception 'refused:already_open';
  end if;
  select statement_sha256 into approved from atum_private.app_registration_approvals
    where app_id=p_app and app_version_id=p_version order by generation desc limit 1;
  perform atum.app_registry_approval_require_current(p_operation,p_version,approved);
  if not exists(select from atum_private.bot_api_webhooks w where w.app_id=p_app and w.url=p_url
      and w.paused_at is null and api.config_epoch=p_epoch) then raise exception 'refused:webhook_not_ready'; end if;
  perform atum_private.app_check_webhook_host(p_app);
  if not exists(select from atum_private.bot_api_tokens t where t.app_id=p_app and t.revoked_at is null
     and (t.revoke_after is null or t.revoke_after>clock_timestamp())
     and (t.expires_at is null or t.expires_at>clock_timestamp()) and t.last_used_at>activation.created_at) then
    raise exception 'refused:used_token_required';
  end if;
  perform 1 from atum.app_service_credentials where app_id=p_app for update;
  select coalesce(jsonb_agg(jsonb_build_object('id',id,'direction',direction,'scopes',scopes) order by id),'[]')
    into creds from atum.app_service_credentials where app_id=p_app and revoked_at is null
    and not_before<=clock_timestamp() and (expires_at is null or expires_at>clock_timestamp());
  if creds is distinct from activation.body->'credentials' then raise exception 'refused:credential_inventory'; end if;
  roster := (activation.body->'roster') || (p_open->'roster');
  if target.launch_policy <> 'disabled' or exists(select from atum.app_launch_eligible_apps where app_id=p_app)
    or not exists(select from atum_private.app_bots where app_id=p_app and state='paused' for update)
    or not exists(select from atum_private.roster_policy where entry_kind='app' and entry_id=p_app::text
       and audience=roster->>'audience' and roster_state='coming_soon' and not roster_default
       and roster_order=(roster->>'order')::integer for update) then raise exception 'refused:context_drift'; end if;
  if (elig->>'enabled')::boolean then
    perform atum.configure_app_launch_eligibility(p_app,true,elig->>'reason',(elig->>'cohort_gated')::boolean);
  end if;
  perform atum.configure_app_launch_policy(p_app,p_open->>'launch_policy');
  perform atum.app_bot_set_state(session_user,target.slug,p_open->>'bot_state');
  perform atum.roster_policy_set(session_user,gen_random_uuid(),'app',p_app::text,roster->>'audience',
    (roster->>'default')::boolean,(roster->>'order')::integer,roster->>'state',roster->>'note');
  if not atum_private.bot_api_serving(p_app) then raise exception 'refused:bot_not_serving'; end if;
  return atum.app_promotion_record_append(p_label,p_app,'open',p_operation,p_plan,
    jsonb_build_object('plan_sha256',p_plan,'transition','open','successor_version_id',p_version,'open',p_open));
end $$;
revoke all on function atum_private.app_bot_open(text,uuid,uuid,text,uuid,jsonb,bigint,text)
  from public,anon,authenticated,service_role,atum_app_registry_authority;

-- Re-pin withdrawal runs in the successor body, with its full declaration,
-- drain and approval checks. The remaining stop verbs move no pin.
create function atum_private.app_bot_stop(p_label text,p_app uuid,p_operation uuid,p_verb text,
  p_approval uuid,p_pause boolean,p_reason text,p_confirmation text,p_accept bigint) returns jsonb
language plpgsql set search_path = '' as $$
declare
  target atum.apps;
  api atum_private.bot_api_apps;
  prior jsonb;
  bot_state text;
  approval atum_private.app_registration_approvals;
  outgoing boolean := false;
  undelivered bigint;
  details jsonb;
  last_pause jsonb;
  paused_at timestamptz;
  paused_id uuid;
begin
  select * into api from atum_private.bot_api_apps where app_id=p_app for update;
  select * into strict target from atum.apps where id=p_app for update;
  if p_verb is null or p_verb not in ('pause','resume','withdraw','revoke') or p_operation is null
     or p_pause is null or (p_pause and p_verb <> 'withdraw') or (p_approval is not null) <> (p_verb='withdraw')
     or p_reason is null or length(btrim(p_reason)) not between 3 and 200 then raise exception 'refused:invalid_stop'; end if;
  if p_verb='revoke' and p_confirmation is distinct from target.slug then raise exception 'refused:confirm_slug'; end if;
  details := jsonb_build_object('transition',p_verb,'approval_id',p_approval,'pause',p_pause,
    'reason',p_reason,'accepted_undelivered',p_accept);
  prior := atum.app_promotion_record_by_operation(p_operation);
  if prior is not null and prior->>'kind'='stop' and prior->>'app_id'=p_app::text
      and prior->'body' @> details and p_verb='revoke' then return prior; end if;
  perform atum_private.app_registry_require_not_revoked(p_app);
  if prior is not null then
    if prior->>'kind'='stop' and prior->>'app_id'=p_app::text and prior->'body' @> details then return prior; end if;
    raise exception 'refused:operation_conflict';
  end if;
  select b.state into bot_state from atum_private.app_bots b where b.app_id=p_app and b.slug=target.slug for update;
  if p_verb='withdraw' then
    select * into approval from atum_private.app_registration_approvals where app_id=p_app and approval_id=p_approval;
    if not found then raise exception 'refused:approval_missing'; end if;
    outgoing := approval.app_version_id=target.active_version_id and target.status='active'
      and approval.generation=(select max(generation) from atum_private.app_registration_approvals
        where app_id=p_app and app_version_id=approval.app_version_id);
    if outgoing and not p_pause then raise exception 'refused:withdraw_requires_pause_or_repin'; end if;
    if p_pause and not outgoing then raise exception 'refused:approval_not_current'; end if;
    perform atum.app_registry_approval_withdraw(p_label,p_operation,p_approval,p_reason);
  end if;
  if p_verb='revoke' then
    if api.app_id is null then raise exception 'refused:transport_mode'; end if;
    select count(*) into undelivered from atum.app_claim_lifecycle_outbox where app_id=p_app and delivered_at is null;
    if p_accept is distinct from undelivered then raise exception 'refused:undelivered_lifecycle:%',undelivered; end if;
    update atum.apps set status='disabled',disabled_reason=p_reason where id=p_app;
    perform atum.bot_api_access_revoke(p_app);
    -- Revocation can also be required before a provisioned identity is bound.
    if bot_state='provisioning' then
      update atum_private.app_bots set state='paused' where app_id=p_app;
    else
      perform atum.app_bot_set_state(session_user,target.slug,'paused');
    end if;
    for approval in select * from atum_private.app_registration_approvals where app_id=p_app order by generation loop
      perform atum.app_registry_approval_withdraw(p_label,p_operation,approval.approval_id,p_reason);
    end loop;
  elsif p_verb='pause' or p_pause then
    if target.status <> 'active' or bot_state is null then raise exception 'refused:app_inactive'; end if;
    if bot_state <> 'paused' then
      details := details || jsonb_build_object('prior_bot_state',bot_state);
      perform atum.app_bot_set_state(session_user,target.slug,'paused');
    end if;
    if api.app_id is not null then perform atum.bot_api_operator_pause(p_app,p_reason); end if;
  elsif p_verb='resume' then
    if target.status <> 'active' or bot_state is distinct from 'paused' then raise exception 'refused:not_paused'; end if;
    select r.body,r.created_at,r.id into last_pause,paused_at,paused_id from atum_private.app_promotion_records r
      where r.app_id=p_app and r.kind='stop' and (r.body ? 'prior_bot_state' or r.body->>'transition'='resume')
      and r.body->>'transition' in ('pause','withdraw','resume') order by r.created_at desc,r.id desc limit 1;
    -- The pin may move while paused: a successor promotion, rollback or re-pin keeps
    -- an opened app open. Only a first-activation transition since that pause can
    -- have closed it again, and a closed app is opened by `open`, never by resume.
    if (last_pause->>'prior_bot_state' in ('active','acceptance')) is not true
       or (last_pause->>'active_version_id' is distinct from target.active_version_id::text
           and exists(select from atum_private.app_promotion_records f where f.app_id=p_app
             and f.body->>'transition' in ('first_activate','first_reactivate','first_rollback')
             and (f.created_at,f.id)>(paused_at,paused_id))) then
      raise exception 'refused:no_prior_pause';
    end if;
    select * into approval from atum_private.app_registration_approvals where app_id=p_app
      and app_version_id=target.active_version_id order by generation desc limit 1;
    if not found then raise exception 'refused:approval_missing'; end if;
    perform atum.app_registry_approval_require_current(p_operation,target.active_version_id,approval.statement_sha256);
    if api.app_id is not null then
      perform atum_private.app_check_webhook_host(p_app);
      perform atum.bot_api_operator_resume(p_app,p_reason);
    end if;
    perform atum.app_bot_set_state(session_user,target.slug,last_pause->>'prior_bot_state');
  end if;
  return atum.app_promotion_record_append(p_label,p_app,'stop',p_operation,null,
    details || jsonb_build_object('active_version_id',target.active_version_id));
end $$;
revoke all on function atum_private.app_bot_stop(text,uuid,uuid,text,uuid,boolean,text,text,bigint)
  from public,anon,authenticated,service_role,atum_app_registry_authority;

commit;
