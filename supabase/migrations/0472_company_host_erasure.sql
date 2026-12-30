-- S5 host cleanup transport. G12 host enrollment is independent of revoked processes/controllers.
begin;
-- 0404 is deliberately held on production; keep its extension inert there.
do $held_0404$ begin
  if to_regclass('atum_private.company_private_cos_erasure_intents') is null then
    return;
  end if;
-- Assembly predecessor: require the exact 0471 desk admission body.
do $$ begin
 if (select md5(prosrc) from pg_proc where oid=to_regprocedure('atum.host_desk_read_admit(uuid,uuid,text)'))
    is distinct from '9396d960a2723871a9352a7cf1eef7a1' then
  raise exception '0472 predecessor mismatch: expected 0471 host desk admission';
 end if;
end $$;
create table atum_private.company_host_erasure_receipts(
 operation uuid primary key,erasure uuid not null,computer uuid not null,incarnation uuid not null,
 generation bigint not null,agent uuid not null,revision bigint not null,
 witness jsonb not null,canonical text not null,receipt jsonb not null,
 local_ack boolean not null default false,observed_floor timestamptz,
 received_at timestamptz not null default clock_timestamp());
alter table atum_private.company_host_erasure_receipts enable row level security;
revoke all on atum_private.company_host_erasure_receipts from public,anon,authenticated,service_role;

