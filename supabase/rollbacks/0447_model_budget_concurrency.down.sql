begin;
set local lock_timeout='10s';
do $$ begin
 if (select md5(prosrc) from pg_proc where oid='atum.cloud_admission_model_reserve(uuid,text,text,bigint)'::regprocedure) is distinct from '515649d9b41d103d7fa6870287b3c69e'
 or (select md5(prosrc) from pg_proc where oid='atum_private.cloud_admission_close(atum.cloud_admission_reservations,text,text,bigint,integer)'::regprocedure) is distinct from '2cceda3734922cca7dd32537fa34bf95'
 or (select md5(prosrc) from pg_proc where oid='atum_private.company_funding_close_0323(atum.cloud_admission_reservations,text,text,bigint,integer)'::regprocedure) is distinct from 'a9db2685be82114d97e657aeb5943647'
 or (select md5(prosrc) from pg_proc where oid='atum_private.cloud_requeue_credit(uuid)'::regprocedure) is distinct from '221ad79e50cb1d31d73e45e0afb8fd4e'
 or (select md5(prosrc) from pg_proc where oid='atum_private.company_funding_usage_0395(uuid,uuid)'::regprocedure) is distinct from '2924099e8984b7482eef8ebce0bbebf9'
 or (select md5(prosrc) from pg_proc where oid='atum_private.model_budget_settle_0447(uuid,bigint,text)'::regprocedure) is distinct from '03a467cb1bbd0636a97269847015cd65'
 or (select md5(prosrc) from pg_proc where oid='atum_private.cloud_admission_close_legacy_0447(atum.cloud_admission_reservations,text,text,bigint,integer)'::regprocedure) is distinct from '298e652b225ee9643b905960316e1192'
 or (select md5(prosrc) from pg_proc where oid='atum.company_funding_settle_v2(uuid,jsonb,integer,text)'::regprocedure) is distinct from '8df03111705ebc6d3730e3935a65096e'
 or (select md5(prosrc) from pg_proc where oid='atum_private.model_budget_top_up_0447(uuid,bigint,text)'::regprocedure) is distinct from 'a5ec1ca9604c294b7b066c48895579fc'
 or (select md5(prosrc) from pg_proc where oid='atum_private.cloud_admission_releasable(uuid,text,uuid)'::regprocedure) is distinct from '27cf3fca1d356725cab73ba25a5f014f' then raise exception '0447 rollback refused: successor drift'; end if;
 if exists(select 1 from atum_private.model_budget_growth_0447) then raise exception '0447 rollback refused: growth evidence exists'; end if;
end $$;
drop function atum.cloud_admission_model_reserve(uuid,text,text,bigint);
alter function atum_private.cloud_admission_model_reserve_pre_0447(uuid,text,text,bigint) rename to cloud_admission_model_reserve;
alter function atum_private.cloud_admission_model_reserve(uuid,text,text,bigint) set schema atum;
grant execute on function atum.cloud_admission_model_reserve(uuid,text,text,bigint) to service_role,ledger_service;
drop function atum_private.cloud_admission_close(atum.cloud_admission_reservations,text,text,bigint,integer);
alter function atum_private.cloud_admission_close_pre_0447(atum.cloud_admission_reservations,text,text,bigint,integer) rename to cloud_admission_close;
drop function atum_private.company_funding_close_0323(atum.cloud_admission_reservations,text,text,bigint,integer);
alter function atum_private.company_funding_close_0323_pre_0447(atum.cloud_admission_reservations,text,text,bigint,integer) rename to company_funding_close_0323;
drop function atum_private.cloud_requeue_credit(uuid);
alter function atum_private.cloud_requeue_credit_pre_0447(uuid) rename to cloud_requeue_credit;
drop function atum_private.cloud_admission_close_legacy_0447(atum.cloud_admission_reservations,text,text,bigint,integer);
drop function atum_private.model_budget_settle_0447(uuid,bigint,text);
drop function atum_private.company_funding_usage_0395(uuid,uuid);
alter function atum_private.company_funding_usage_0395_pre_0447(uuid,uuid) rename to company_funding_usage_0395;
drop function atum.company_funding_settle_v2(uuid,jsonb,integer,text);
alter function atum_private.company_funding_settle_v2_pre_0447(uuid,jsonb,integer,text) rename to company_funding_settle_v2;
alter function atum_private.company_funding_settle_v2(uuid,jsonb,integer,text) set schema atum;
drop function atum_private.cloud_admission_releasable(uuid,text,uuid);
alter function atum_private.cloud_admission_releasable_pre_0447(uuid,text,uuid) rename to cloud_admission_releasable;
drop function atum_private.model_budget_top_up_0447(uuid,bigint,text);
drop table atum_private.model_budget_growth_0447;
commit;
