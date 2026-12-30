-- Disposable harness only. Rename rather than drop: retain all data and function
-- bodies; O0 must gate on the six named capabilities, not on migration history.
alter table atum_private.apple_transactions rename to o0_hidden_apple_transactions;
alter table atum_private.apple_sandbox_allowlist rename to o0_hidden_apple_sandbox_allowlist;
alter function ledger.topup_apple(uuid,bigint,text,text) rename to o0_hidden_topup_apple;
alter function ledger.grant_apple_sandbox(uuid,bigint,text,text) rename to o0_hidden_grant_apple_sandbox;
create table public.o0_hidden_apple_sources as select * from ledger.system_accounts where name in ('topup_apple','topup_apple_sandbox');
delete from ledger.system_accounts where name in ('topup_apple','topup_apple_sandbox');
