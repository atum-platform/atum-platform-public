-- Rollback of 0264. Run once, in one transaction:
--   psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -1 \
--     -f supabase/rollbacks/0264_brain_embedding_query_reconcile.down.sql
--
-- It restores the exact 0262 bodies for brain_embedding_admit and
-- brain_embedding_reconcile_release and drops only the two functions 0264 added.
-- Deleted query claims are not recreated: they were never financial evidence.
-- Operation, attempt, hold, cost and result rows are untouched.
begin;

drop function if exists atum_private.brain_embedding_operation_status(uuid,text);
drop function if exists atum_private.brain_embedding_reconcile_candidates(integer);

create or replace function atum_private.brain_embedding_admit(
  p_capability_sha256 text,
  p_payload_sha256 text,
  p_item_sha256 text[],
  p_input_count integer,
  p_token_bound integer,
  p_hold_amount bigint,
  p_embedding_space text,
  p_model text,
  p_provider_route text,
  p_dimensions integer,
  p_input_recipe text,
  p_rate_usd_per_million numeric,
  p_rate_version text,
  p_usd_vnd_rate integer,
  p_markup_bps integer
) returns jsonb language plpgsql security definer set search_path='' as $$
declare
  c atum_private.brain_embedding_capabilities%rowtype;
  control atum_private.brain_memory_control%rowtype;
  o atum_private.brain_embedding_operations%rowtype;
  hold_result jsonb;
  hold_key text;
  manifest text;
  vector_id text;
  i integer;
begin
  if p_capability_sha256 is null or p_capability_sha256 !~ '^[0-9a-f]{64}$'
     or p_payload_sha256 is null or p_payload_sha256 !~ '^[0-9a-f]{64}$'
     or p_item_sha256 is null or cardinality(p_item_sha256) is distinct from p_input_count
     or p_input_count is null or p_input_count not between 1 and 32
     or p_token_bound is null or p_token_bound not between 1 and 32000
     or p_hold_amount is null or p_hold_amount <= 0
     or exists(select 1 from unnest(p_item_sha256) x where x !~ '^[0-9a-f]{64}$')
     or (select count(*) from unnest(p_item_sha256) x) <>
        (select count(distinct x) from unnest(p_item_sha256) x)
     or p_embedding_space is null or length(p_embedding_space) not between 1 and 120
     or p_model is null or length(p_model) not between 1 and 120
     or p_provider_route is null or length(p_provider_route) not between 1 and 120
     or p_dimensions is null or p_dimensions not between 1 and 8192
     or p_input_recipe is null or length(p_input_recipe) not between 1 and 120
     or p_rate_usd_per_million is null or p_rate_usd_per_million <= 0
     or p_rate_version is null or length(p_rate_version) not between 1 and 80
     or p_usd_vnd_rate is null or p_usd_vnd_rate <= 0
     or p_markup_bps is null or p_markup_bps not between 10000 and 100000 then
    perform atum_private.brain_embedding_fail('brain_embedding_invalid');
  end if;

  select * into c from atum_private.brain_embedding_capabilities
    where capability_sha256=p_capability_sha256;
  if not found then perform atum_private.brain_embedding_fail('brain_embedding_capability_denied'); end if;
  select * into control from atum_private.brain_memory_control
    where owner=c.owner for share;
  select * into c from atum_private.brain_embedding_capabilities
    where capability_sha256=p_capability_sha256 for update;
  if control.state is distinct from 'on' or control.revision is distinct from c.control_revision
     or c.revoked_at is not null or c.expires_at <= pg_catalog.clock_timestamp()
     or c.expected_payload_sha256 <> p_payload_sha256
     or c.payer_class <> 'account' then
    perform atum_private.brain_embedding_fail('brain_embedding_capability_denied');
  end if;
  if p_hold_amount > c.approved_ceiling then
    perform atum_private.brain_embedding_fail('brain_embedding_budget_denied');
  end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'brain.embedding.operation:' || c.owner::text || ':' || c.operation_key,262));
  manifest := atum_private.brain_embedding_sha256(pg_catalog.to_json(p_item_sha256)::text);
  select * into o from atum_private.brain_embedding_operations
    where owner=c.owner and operation_key=c.operation_key for update;
  if found then
    if o.payload_sha256 <> p_payload_sha256
       or o.item_manifest_sha256 <> manifest
       or o.input_count <> p_input_count
       or o.token_bound <> p_token_bound
       or o.hold_amount <> p_hold_amount
       or o.embedding_space <> p_embedding_space
       or o.model <> p_model
       or o.provider_route <> p_provider_route
       or o.dimensions <> p_dimensions
       or o.input_recipe <> p_input_recipe
       or o.rate_usd_per_million <> p_rate_usd_per_million
       or o.rate_version <> p_rate_version
       or o.usd_vnd_rate <> p_usd_vnd_rate
       or o.markup_bps <> p_markup_bps then
      perform atum_private.brain_embedding_fail('brain_embedding_conflict');
    end if;
    return atum_private.brain_embedding_snapshot(o.id);
  end if;

  insert into atum_private.brain_embedding_operations(
    owner,operation_key,capability_sha256,control_revision,purpose,
    source_identity,source_revision,payer_class,payload_sha256,item_manifest_sha256,
    input_count,token_bound,embedding_space,model,provider_route,dimensions,input_recipe,
    rate_usd_per_million,rate_version,usd_vnd_rate,markup_bps,
    approved_ceiling,hold_amount,state)
  values(c.owner,c.operation_key,c.capability_sha256,c.control_revision,c.purpose,
    c.source_identity,c.source_revision,c.payer_class,p_payload_sha256,manifest,
    p_input_count,p_token_bound,p_embedding_space,p_model,p_provider_route,p_dimensions,p_input_recipe,
    p_rate_usd_per_million,p_rate_version,p_usd_vnd_rate,p_markup_bps,
    c.approved_ceiling,p_hold_amount,'queued')
  returning * into o;

  for i in 1..p_input_count loop
    vector_id := atum_private.brain_embedding_sha256(
      c.owner::text || ':' || p_item_sha256[i] || ':' || p_embedding_space || ':' ||
      p_dimensions::text || ':' || c.purpose || ':' || p_input_recipe);
    if exists(select 1 from atum_private.brain_embedding_item_claims
      where owner=c.owner and vector_identity=vector_id) then
      perform atum_private.brain_embedding_fail('brain_embedding_duplicate_item');
    end if;
    insert into atum_private.brain_embedding_item_claims(
      owner,vector_identity,operation_id,item_index,input_sha256)
    values(c.owner,vector_id,o.id,i-1,p_item_sha256[i]);
  end loop;

  hold_key := 'brain-embedding:' || c.owner::text || ':' ||
    atum_private.brain_embedding_sha256(c.operation_key);
  hold_result := ledger.hold(c.owner,p_hold_amount,'usage',hold_key);
  update atum_private.brain_embedding_operations set
    hold_id=(hold_result->>'hold')::uuid,state='reserved',reserved_at=pg_catalog.clock_timestamp()
    where id=o.id returning * into o;
  return atum_private.brain_embedding_snapshot(o.id);
