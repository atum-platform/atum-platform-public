-- Test-only enrollment at the native balance boundary, before the first transfer.
-- Every original consumer test keeps its own native setup/results/refusals.
begin;
create temporary table g6_revisions(account text primary key, key_hash text, revision bigint);
create function pg_temp.g6_enroll() returns trigger language plpgsql as $$
declare p uuid; k text; doc jsonb;
begin
 select principal into p from ledger.principal_accounts where old.id in
 (paid,earned,promo,held_paid,held_earned,held_promo) limit 1;
 if p is null then return new; end if;
 k:=md5(p::text)||md5(p::text||':r6');
 doc:=jsonb_build_object('payer',p,'audience_type','owner','audience_scope_id',p,
 'key_hash',k,'wallet',0,'desired_rev',0,'final',false);
 insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state) values(k,p,p,'owner',p,doc) on conflict do nothing;
 insert into g6_revisions values(old.id,k,(select (state->>'desired_rev')::bigint from atum_private.hermes_usage_keys where key_hash=k))
 on conflict(account) do update set revision=excluded.revision;
 return new;
end $$;
create function pg_temp.g6_revision_check() returns trigger language plpgsql as $$
begin
 if exists(select 1 from g6_revisions f join atum_private.hermes_usage_keys k on k.key_hash=f.key_hash
 where f.account=new.id and (k.state->>'desired_rev')::bigint<=f.revision) then
 raise exception 'G6 desired_rev did not advance with native balance'; end if;
 return new;
end $$;
create trigger aaa_g6_fixture_enroll before update of balance on ledger.pgledger_accounts
 for each row when(old.balance is distinct from new.balance) execute function pg_temp.g6_enroll();
create trigger zzz_g6_fixture_verify after update of balance on ledger.pgledger_accounts
 for each row when(old.balance is distinct from new.balance) execute function pg_temp.g6_revision_check();
