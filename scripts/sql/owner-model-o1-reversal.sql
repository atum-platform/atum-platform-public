insert into atum.principals(id,kind) values('44600000-0000-4000-8000-000000000001','human');
insert into atum_private.agent_management_proposals(owner,owner_kind,requester,visibility,operation,intent,request_id,created_at,expires_at)
 values('44600000-0000-4000-8000-000000000001','person','44600000-0000-4000-8000-000000000001',
 'requester','create','{"displayName":"Reversal fixture"}',gen_random_uuid(),'2026-11-11T00:00:00Z','2026-11-12T00:00:00Z');
insert into atum.principals(id,kind) values('44600000-0000-4000-8000-000000000002','agent');
insert into atum_private.agent_management_log(owner,person,operation,target,charged_micro_protons)
 values('44600000-0000-4000-8000-000000000001','44600000-0000-4000-8000-000000000001','fixture',
 '44600000-0000-4000-8000-000000000002',0);
insert into atum_private.agent_management_origins(person,owner,agent,run_id,log_id)
 select '44600000-0000-4000-8000-000000000001',owner,target,gen_random_uuid(),id from atum_private.agent_management_log;
insert into atum_private.agent_management_actions(owner,request_id,proposal_id,quote,definition_digest,confirmed_by,confirmed_at,expires_at,state)
 select owner,request_id,id,'{"amountMicroProtons":60000000000,"periodDays":30,"policyVersion":"0314/1","renews":true}',repeat('a',64),
 requester,created_at,expires_at,'expired' from atum_private.agent_management_proposals;
create table public.o1_reversal_rows as select jsonb_build_object(
 'proposals',(select jsonb_agg(to_jsonb(p) order by id) from atum_private.agent_management_proposals p),
 'actions',(select jsonb_agg(to_jsonb(a) order by request_id) from atum_private.agent_management_actions a),
 'log',(select jsonb_agg(to_jsonb(l) order by id) from atum_private.agent_management_log l),
 'origins',(select jsonb_agg(to_jsonb(o) order by id) from atum_private.agent_management_origins o)) value;
