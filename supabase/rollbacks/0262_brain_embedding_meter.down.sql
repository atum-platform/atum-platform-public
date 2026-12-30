-- 0262 contains financial and body-free provider evidence. Routine rollback may
-- remove it only before any capability/operation was accepted.
begin;
do $$
begin
  if exists(select 1 from atum_private.brain_embedding_capabilities)
     or exists(select 1 from atum_private.brain_embedding_operations) then
    raise exception '0262 rollback refused: durable embedding authority/evidence exists';
  end if;
end $$;

drop trigger brain_embedding_control_cancel on atum_private.brain_memory_control;
drop function atum_private.brain_embedding_control_cancel();
drop function atum_private.brain_embedding_capability_revoke(text,text);
drop function atum_private.brain_embedding_result_ack(uuid,text,text);
drop function atum_private.brain_embedding_reconcile_release(uuid,text);
drop function atum_private.brain_embedding_mark_ambiguous(uuid,text,text,text,text);
drop function atum_private.brain_embedding_clean_rejection(uuid,text,integer,text);
drop function atum_private.brain_embedding_result_for_publish(uuid,text);
drop function atum_private.brain_embedding_record_evidence(uuid,text,text,text,integer,integer,numeric,text,jsonb);
drop function atum_private.brain_embedding_mark_dispatched(uuid,text);
drop function atum_private.brain_embedding_admit(text,text,text[],integer,integer,bigint,text,text,text,integer,text,numeric,text,integer,integer);
drop function atum_private.brain_embedding_capability_bind(uuid,text,text,bigint,text,text,text,text,text,bigint,timestamptz);
drop function atum_private.brain_embedding_snapshot(uuid);
drop function atum_private.brain_embedding_sha256(text);
drop function atum_private.brain_embedding_fail(text);
drop table atum_private.brain_embedding_results;
drop table atum_private.brain_embedding_attempts;
drop table atum_private.brain_embedding_item_claims;
drop table atum_private.brain_embedding_operations;
drop table atum_private.brain_embedding_capabilities;
revoke usage on schema atum_private from ledger_service;

-- Restore 0143's exact generic sweep semantics. No embedding rows can exist at
-- this point, so returning to the generic functions cannot orphan a protected hold.
create or replace function ledger.release_stale_holds(p_older_than interval,p_limit integer)
returns integer language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  h ledger.holds;
  n integer := 0;
begin
  if p_older_than is null or p_older_than < interval '5 minutes' then
    perform ledger._fail('ledger_invalid_argument');
  end if;
  for h in
    select * from ledger.holds
    where state='open' and created_at<now()-p_older_than
    order by created_at limit least(greatest(coalesce(p_limit,100),1),1000)
    for update skip locked
  loop
    perform ledger._release(h,gen_random_uuid(),'stale:' || h.id::text,
      ledger._fingerprint(jsonb_build_array('release',h.id)));
    n := n+1;
  end loop;
  return n;
end $$;

create or replace function ledger.settle_stale_usage_hold(p_older_than interval)
returns uuid language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  h ledger.holds;
begin
  if p_older_than is null or p_older_than < interval '5 minutes' then
    perform ledger._fail('ledger_invalid_argument');
  end if;
  for h in
    select * from ledger.holds
    where state='open' and purpose='usage' and created_at<now()-p_older_than
    order by created_at limit 20
    for update skip locked
  loop
    begin
      perform ledger.settle_usage(h.id,h.amount,'stale-settle:' || h.id::text);
      return h.id;
    exception when others then
      continue;
    end;
  end loop;
  return null;
end $$;
commit;
