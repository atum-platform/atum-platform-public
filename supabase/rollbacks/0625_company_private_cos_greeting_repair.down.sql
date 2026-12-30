-- Rollback for 0625_company_private_cos_greeting_repair.sql. Route the Shell back to
-- atum.company_private_cos_controller for `greeting` and `published` before running this.
-- The legacy controller, its receipts and every greeting state are untouched by 0625, so
-- nothing else is restored. A claim receipt refreshed by 0625 replays as it did before 0625.
begin;
set local lock_timeout='10s';
drop function if exists atum.company_private_cos_greeting_claim(uuid,text,uuid,jsonb);
drop function if exists atum.company_private_cos_greeting_published(uuid,text,uuid,jsonb,jsonb);
alter table atum_private.company_private_cos_greetings drop column if exists device;
commit;
