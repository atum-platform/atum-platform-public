begin;
-- Refuse rollback once money has moved. Receipts must survive a deployed rollback.
do $$
declare
 move_signature constant regprocedure:='ledger._move(uuid,text,text,ledger.transfer_request[])'::regprocedure;
 charge_signature constant regprocedure:='ledger.charge(uuid,bigint,text,text,text)'::regprocedure;
 hermes_kinds constant text:='''usage_email'', ''usage_model'', ''usage_pet'', ''usage_embedding''';
 live_charge text; saved_move text; saved_charge text;
begin
 if exists(select 1 from atum_private.hermes_usage_receipts) then raise exception 'G6 rollback requires empty receipts'; end if;
 lock table atum_private.hermes_usage_predecessors in share row exclusive mode;
 live_charge:=pg_get_functiondef(charge_signature);
 select ddl into saved_move from atum_private.hermes_usage_predecessors where name='move';
 select ddl into saved_charge from atum_private.hermes_usage_predecessors where name='charge';

 -- After 0571 require its reviewed live bodies as well as an exact snapshot
 -- match. A later ledger successor must review and update this guard.
 if to_regclass('atum_private.apple_refund_cycle_events') is not null and (
    (select md5(prosrc) from pg_proc where oid=move_signature)<>'54d2f18578b4060e2326d029fdca535d' or
    (select md5(prosrc) from pg_proc where oid=charge_signature)<>'48501b76fbd0fd93147a3ea271fcfd5a') then
   raise exception 'G6 rollback refused: unexpected Apple debt fence bodies';
 end if;
 if saved_move is distinct from pg_get_functiondef(move_signature) then
   raise exception 'G6 rollback refused: unexpected Hermes move snapshot';
 end if;
 if position(hermes_kinds in live_charge)=0 or saved_charge is distinct from
    replace(live_charge,hermes_kinds,'''usage_email''') then
   raise exception 'G6 rollback refused: unexpected Hermes charge snapshot';
 end if;
 execute (select ddl from atum_private.hermes_usage_predecessors where name='renew_seat');
 execute saved_move;
 execute saved_charge;
 execute (select ddl from atum_private.hermes_usage_predecessors where name='release_stale');
 execute (select ddl from atum_private.hermes_usage_predecessors where name='settle_stale');
 alter table ledger.operations drop constraint operations_kind_check;
 execute 'alter table ledger.operations add constraint operations_kind_check '||(select ddl from atum_private.hermes_usage_predecessors where name='kinds');
end $$;
drop function atum_private.hermes_seat_shortfall(text,uuid);
drop function atum_private.hermes_due_seats(text),atum_private.hermes_renew_seat(text,uuid,integer,bigint);
drop trigger hermes_runtime_finish_guard on atum_private.agent_runtime;
drop function atum_private.hermes_runtime_finish_guard();
drop table atum_private.hermes_consumer_holds,atum_private.hermes_billing_pages;
drop function atum_private.hermes_wallet_lock(uuid);
drop trigger hermes_wallet_changed on ledger.pgledger_accounts;
drop function atum_private.hermes_wallet_changed();
drop table atum_private.hermes_key_writes,atum_private.usage_overruns,atum_private.hermes_usage_receipts,atum_private.hermes_cap_outbox,atum_private.hermes_usage_keys,atum_private.hermes_usage_predecessors;
commit;
