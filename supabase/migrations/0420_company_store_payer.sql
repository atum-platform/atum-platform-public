begin;
do $$ begin
 if md5((select prosrc from pg_proc where oid='ledger.hold(uuid,bigint,text,text)'::regprocedure))
   <> '238b0bb92d71cf107dfb3c9169d20d93' then
  raise exception '0420 apply refused: ledger.hold differs from verified 0167 body';
 end if;
 if md5((select prosrc from pg_proc where oid='ledger.charge(uuid,bigint,text,text,text)'::regprocedure)) <> 'b7f442d3374a97a529a782d9f86baa3b' then
  raise exception '0420 apply refused: ledger.charge differs from 0393';
 end if;
end $$;
create table atum_private.company_store_predecessor as
 select pg_get_functiondef('ledger.hold(uuid,bigint,text,text)'::regprocedure) as definition;
revoke all on atum_private.company_store_predecessor from public,anon,authenticated,service_role,ledger_service;

-- Workspace -> principal -> ledger account locks, matching 0390/0392 retirement/funding.
-- Usage remains human-only here; company usage has its existing admission path.
create or replace function ledger.hold(p_principal uuid,p_amount bigint,p_purpose text,p_key text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
 r jsonb;
 a ledger.principal_accounts;
begin
 if p_amount is null or p_amount<=0 or p_purpose is null or p_purpose not in ('usage','purchase') then
  perform ledger._fail('ledger_invalid_argument');
 end if;
 r:=ledger._replay('hold',p_key,ledger._fingerprint(jsonb_build_array('hold',p_principal,p_amount,p_purpose)));
 if r is not null then return r;
 end if;
 if p_purpose='purchase' and exists(select 1 from atum.principals where id=p_principal and kind='organization') then
  perform 1 from atum_private.company_workspaces w join atum.principals p on p.id=w.principal
   where w.principal=p_principal and w.retired_at is null and p.kind='organization' and p.state='active'
   for share of w,p;
  if not found then perform ledger._fail('ledger_insufficient_protons');
 end if;
  a:=atum_private.company_ledger_accounts(p_principal);
 else
  a:=ledger._accounts(p_principal);
 end if;
 return ledger._hold(p_principal,p_amount,p_purpose,p_key,a);
end $$;

create table atum_private.company_store_actions (
 company uuid not null references atum_private.company_workspaces(principal),
 request uuid not null, actor uuid not null references atum.principals(id),
 role text not null check(role in ('owner','admin')), intent jsonb not null,
 action text not null check(action in ('hire','buy','renew','cancel')),
 agent uuid not null references atum.matrix_agents(principal),
 purchase uuid unique, entitlement uuid, amount bigint check(amount>=0), result jsonb,
 created_at timestamptz not null default clock_timestamp(), primary key(company,request)
);
alter table atum_private.company_store_actions enable row level security;
revoke all on atum_private.company_store_actions from public,anon,authenticated,service_role,ledger_service;

create function atum.company_store_authorize(p_actor uuid,p_company uuid,p_write boolean) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r text;
begin
 perform 1 from atum_private.company_workspaces w join atum.principals p on p.id=w.principal
  where w.principal=p_company and w.retired_at is null and p.state='active' and p.kind='organization'
  for share of w,p;
 if not found then
  raise exception 'matrix_denied';
 end if;
 r:=atum_private.company_role_v13(p_actor,p_company);
 if p_write is null or (p_write and r not in ('owner','admin')) then
  raise exception 'matrix_denied';
 end if;
 return jsonb_build_object('canAct',r in ('owner','admin'),'role',r);
end $$;

-- S3 replaces this concrete delivery seam with the hired-agent identity/outbox path.
-- Until then nothing can be sold, including skills to a CoS without native hydration.
create function atum_private.company_store_target(p_company uuid,p_intent jsonb) returns uuid
language sql set search_path=pg_catalog,pg_temp as $$ select null::uuid $$;

create function atum.company_store_begin(p_actor uuid,p_company uuid,p_key uuid,p_intent jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare auth jsonb; prior atum_private.company_store_actions; v_agent uuid;
begin
 auth:=atum.company_store_authorize(p_actor,p_company,true);
 if p_key is null or p_intent is null or jsonb_typeof(p_intent)<>'object'
  or not(p_intent ?& array['offerId','offerVersion','target'])
  or p_intent-array['offerId','offerVersion','target','consentRenewal']<>'{}'::jsonb then
  raise exception 'matrix_invalid';
 end if;
 perform pg_advisory_xact_lock(hashtextextended('company-store:'||p_company||':'||p_key,420));
 select * into prior from atum_private.company_store_actions where company=p_company and request=p_key;
 if found then
  if prior.actor<>p_actor or prior.intent<>p_intent then
  raise exception 'matrix_request_conflict' using errcode='PT409';
 end if;
  return jsonb_build_object('agentId',prior.agent,'result',prior.result);
 end if;
 v_agent:=atum_private.company_store_target(p_company,p_intent);
 if v_agent is null then return jsonb_build_object('outcome','refused','code','offer_unavailable');
 end if;
 if not exists(select 1 from atum.matrix_agents a where a.principal=v_agent and a.owner=p_company) then
  raise exception 'matrix_denied';
 end if;
 insert into atum_private.company_store_actions(company,request,actor,role,intent,action,agent)
 values(p_company,p_key,p_actor,auth->>'role',p_intent,
 case when p_intent->'target' ? 'hire' then 'hire'
 when exists(select 1 from atum_private.company_store_actions a where a.company=p_company and a.agent=v_agent and a.intent->>'offerId'=p_intent->>'offerId' and a.action in ('hire',
  'renew') and a.result is not null) then 'renew'
 else 'buy' end,v_agent);
 return jsonb_build_object('agentId',v_agent,'result',null);
end $$;

create function atum.company_store_finish(p_actor uuid,p_company uuid,p_key uuid,p_result jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
 prior atum_private.company_store_actions;
 v_purchase jsonb;
 ent jsonb;
begin
 -- Service-only recording of an already-authorized action survives role changes.
 select * into prior from atum_private.company_store_actions
 where company=p_company and request=p_key for update;
 if not found then
  raise exception 'matrix_denied';
 end if;
 if prior.purchase is not null and prior.purchase is distinct from
    (p_result#>>'{purchase,id}')::uuid then
  raise exception 'matrix_request_conflict' using errcode='PT409';
 end if;
 v_purchase:=p_result->'purchase'; ent:=p_result->'entitlement';
 if p_result->>'outcome'='purchased' then
  if (v_purchase->>'idempotencyKey')::uuid is distinct from p_key
   or v_purchase->>'offerId' is distinct from prior.intent->>'offerId'
   or v_purchase->'offerVersion' is distinct from prior.intent->'offerVersion'
   or (v_purchase->>'assistantId')::uuid is distinct from prior.agent then
  raise exception 'matrix_invalid';
 end if;
 elsif p_result->>'outcome' is distinct from 'already_owned' then
  raise exception 'matrix_invalid';
 end if;
 if ent is not null and ent<>'null'::jsonb and (ent->>'assistantId')::uuid is distinct from prior.agent then
  raise exception 'matrix_denied';
 end if;
 if prior.entitlement is not null and (ent->>'id')::uuid is not null
   and prior.entitlement <> (ent->>'id')::uuid then
  raise exception 'matrix_request_conflict' using errcode='PT409';
 end if;
 -- Marketplace snapshots can arrive out of order. Keep the whole newer result,
 -- including cancellation, when an earlier delivery snapshot is replayed.
 if array_position(array['paid','delivery_pending','granted','completed','reversed'],
     prior.result#>>'{purchase,state}') >
    array_position(array['paid','delivery_pending','granted','completed','reversed'],
     v_purchase->>'state') then
  return prior.result;
 end if;
 -- A later entitlement-free snapshot must not erase known delivery metadata.
 if prior.entitlement is not null and (ent->>'id') is null then
  p_result := jsonb_set(p_result,'{entitlement}',prior.result->'entitlement');
 end if;
 update atum_private.company_store_actions set result=p_result,purchase=(v_purchase->>'id')::uuid,
  entitlement=coalesce((ent->>'id')::uuid,prior.entitlement),amount=(v_purchase->>'amountMicroProtons')::bigint
 where company=p_company and request=p_key;
 return p_result;
end $$;

create function atum.company_store_receipts(p_actor uuid,p_company uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 perform atum.company_store_authorize(p_actor,p_company,true);
 return jsonb_build_object('receipts',coalesce((select jsonb_agg(jsonb_build_object(
  'actor',actor,'role',role,'action',action,'agentId',agent,'purchaseId',purchase,
  'offerId',intent->>'offerId','itemId',result#>>'{purchase,itemId}',
  'entitlementId',entitlement,'amountMicroProtons',amount,'createdAt',created_at) order by created_at desc)
  from (select * from atum_private.company_store_actions where company=p_company and result is not null order by created_at desc limit 50) s),
  '[]'::jsonb));
end $$;
create function atum.company_store_shortfall(p_actor uuid,p_company uuid,p_amount bigint) returns bigint
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 perform atum.company_store_authorize(p_actor,p_company,true);
 if p_amount is null or p_amount<0 then
  raise exception 'matrix_invalid';
 end if;
 return greatest(0,p_amount-(atum_private.company_wallet_balances_v2(p_company)->>'available')::bigint);
end $$;
create function atum.company_store_cancel_record(p_actor uuid,p_company uuid,
  p_entitlement uuid,p_agent uuid,p_role text) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 -- Shell verifies current authority and company inventory before Marketplace cancel.
 -- Role is caller-attested by service_role, not inherited from the purchaser.
 -- This audit must survive a role change during that external call.
 if p_role is null or p_role not in ('owner','admin') or p_agent is null
   or not exists(select 1 from atum.matrix_agents m
     where m.principal=p_agent and m.owner=p_company) then
  raise exception 'matrix_denied';
 end if;
 perform pg_advisory_xact_lock(hashtextextended('company-store-cancel:'||p_company||':'||p_entitlement,420));
 if exists(select 1 from atum_private.company_store_actions
   where company=p_company and entitlement=p_entitlement and action='cancel') then return;
 end if;
 insert into atum_private.company_store_actions(company,request,actor,role,intent,action,agent,entitlement,result)
 values(p_company,gen_random_uuid(),p_actor,p_role,
   jsonb_build_object('entitlementId',p_entitlement),'cancel',p_agent,p_entitlement,'{}'::jsonb);
end $$;
revoke all on function atum_private.company_store_target(uuid,jsonb),
 atum.company_store_authorize(uuid,uuid,boolean),atum.company_store_begin(uuid,uuid,uuid,jsonb),
 atum.company_store_finish(uuid,uuid,uuid,jsonb),atum.company_store_receipts(uuid,uuid),
 atum.company_store_shortfall(uuid,uuid,bigint),atum.company_store_cancel_record(uuid,uuid,uuid,uuid,text)
 from public,anon,authenticated,service_role,ledger_service;
grant execute on function atum.company_store_authorize(uuid,uuid,boolean),
  atum.company_store_begin(uuid,uuid,uuid,jsonb),
 atum.company_store_finish(uuid,uuid,uuid,jsonb),atum.company_store_receipts(uuid,uuid),
 atum.company_store_shortfall(uuid,uuid,bigint),atum.company_store_cancel_record(uuid,
  uuid,uuid,uuid,text) to service_role;
-- Concrete dark runtime seam, replaced by S3's hired-agent roster and delivery authority.
create function atum.company_store_runtime(p_actor uuid,p_company uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 perform atum.company_store_authorize(p_actor,p_company,false);
 return '{"kinds":[],"agents":[]}'::jsonb;
end $$;
create function atum.company_store_recover(p_actor uuid,p_company uuid,p_purchase uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.company_store_actions;
begin
 perform atum.company_store_authorize(p_actor,p_company,true);
 select * into r from atum_private.company_store_actions where company=p_company and purchase=p_purchase;
 if not found then
  raise exception 'matrix_denied';
 end if;
 return jsonb_build_object('requestId',r.request,'agentId',r.agent);
end $$;
revoke all on function atum.company_store_runtime(uuid,uuid),atum.company_store_recover(uuid,uuid,uuid)
 from public,anon,authenticated,service_role,ledger_service;
grant execute on function atum.company_store_runtime(uuid,uuid),atum.company_store_recover(uuid,
  uuid,uuid) to service_role;
commit;
