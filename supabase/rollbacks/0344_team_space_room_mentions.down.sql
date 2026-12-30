begin;
drop function if exists atum.company_room_target_reconciled_v14(uuid,text,uuid,jsonb,jsonb);
drop function if exists atum.company_room_target_plan_v14(uuid,text,uuid,jsonb,bigint);
commit;
