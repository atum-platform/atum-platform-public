-- Only safe before use. Never remove the gate from paused or provisioned apps.
begin;
do $$
begin
  if to_regprocedure('atum_private.bot_api_serving(uuid)') is null then raise exception '0652 is not applied'; end if;
  if exists(select from atum_private.app_registry_actions where action in ('bot_provision','claim_create','claim_revoke'))
     or exists(select from atum_private.app_promotion_records where kind in ('open','stop')) then
    raise exception '0652 rollback refused: operator history exists';
  end if;
end $$;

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
     'dbd1c9c572657eab7023a5da928bcaeaf24b6bb282d7cb3eeec6b3c7d5741dff',
     '27a8ed9b6110f5ccd99ad2e221592f5681d370d6c4614ef67dc3502756a6bec5',
     $s$if not exists(select 1 from atum_private.app_bots b where b.app_id=a.bot_id and b.state in('active','acceptance')) then raise exception 'bot_disabled' using errcode='42501';end if;$s$,
     $s$if not atum_private.bot_api_serving(p_app) then raise exception 'bot_disabled' using errcode='42501';end if;$s$),
    ('atum.bot_api_outbound_reserve(uuid,uuid,bigint,text,text,jsonb,text,text,integer)',
     '5b37b27958fdc5eb7cb23d8386b346931b427aa13426c3b8137685a11b4a3113',
     'f01d9823e3d7985c311e6577dfb5c1fed73e3a70c19a0329acce9e767b4d99d3', old_lock, disabled),
    ('atum.bot_api_webhook_claim(uuid,text,integer)',
     '3a81cfae8556eb63746269b2f39cf0594ed0a8a2a52b1c86149283f2921621d6',
     'a21972330582679203dfaa7b629094d79f8ad9950050b787c5be4dfc8e987e07',
     'a := atum_private.bot_api_app(p_app);',
     'a := atum_private.bot_api_app(p_app);
  if not atum_private.bot_api_serving(p_app) then return items; end if;'),
    ('atum.bot_api_outbound_claim(uuid,text,integer)',
     'b1b37ab5343fc808f0d6a90d3090900766fec96369382c4c13709ab55b2cd01e',
     'd200f9ecd95d28ef549d4569987ecf19752fd9996dcd8f8e7a57800174087304',
     'perform atum_private.bot_api_app(p_app);',
     'perform atum_private.bot_api_app(p_app);
 if not atum_private.bot_api_serving(p_app) then return items; end if;'),
    ('atum.bot_api_outbound_lease(uuid,uuid,text)',
     '811199ae09def582bb466f87b7145c427299121c7cb905caea39a09633e16bb6',
     'a61a8f3a96fd27b3489d44c68e484dba0315b844a86d97f82bb89e7d81dd4b2e',
     'select * into r from atum_private.bot_api_outbound',
     $s$perform atum_private.bot_api_app(p_app);
 if not atum_private.bot_api_serving(p_app) then raise exception 'bot_api_not_reservable' using errcode='PT409';end if;
 select * into r from atum_private.bot_api_outbound$s$),
    -- Resume and reactivation now consume committed records. An authority-only
    -- login may still journal plans but cannot fabricate an executor result.
    ('atum.app_promotion_record_append(text,uuid,text,uuid,text,jsonb)',
     '6f37235ecf1d2e76bba293ea786a537fae9a1d734824b01b65b06efe9568f6c8',
     '3fb362041720cf15ad0ac9069671946eaa9daf82ff5ca8efa243d746d00f2187',
     '-- The body names the plan it belongs to,',
     $s$if p_kind in ('receipt','stop','open') and not has_function_privilege(session_user,
      'atum.app_registry_approval_bind(text,uuid,text,text)','EXECUTE') then
    raise exception 'app_registry_executor_required' using errcode='42501';
  end if;
  -- The body names the plan it belongs to,$s$),
    -- Check terminal state before a bind retry can return an old generation.
    ('atum.app_registry_approval_bind(text,uuid,text,text)',
     '43f44ed9ad55367b22a42e74c9fb37b2e32e1e9a244d35318f177c2f501dc8b2',
     'c5d2881ac0781d6e8ca8b9ec409155821aa9f6d0db749bc7e8d267c357e856bc',
     '-- Idempotency belongs to the operation:',
     'perform atum_private.app_registry_require_not_revoked(target.id);
  -- Idempotency belongs to the operation:')
  ) as patches(signature, current_hash, digest, predecessor, replacement)
  loop
    src := pg_get_functiondef(f.signature::regprocedure);
    if encode(sha256(convert_to(src,'UTF8')),'hex') is distinct from f.current_hash then
      raise exception '0652 predecessor drift: %', f.signature;
    end if;
    changed := replace(src, f.replacement, f.predecessor);
    if changed = src then raise exception '0652 missing patch: %', f.signature; end if;
    if encode(sha256(convert_to(changed,'UTF8')),'hex') is distinct from f.digest then
      raise exception '0652 rollback failed to restore %', f.signature;
    end if;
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

drop function atum_private.app_bot_stop(text,uuid,uuid,text,uuid,boolean,text,text,bigint);
drop function atum_private.app_bot_open(text,uuid,uuid,text,uuid,jsonb,bigint,text);
drop function atum_private.app_check_webhook_host(uuid);
drop function atum_private.app_claim_credential(text,uuid,uuid,text);
drop function atum.app_owner_link_states(uuid,uuid,uuid);
drop function atum_private.app_owner_link_state(uuid,uuid,uuid);
drop function atum.bot_api_app_provision(text,uuid);
drop function atum_private.bot_api_serving(uuid);
alter table atum_private.app_registry_actions drop constraint app_registry_actions_action_check,
  add constraint app_registry_actions_action_check check (action in ('app_reserve','draft_put','icon_approve','look_restore'));
commit;
