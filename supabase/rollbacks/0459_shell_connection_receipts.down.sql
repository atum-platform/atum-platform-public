-- Operator-only rollback before activation. Retain a DB backup of receipts before rollback:
-- removing receipts can otherwise permit replay of previously completed account mutations.
begin;
drop function atum.shell_connection_mint_claim(uuid,uuid,uuid,uuid,bigint,uuid);
drop function atum.shell_connection_poll(uuid,text,integer);
drop function atum.shell_connection_oauth(text,jsonb,text,uuid);
drop function atum.shell_connection_status(uuid);
drop function atum.shell_connection_receipt(uuid,text,text,text,boolean,uuid,text);
drop table atum_private.shell_connection_mints;
drop table atum_private.shell_connection_polls;
drop table atum_private.shell_connection_receipts;
commit;
