-- Full-chain regression suite, run through scripts/run-model-policy-pgtap.sh.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(1);
insert into atum.principals(id,kind,state) values
 ('00000000-0000-0000-0000-000000000001','human','active'),
 ('00000000-0000-0000-0000-000000000002','agent','active');
insert into atum_private.agent_runtime(owner,agent,runtime,state,computer) values('00000000-0000-0000-0000-000000000001','00000000-0000-0000-0000-000000000002','hermes','active','53400000-0000-4000-8000-000000000003');
do $$ declare c jsonb; cid uuid; cap bigint; k text:=repeat('e',64); begin
 c:=atum.guest_contact_set('00000000-0000-0000-0000-000000000001','00000000-0000-0000-0000-000000000002','@guest:test','!guest:test',true,1000000);
 cid:=(c->>'id')::uuid;
 insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state,purpose) values(k,'00000000-0000-0000-0000-000000000001','00000000-0000-0000-0000-000000000002','guest',cid,'{"final":false}','chat');
 -- Owner's chat key coexists; a guest never borrows that key.
 insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state,purpose) values(repeat('d',64),'00000000-0000-0000-0000-000000000001','00000000-0000-0000-0000-000000000002','owner','00000000-0000-0000-0000-000000000001','{"final":false}','chat');
 cap:=atum.guest_usage_ceiling((c->>'owner')::uuid,(c->>'agent')::uuid,cid,k);
 if cap is not null then raise exception 'missing month baseline must refuse'; end if;
 insert into atum_private.guest_key_months values(k,date_trunc('month',clock_timestamp() at time zone 'UTC')::date,300000);
 cap:=atum.guest_usage_ceiling((c->>'owner')::uuid,(c->>'agent')::uuid,cid,k);
 if cap is distinct from 1300000 then raise exception 'monthly cap incorrect'; end if;
 insert into atum_private.guest_events(agent,room,event,contact,revision)
 values((c->>'agent')::uuid,'!guest:test','$retry',cid,1) on conflict do nothing;
 if (select state from atum_private.guest_events where event='$retry') <> 'reserved' then raise exception 'reservation state'; end if;
 update atum_private.guest_events set state='running',lease_until=clock_timestamp()+interval '150 seconds' where event='$retry';
 update atum_private.guest_events set state='completed',result='PONG',publication='{"kind":"reply","room":"!guest:test","event":"$retry"}' where event='$retry';
 -- Replay of intake cannot replace a recoverable result or its publication intent.
 insert into atum_private.guest_events(agent,room,event,contact,revision)
 values((c->>'agent')::uuid,'!guest:test','$retry',cid,1) on conflict do nothing;
 if not exists(select 1 from atum_private.guest_events where event='$retry' and state='completed' and result='PONG' and publication->>'kind'='reply') then raise exception 'completed result lost'; end if;
 update atum_private.guest_events set state='delivered' where event='$retry';
 perform atum.guest_contact_set((c->>'owner')::uuid,(c->>'agent')::uuid,'@guest:test','!guest:test',false,1000000);
 if atum.guest_usage_ceiling((c->>'owner')::uuid,(c->>'agent')::uuid,cid,k) is not null then raise exception 'revoked contact funded'; end if;
 if (select revision from atum_private.guest_contacts where id=cid)<>2 then raise exception 'revision not advanced'; end if;
 begin
 perform atum.guest_contact_set('00000000-0000-0000-0000-000000000002',(c->>'agent')::uuid,'@guest:test','!guest:test',true,1000000);
 raise exception 'wrong owner admitted';
 exception when raise_exception then if sqlerrm<>'matrix_denied' then raise; end if; end;
 if jsonb_array_length(atum.guest_contact_list((c->>'owner')::uuid,(c->>'agent')::uuid))<>1 then raise exception 'owner list lost contact'; end if;
 update atum_private.agent_runtime set state='moving',handover=gen_random_uuid(),target_runtime='controller' where agent=(c->>'agent')::uuid;
 perform atum.guest_contact_set((c->>'owner')::uuid,(c->>'agent')::uuid,'@guest:test','!guest:test',false,1000000);
 if has_function_privilege('authenticated','atum.guest_contact_set(uuid,uuid,text,text,boolean,bigint)','EXECUTE') then raise exception 'guest can set own grant'; end if;
end $$;
select pass('guest contacts, monthly caps, replay, revocation and service-only authority');
select * from finish();
rollback;