create function atum.company_host_erasure(p_computer uuid,p_incarnation uuid,p_digest text,p_request jsonb,p_canonical text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare w jsonb;inv jsonb;r jsonb;i atum_private.company_private_cos_erasure_intents;
 prior atum_private.company_host_erasure_receipts;op uuid;wop uuid;rev bigint;g bigint;a uuid;floor_time timestamptz;
begin
 -- Lock enrollment until commit. Register/rotation cannot race receipt issuance.
 perform 1 from atum_private.agent_runtime_hosts where computer=p_computer and incarnation=p_incarnation and digest=p_digest for share;
 if not found then raise exception 'matrix_denied' using errcode='42501';end if;
 if (atum_private.json_keys_exact(p_request,array['profile','operationId','effectId','call'])
   and p_request->>'profile'='atum.company-host/1' and atum_private.json_uuid(p_request->'operationId')
   and p_request->'operationId'=p_request->'effectId'
   and atum_private.json_keys_exact(p_request->'call',array['operation','payload'])
   and p_request#>>'{call,operation}' in ('erasure.witness','erasure.local_cleanup')
   and p_request#>>'{call,payload,physicalIncarnation}'=p_incarnation::text
   and atum_private.json_int(p_request#>'{call,payload,inventoryRevision}',1,9007199254740991) is not null) is not true then
   raise exception 'matrix_invalid' using errcode='22023';end if;
 op:=(p_request->>'operationId')::uuid;rev:=(p_request#>>'{call,payload,inventoryRevision}')::bigint;
 if p_request#>>'{call,operation}'='erasure.witness' then
   if not atum_private.json_keys_exact(p_request#>'{call,payload}',array['witness','physicalIncarnation','inventoryRevision']) then
     raise exception 'matrix_invalid' using errcode='22023';end if;
   w:=p_request#>'{call,payload,witness}';wop:=op;
   if (p_canonical::jsonb=w and atum_private.json_keys_exact(w,array['profile','operation_id','scope','runtime','items','complete','issued_at'])
     and w->>'profile'='atum.company-erasure-witness/1' and w->>'operation_id'=op::text
     and atum_private.json_keys_exact(w->'runtime',array['host_id','runtime_generation','agent_id'])
     and w#>>'{runtime,host_id}'=p_computer::text and atum_private.json_uuid(w#>'{runtime,agent_id}')
     and atum_private.json_int(w#>'{runtime,runtime_generation}',1,9007199254740991) is not null
     and jsonb_typeof(w->'complete')='boolean' and jsonb_typeof(w->'items')='array'
     and jsonb_array_length(w->'items')<=10000 and (w->>'issued_at')::timestamptz<=clock_timestamp()) is not true then
     raise exception 'matrix_invalid' using errcode='22023';end if;
 else
   if not atum_private.json_keys_exact(p_request#>'{call,payload}',array['witnessOperationId','physicalIncarnation','inventoryRevision'])
     or not atum_private.json_uuid(p_request#>'{call,payload,witnessOperationId}') or p_canonical is not null then
     raise exception 'matrix_invalid' using errcode='22023';end if;
   wop:=(p_request#>>'{call,payload,witnessOperationId}')::uuid;
   select witness into w from atum_private.company_host_erasure_receipts where operation=wop;
   if not found then raise exception 'matrix_denied' using errcode='42501';end if;
 end if;
 a:=(w#>>'{runtime,agent_id}')::uuid;g:=(w#>>'{runtime,runtime_generation}')::bigint;
 -- Retained G12 history must match the physical host and independently retired D5 intent.
 select intent.* into i from atum_private.company_private_cos_erasure_intents intent
   join atum_private.company_private_cos_pairs pair using(membership_incarnation)
   join atum_private.company_erasure_generations history on history.company=intent.company and history.agent=intent.agent
   where intent.agent=a and intent.company::text=w#>>'{scope,company_id}'
     and history.host=p_computer and history.host_incarnation=p_incarnation and history.generation=g
     and pair.state='retired' and intent.state in ('fenced_pending','verified_complete')
     and w->'scope'=jsonb_build_object('kind','pair','company_id',intent.company,'pair_id',intent.membership_incarnation,'incarnation',pair.membership_epoch)
   for update of intent;
 if not found then raise exception 'matrix_denied' using errcode='42501';end if;
 inv:=i.native_inventory;
 if inv->'sealed' is distinct from 'true'::jsonb or (inv->>'revision')::bigint is distinct from rev then
   raise exception 'matrix_denied' using errcode='42501';end if;
 select value into r from jsonb_array_elements(inv->'runtimes') where value->'runtime'=jsonb_build_object('hostId',p_computer,'agentId',a,'runtimeGeneration',g);
 if r is null then raise exception 'matrix_denied' using errcode='42501';end if;
 select * into prior from atum_private.company_host_erasure_receipts where operation=wop;
 if found and (prior.erasure<>i.erasure_id or prior.computer<>p_computer or prior.incarnation<>p_incarnation
   or prior.revision<>rev or prior.witness<>w or p_canonical is not null and prior.canonical<>p_canonical) then
   raise exception 'matrix_request_conflict' using errcode='PT409';end if;
 if p_request#>>'{call,operation}'='erasure.witness' then
   if prior.operation is not null then return prior.receipt;end if;
   insert into atum_private.company_host_erasure_receipts(operation,erasure,computer,incarnation,generation,agent,revision,witness,canonical,receipt)
     values(op,i.erasure_id,p_computer,p_incarnation,g,a,rev,w,p_canonical,jsonb_build_object(
       'profile','atum.company-erasure-witness/1','operationId',op,
       'witnessDigest',encode(extensions.digest(convert_to(p_canonical,'UTF8'),'sha256'),'hex'),
       'inventoryRevision',rev,'physicalIncarnation',p_incarnation,'localCleanup',true)) returning * into prior;
   return prior.receipt;
 end if;
 -- The native producer separately attests writers fenced + all exact local roots absent.
 -- Require full local coverage for this generation. Pending backups/derived items stay with D5.
 if prior.operation is null or exists(select 1 from jsonb_array_elements(r->'items') target
   where target->>'kind' in ('home','local_snapshot') and not exists(select 1 from jsonb_array_elements(w->'items') obs
     where obs-'state'-'observed_at'=target and obs->>'state' in ('deleted','absent')
       and (obs->>'observed_at')::timestamptz<=(w->>'issued_at')::timestamptz
       and (obs->>'observed_at')::timestamptz>=greatest(i.fenced_at,i.controller_fenced_at,i.local_cleanup_at))) then
   raise exception 'matrix_denied' using errcode='42501';end if;
 select min((value->>'observed_at')::timestamptz) into floor_time from jsonb_array_elements(w->'items')
   where value->>'kind' in ('home','local_snapshot');
 if floor_time is null then raise exception 'matrix_denied' using errcode='42501';end if;
 update atum_private.company_host_erasure_receipts set local_ack=true,observed_floor=floor_time where operation=wop;
 -- All independently inventoried generations must have their own host ACK at this revision.
 if not exists(select 1 from jsonb_array_elements(inv->'runtimes') entry where not exists(
   select 1 from atum_private.company_host_erasure_receipts ack where ack.erasure=i.erasure_id and ack.revision=rev and ack.local_ack
     and entry->'runtime'=jsonb_build_object('hostId',ack.computer,'agentId',ack.agent,'runtimeGeneration',ack.generation))) then
   update atum_private.company_private_cos_erasure_intents set
     controller_fenced_at=coalesce(controller_fenced_at,(select min(observed_floor) from atum_private.company_host_erasure_receipts where erasure=i.erasure_id and revision=rev and local_ack)),
     local_cleanup_at=coalesce(local_cleanup_at,(select min(observed_floor) from atum_private.company_host_erasure_receipts where erasure=i.erasure_id and revision=rev and local_ack)),
     backup_expected_at=coalesce(backup_expected_at,clock_timestamp()+interval '8 days'),next_check_at=clock_timestamp(),updated_at=clock_timestamp()
     where erasure_id=i.erasure_id;
 end if;
 return prior.receipt;
end $$;

create function atum.company_host_erasure_witnesses(p_erasure uuid) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select coalesce(jsonb_agg(jsonb_build_object('witness',r.witness,'receipt',r.receipt) order by r.received_at,r.operation),'[]'::jsonb)
 from (select distinct on (erasure,computer,agent,generation) * from atum_private.company_host_erasure_receipts
   order by erasure,computer,agent,generation,received_at desc,operation desc) r
 join atum_private.company_private_cos_erasure_intents i on i.erasure_id=r.erasure
 join atum_private.agent_runtime_hosts h on h.computer=r.computer and h.incarnation=r.incarnation
 join atum_private.company_erasure_generations g on g.company=i.company and g.agent=r.agent and g.host=r.computer
   and g.generation=r.generation and g.host_incarnation=r.incarnation
 where r.erasure=p_erasure and r.revision=(i.native_inventory->>'revision')::bigint
$$;
revoke all on function atum.company_host_erasure(uuid,uuid,text,jsonb,text),atum.company_host_erasure_witnesses(uuid)
 from public,anon,authenticated,service_role;
grant execute on function atum.company_host_erasure(uuid,uuid,text,jsonb,text),atum.company_host_erasure_witnesses(uuid) to service_role;
end $held_0404$;
commit;