end $$;

create or replace function atum_private.brain_embedding_reconcile_release(
  p_operation uuid,p_reason text
) returns jsonb language plpgsql security definer set search_path='' as $$
declare
  probe atum_private.brain_embedding_operations%rowtype;
  o atum_private.brain_embedding_operations%rowtype;
  control atum_private.brain_memory_control%rowtype;
  c atum_private.brain_embedding_capabilities%rowtype;
  h_state text;
begin
  if p_reason is null or length(p_reason) not between 1 and 80 then
    perform atum_private.brain_embedding_fail('brain_embedding_invalid');
  end if;
  select * into probe from atum_private.brain_embedding_operations where id=p_operation;
  if not found then perform atum_private.brain_embedding_fail('brain_embedding_not_found'); end if;
  select * into control from atum_private.brain_memory_control where owner=probe.owner for share;
  select * into c from atum_private.brain_embedding_capabilities
    where capability_sha256=probe.capability_sha256 for update;
  select * into o from atum_private.brain_embedding_operations where id=p_operation for update;
  if o.state='released' then return atum_private.brain_embedding_snapshot(o.id); end if;
  if o.state<>'reconciliation-pending' or o.reconcile_after>pg_catalog.clock_timestamp() then
    perform atum_private.brain_embedding_fail('brain_embedding_reconcile_not_due');
  end if;
  select state into h_state from ledger.holds where id=o.hold_id for update;
  if h_state='open' then
    perform ledger.release(o.hold_id,'brain-embedding:' || o.id::text || ':uncertain-release');
  end if;
  delete from atum_private.brain_embedding_results where operation_id=o.id;
  update atum_private.brain_embedding_operations set
    state='released',suppress_result=true,reconciliation_reason=p_reason,
    charged_micro_protons=0,actual_micro_protons=null,atum_absorbed_micro_protons=null,
    closed_at=pg_catalog.clock_timestamp() where id=o.id;
  update atum_private.brain_embedding_attempts set
    state='released',reason=p_reason,closed_at=pg_catalog.clock_timestamp()
    where operation_id=o.id and attempt=1;
  return atum_private.brain_embedding_snapshot(o.id);
end $$;

commit;
