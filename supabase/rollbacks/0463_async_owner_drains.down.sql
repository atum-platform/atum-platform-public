begin;
do $$ begin if exists(select 1 from atum_private.owner_drains) then raise exception '0463 rollback refused: durable drain evidence exists'; end if; end $$;
drop function atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text),atum.host_drain_poll(uuid,uuid,text,uuid),atum.host_drain_request(uuid,uuid,jsonb,integer),atum.host_drain_status(uuid,uuid,text);
drop table atum_private.owner_drain_hosts,atum_private.owner_drains;
commit;
