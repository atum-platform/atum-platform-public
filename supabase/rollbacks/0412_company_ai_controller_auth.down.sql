-- Restores pre-0412 API permissions; reopens the audited boundary. Maintenance only.
begin;
drop function atum.company_funding_reserve_v2(uuid,bigint,integer,uuid,text);
grant execute on function atum.company_funding_reserve_v2(uuid,bigint,integer) to service_role;
drop function atum.company_funding_check_v2(uuid,uuid,text);
grant execute on function atum.company_funding_check_v2(uuid) to service_role;
drop function atum.company_funding_settle_v2(uuid,jsonb,integer,text,uuid,text);
grant execute on function atum.company_funding_settle_v2(uuid,jsonb,integer,text) to service_role;
drop function atum.company_ai_publish_check(uuid,uuid,text,bigint,uuid,text);
grant execute on function atum.company_ai_publish_check(uuid,uuid,text,bigint) to service_role;
drop function atum_private.company_ai_controller_run_assert_0412(uuid,text,uuid);
notify pgrst,'reload schema';
commit;
