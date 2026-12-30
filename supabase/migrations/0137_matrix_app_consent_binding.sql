-- One domain claim engine; provider-attested transaction + native return possession.
alter table atum.app_claims add column link_attempt_hash text
  check(link_attempt_hash is null or link_attempt_hash ~ '^[0-9a-f]{64}$');
alter table atum.app_link_initiations
  add column return_redirect_uri text,
  add column return_code_hash text check(return_code_hash is null or return_code_hash ~ '^[0-9a-f]{64}$'),
  add column return_issued_at timestamptz,
  add column return_consumed_at timestamptz,
  add constraint matrix_return_owner check(return_redirect_uri is null or (principal is not null and origin='desktop')),
  add constraint matrix_return_code_shape check(
    (return_code_hash is null and return_issued_at is null and return_consumed_at is null)
    or (return_code_hash is not null and return_issued_at is not null and return_redirect_uri is not null));

create function atum_private.valid_matrix_link_return(uri text) returns boolean
language sql immutable set search_path='' as $$
  select coalesce(uri ~ '^http://127[.]0[.]0[.]1:[1-9][0-9]{3,4}/atum/app-link/[A-Za-z0-9_-]{43}$'
    and case when uri ~ '^http://127[.]0[.]0[.]1:[1-9][0-9]{3,4}/' then
      split_part(split_part(uri,'/',3),':',2)::integer between 1024 and 65535 else false end,false);
$$;
revoke all on function atum_private.valid_matrix_link_return(text) from public,anon,authenticated,service_role;
alter table atum.app_link_initiations add constraint matrix_return_uri_valid
  check(return_redirect_uri is null or atum_private.valid_matrix_link_return(return_redirect_uri));

-- Dark pre-0137 pending flows have no return possession and cannot be resumed.
update atum.app_link_initiations set state='cancelled',cancelled_at=clock_timestamp(),ticket_hash=null,
  cancel_reason='native_return_required'
  where principal is not null and state in ('issued','bound');

drop function atum.matrix_issue_app_link_initiation_v2(uuid,uuid,text,text,text,integer,integer);
create function atum.matrix_issue_app_link_initiation_v2(
  target_principal uuid,target_app_id uuid,candidate_origin text,candidate_ticket_hash text,
  candidate_provider_attempt_hash text,candidate_redirect_uri text,
  ticket_ttl_seconds integer default 120,binding_ttl_seconds integer default 1800)
returns jsonb language plpgsql security definer set search_path='' as $$
declare issued jsonb;
begin
  if candidate_origin is distinct from 'desktop' or not atum_private.valid_matrix_link_return(candidate_redirect_uri)
    then raise exception 'link_initiation_invalid_request' using errcode='22023'; end if;
  issued:=atum_private.issue_app_link_initiation_v2_owned(null,target_principal,target_app_id,candidate_origin,
    candidate_ticket_hash,candidate_provider_attempt_hash,ticket_ttl_seconds,binding_ttl_seconds);
  update atum.app_link_initiations set return_redirect_uri=candidate_redirect_uri where id=(issued->>'initiation_id')::uuid;
  return issued;
end $$;
revoke all on function atum.matrix_issue_app_link_initiation_v2(uuid,uuid,text,text,text,text,integer,integer) from public,anon,authenticated;
grant execute on function atum.matrix_issue_app_link_initiation_v2(uuid,uuid,text,text,text,text,integer,integer) to service_role;

