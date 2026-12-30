\ir 0465_hermes_chats.seed.sql
insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state)
 values(repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,'owner',current_setting('ch.owner')::uuid,'{}');
-- The historical 0517 backfill runs against its original digest, before 0607.
insert into atum_private.chat_key_policy_attestations(key_hash,digest,attested_at,status)
 values(repeat('a',64),'3f1bce8ed543237303cfa3d535296695dd55722d027fb85cccb16255e4af97a9',clock_timestamp()-interval '1 day','ok');
insert into atum_private.google_agent_latches(agent,owner,source,latched_at,request_id)
 values(current_setting('ch.agent')::uuid,current_setting('ch.owner')::uuid,'token',now(),gen_random_uuid());
insert into atum_private.google_model_routes values(repeat('d',64),'http://127.0.0.1:18793/v1',array['test_protected'],true);
insert into atum_private.agent_runtime_google_fences
 select agent,owner,generation,computer,incarnation,image,repeat('d',64),'http://127.0.0.1:18793/v1',true,true,clock_timestamp()-interval '1 day'
 from atum_private.agent_runtime where agent=current_setting('ch.agent')::uuid;
