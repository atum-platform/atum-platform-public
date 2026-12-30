-- Recover erasure obligations from a newer trusted manifest on an isolated
-- backup restore. A completed event from another snapshot is not proof about
-- restored rows. Re-fence and replay verification before admitting traffic.
begin;

create function atum_private.account_deletion_restore_manifest()
returns table (request uuid, principal uuid, requested_at timestamptz,
 completes_by timestamptz, receipt_hash text, identity_digests bytea[])
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select r.id,r.principal,r.requested_at,r.completes_by,r.status_token_hash,
  array(
   select digest from atum_private.account_deletion_identity_tombstones where request=r.id
   union
   select atum_private.account_deletion_identity_digest(i.issuer,i.subject)
    from atum.principal_identities i where i.principal=r.principal
  )
 from atum_private.account_deletion_requests r order by r.requested_at,r.id
$$;

create function atum_private.account_deletion_restore_replay(
 p_request uuid,p_principal uuid,p_requested_at timestamptz,p_completes_by timestamptz,
 p_receipt_hash text,p_identity_digests bytea[],p_mas_issuer text,p_operator text
) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.account_deletion_requests; p_state text; v_subject text;
begin
 perform atum_private.account_deletion_valid_operator(p_operator);
 if p_request is null or p_principal is null or p_requested_at is null or p_completes_by is null
   or p_receipt_hash is null or p_receipt_hash !~ '^[0-9a-f]{64}$'
   or cardinality(p_identity_digests) is null or cardinality(p_identity_digests)=0
   or exists(select 1 from unnest(p_identity_digests) d where d is null or octet_length(d)<>32)
   or p_mas_issuer is null or p_mas_issuer='' then
  raise exception 'account_deletion_invalid_restore_manifest' using errcode='22023';
 end if;

 perform pg_advisory_xact_lock(hashtextextended(p_request::text,5613));
 select state into p_state from atum.principals where id=p_principal and kind='human' for update;
 if not found then raise exception 'account_deletion_restore_principal_missing' using errcode='PT409';end if;
 select * into r from atum_private.account_deletion_requests
   where id=p_request or principal=p_principal for update;
 if found then
   if r.id is distinct from p_request or r.principal is distinct from p_principal
     or r.requested_at is distinct from p_requested_at or r.completes_by is distinct from p_completes_by then
     raise exception 'account_deletion_restore_conflict' using errcode='PT409';
   end if;
   update atum_private.account_deletion_requests set status_token_hash=p_receipt_hash where id=p_request;
   if r.state='completed' then
     if p_state<>'deleted' or exists(select 1 from atum.principal_identities where principal=p_principal)
       or not p_identity_digests <@ array(select digest from atum_private.account_deletion_identity_tombstones
         where request=p_request) then
       raise exception 'account_deletion_restore_inconsistent' using errcode='PT409';
     end if;
   elsif p_state<>'deleting' then
     raise exception 'account_deletion_restore_inconsistent' using errcode='PT409';
   end if;
   update atum_private.account_deletion_requests set external_replay_pending=true,
     external_replay_generation=gen_random_uuid() where id=p_request;
   update atum_private.account_deletion_steps set state='pending',updated_at=clock_timestamp()
     where request=p_request and system in ('drive','knowledge','storage','matrix','telemetry','principal');
   insert into atum_private.account_deletion_identity_tombstones(digest,request)
     select distinct digest,p_request from unnest(p_identity_digests) digest on conflict do nothing;
   return case when r.state='completed' then 'external_replay_required' else r.state end;
 end if;
 if p_state not in ('active','suspended') then
   raise exception 'account_deletion_restore_inconsistent' using errcode='PT409';
 end if;
 select subject into strict v_subject from atum.principal_identities i
  where i.principal=p_principal and i.issuer=p_mas_issuer
    and atum_private.account_deletion_identity_digest(i.issuer,i.subject)=any(p_identity_digests);
 if exists(select 1 from atum.principal_identities i where i.principal<>p_principal
   and atum_private.account_deletion_identity_digest(i.issuer,i.subject)=any(p_identity_digests)) then
   raise exception 'account_deletion_restore_conflict' using errcode='PT409';
 end if;
 insert into atum_private.account_deletion_requests(id,principal,idempotency_key,body_digest,recovery_bearer_hash,
   mas_subject,status_token_hash,requested_at,completes_by,apple_code_presented,external_replay_generation)
 values(p_request,p_principal,gen_random_uuid()::text,encode(extensions.gen_random_bytes(32),'hex'),
   encode(extensions.gen_random_bytes(32),'hex'),v_subject,p_receipt_hash,p_requested_at,p_completes_by,false,gen_random_uuid());
 insert into atum_private.account_deletion_identity_tombstones(digest,request)
   select distinct digest,p_request from unnest(p_identity_digests) digest on conflict do nothing;
 update atum.principals set state='deleting' where id=p_principal;
 insert into atum_private.account_deletion_steps(request,system,ordinal)
  select p_request,s,o from unnest(array['turns_and_cloud','apps_and_agents','drive','knowledge','storage','commerce',
    'apple_and_google','matrix','telemetry','principal']) with ordinality t(s,o);
 insert into atum_private.account_deletion_events(request,event,to_state,operator,note)
  values(p_request,'fenced','fenced',p_operator,'restore_replay');
 return 'fenced';