-- Do not lock an initiation here: canonical create owns app then external-account
-- locks; native redemption owns identity then claim. Persist the attested hash in
-- the SAME transaction, without reversing either order or inventing a claim engine.
create function atum.create_bound_app_claim(
  target_app_id uuid,target_app_version_id uuid,candidate_external_account_ref text,
  stable_idempotency_key text,requested_ttl_seconds integer,candidate_return_uri text,
  candidate_token_hash text,canonical_request_digest text,candidate_link_attempt_hash text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare result jsonb;
begin
  if candidate_link_attempt_hash is null or candidate_link_attempt_hash !~ '^[0-9a-f]{64}$'
    then raise exception 'claim_invalid_request' using errcode='22023'; end if;
  result:=atum_private.create_app_claim(target_app_id,target_app_version_id,candidate_external_account_ref,
    stable_idempotency_key,requested_ttl_seconds,candidate_return_uri,candidate_token_hash,canonical_request_digest);
  if (result->>'replay')::boolean then
    if not exists(select 1 from atum.app_claims where id=(result->>'claim_id')::uuid
      and link_attempt_hash=candidate_link_attempt_hash)
      then raise exception 'claim_idempotency_conflict' using errcode='23505'; end if;
  else
    update atum.app_claims set link_attempt_hash=candidate_link_attempt_hash where id=(result->>'claim_id')::uuid;
  end if;
  return result;
end $$;
revoke all on function atum.create_bound_app_claim(uuid,uuid,text,text,integer,text,text,text,text) from public,anon,authenticated;
grant execute on function atum.create_bound_app_claim(uuid,uuid,text,text,integer,text,text,text,text) to service_role;

-- The claim's provider-attested attempt selects the initiation, NEVER a browser
-- cookie or caller-supplied principal/initiation ID. First attachment remains
-- reserved even after cancellation; retries rotate only the short-lived code.
drop function atum.matrix_attach_app_claim(uuid,uuid,text);
create function atum.matrix_attach_app_claim(candidate_token_hash text,candidate_return_code_hash text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare initiation atum.app_link_initiations; claim atum.app_claims; verdict record;
begin
  if candidate_token_hash is null or candidate_token_hash !~ '^[0-9a-f]{64}$'
    or candidate_return_code_hash is null or candidate_return_code_hash !~ '^[0-9a-f]{64}$' then return null; end if;
  select * into claim from atum.app_claims where token_hash=candidate_token_hash;
  if not found or claim.link_attempt_hash is null then return null; end if;
  select * into initiation from atum.app_link_initiations
    where provider_attempt_hash=claim.link_attempt_hash and principal is not null and app_id=claim.app_id;
  if not found or not atum_private.valid_matrix_link_return(initiation.return_redirect_uri) then return null; end if;
  select * into verdict from atum.check_rate_limit('matrix-claim-attach:'||initiation.id::text,20,600);
  if not verdict.allowed then return null; end if;
  perform atum_private.require_app_owner(null,initiation.principal);
  perform pg_advisory_xact_lock(atum_private.app_owner_lock_key('identity',initiation.app_id,null,initiation.principal));
  if atum_private.observe_app_link_initiation_expiry(initiation.id) is distinct from 'bound' then return null; end if;
  select * into initiation from atum.app_link_initiations where id=initiation.id for update;
  select * into claim from atum.app_claims where id=claim.id for update;
  -- The provider-attested random attempt replaces the former timestamp heuristic.
  -- created_at uses transaction time; it is not evidence of browser provenance.
  if claim.status<>'pending' or claim.expires_at<=clock_timestamp()
    or claim.link_attempt_hash is distinct from initiation.provider_attempt_hash
    or initiation.return_consumed_at is not null
    or (initiation.attached_claim_id is not null and initiation.attached_claim_id<>claim.id)
    or exists(select 1 from atum.app_link_initiations i where i.attached_claim_id=claim.id and i.id<>initiation.id)
    then return null; end if;
  update atum.app_link_initiations set attached_claim_id=claim.id,
    return_code_hash=candidate_return_code_hash,return_issued_at=clock_timestamp() where id=initiation.id;
  return jsonb_build_object('redirect_uri',initiation.return_redirect_uri,'initiation_id',initiation.id);
end $$;
revoke all on function atum.matrix_attach_app_claim(text,text) from public,anon,authenticated;
grant execute on function atum.matrix_attach_app_claim(text,text) to service_role;

drop function atum.matrix_confirm_app_link(uuid,uuid,uuid);
create function atum.matrix_confirm_app_link(target_principal uuid,target_app_id uuid,target_initiation_id uuid,candidate_return_code_hash text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare initiation atum.app_link_initiations;
begin
  perform atum_private.require_app_owner(null,target_principal);
  perform pg_advisory_xact_lock(atum_private.app_owner_lock_key('identity',target_app_id,null,target_principal));
  select * into initiation from atum.app_link_initiations
    where id=target_initiation_id and principal=target_principal and app_id=target_app_id for update;
  if not found or initiation.attached_claim_id is null or initiation.state not in ('bound','consumed')
    or candidate_return_code_hash is null or candidate_return_code_hash !~ '^[0-9a-f]{64}$'
    or initiation.return_code_hash is distinct from candidate_return_code_hash
    or initiation.return_issued_at is null
    or (initiation.return_consumed_at is null and initiation.return_issued_at<=clock_timestamp()-interval '600 seconds')
    then raise exception 'matrix_return_denied' using errcode='42501'; end if;
  -- Consumed receipt replay still requires the SAME return proof. No fresh grant.
  update atum.app_link_initiations set return_consumed_at=coalesce(return_consumed_at,clock_timestamp()) where id=initiation.id;
  return atum_private.redeem_app_claim_owned(initiation.attached_claim_id,null,target_principal,
    'matrix-confirm:'||initiation.id::text,
    encode(sha256(convert_to(jsonb_build_array('matrix-confirm',target_principal,target_app_id,
      initiation.id,initiation.attached_claim_id)::text,'UTF8')),'hex'),initiation.id);
end $$;
revoke all on function atum.matrix_confirm_app_link(uuid,uuid,uuid,text) from public,anon,authenticated;
grant execute on function atum.matrix_confirm_app_link(uuid,uuid,uuid,text) to service_role;

-- A mandatory transition invariant covers ALL canonical redeem/autocomplete
-- overloads, including legacy no-initiation callers. It rolls back the entire
-- transaction (installation/link/outbox included) if a caller bypasses confirm.
create function atum_private.require_matrix_claim_return() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if new.status='redeemed' and old.status is distinct from 'redeemed'
    and (new.principal is not null or new.link_attempt_hash is not null) then
    if new.principal is null or not exists(select 1 from atum.app_link_initiations i
      where i.attached_claim_id=new.id and i.app_id=new.app_id and i.principal=new.principal
      and i.provider_attempt_hash=new.link_attempt_hash and i.return_consumed_at is not null
      and i.return_code_hash is not null and i.state='bound'
      and i.binding_expires_at>clock_timestamp()) then
      raise exception 'matrix_return_denied' using errcode='42501';
    end if;
  end if;
  return new;
end $$;
revoke all on function atum_private.require_matrix_claim_return() from public,anon,authenticated,service_role;
create trigger matrix_claim_return_required before update of status on atum.app_claims
  for each row execute function atum_private.require_matrix_claim_return();
