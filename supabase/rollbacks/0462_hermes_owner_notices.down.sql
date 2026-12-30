begin;
do $$ begin if exists(select 1 from atum_private.hermes_owner_notices) then raise exception '0462 rollback refused: owner notice evidence exists'; end if; end $$;
drop function atum.host_owner_notice_ack(uuid,uuid,text,uuid,uuid,uuid,text),atum.host_owner_notice(uuid,uuid,text,uuid,uuid,text),atum.hermes_wallet_notice(text,boolean);
drop table atum_private.hermes_owner_notices;
commit;