end $$;

-- The operator has a server-owned restored receipt. Permit its irreversible
-- fence from a backup that captured the person suspended. Native D1 still
-- requires an active principal before accepting a new request.
do $restore$
declare body text; marker text:='old.state=''active'' and new.state=''deleting''';
begin
 body:=pg_get_functiondef('atum_private.account_deletion_principal_guard()'::regprocedure);
 if position(marker in body)=0 then raise exception '0568 principal fence predecessor drift';end if;
 execute replace(body,marker,$state$old.state in ('active','suspended') and new.state='deleting'$state$);
end $restore$;

create or replace function atum_private.account_deletion_operator_queue() returns table(
  request uuid, principal uuid, state text, requested_at timestamptz, completes_by timestamptz,
  mas_lock_confirmed boolean, steps jsonb)
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select r.id,r.principal,
    case when r.external_replay_pending then 'in_progress' else r.state end,
    r.requested_at,r.completes_by,r.mas_lock_confirmed_at is not null,
    (select jsonb_object_agg(s.system,s.state) from atum_private.account_deletion_steps s where s.request=r.id)
  from atum_private.account_deletion_requests r
  where r.state<>'completed' or r.external_replay_pending order by r.completes_by,r.id
$$;

revoke all on function atum_private.account_deletion_restore_manifest(),
 atum_private.account_deletion_restore_replay(uuid,uuid,timestamptz,timestamptz,text,bytea[],text,text)
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

grant execute on function atum_private.account_deletion_restore_manifest(),
 atum_private.account_deletion_restore_replay(uuid,uuid,timestamptz,timestamptz,text,bytea[],text,text)
 to account_deletion_operator;

create function atum_private.account_deletion_runner_read(p_request uuid) returns table(
 request uuid, principal uuid, state text, replay_generation uuid, mas_lock_confirmed boolean, steps jsonb)
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select r.id,r.principal,
  case when r.state='completed' and r.external_replay_pending then 'in_progress' else r.state end,
  r.external_replay_generation,r.mas_lock_confirmed_at is not null,
  (select jsonb_object_agg(s.system,s.state) from atum_private.account_deletion_steps s where s.request=r.id)
 from atum_private.account_deletion_requests r where r.id=p_request
$$;

create function atum_private.account_deletion_runner_metrics() returns table(
 requested_at timestamptz, completes_by timestamptz, mas_lock_confirmed boolean, details jsonb)
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select q.requested_at,q.completes_by,q.mas_lock_confirmed,
  (select jsonb_agg(jsonb_build_object('system',s.system,'state',s.state,'updated_at',s.updated_at))
   from atum_private.account_deletion_steps s where s.request=q.request)
 from atum_private.account_deletion_operator_queue() q
$$;

create function atum_private.account_deletion_runner_apple_outcome(p_request uuid) returns text
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select outcome from atum_private.account_deletion_apple_revocation
 where request=p_request and encrypted_token is null
$$;

create function atum_private.account_deletion_runner_step(
 p_request uuid,p_system text,p_event text,p_operator text,p_note text) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if p_system is null or p_system not in ('drive','knowledge','storage','apple_and_google','matrix','telemetry','principal') then
   raise exception 'account_deletion_runner_step_denied' using errcode='42501';
 end if;
 return atum_private.account_deletion_operator_step(p_request,p_system,p_event,p_operator,p_note);
end $$;

revoke all on function atum_private.account_deletion_runner_read(uuid),
 atum_private.account_deletion_runner_metrics(),atum_private.account_deletion_runner_apple_outcome(uuid),
 atum_private.account_deletion_runner_step(uuid,text,text,text,text)
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum_private.account_deletion_runner_read(uuid),
 atum_private.account_deletion_runner_metrics(),atum_private.account_deletion_runner_apple_outcome(uuid),
 atum_private.account_deletion_runner_step(uuid,text,text,text,text),
 atum_private.account_deletion_operator_external_scope(uuid,text),
 atum_private.account_deletion_operator_drive_tombstone(uuid),
 atum_private.account_deletion_operator_google(uuid,text,uuid,text)
 to account_deletion_runner;

commit;
