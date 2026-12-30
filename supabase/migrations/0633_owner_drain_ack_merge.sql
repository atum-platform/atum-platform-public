-- S2b (resume queue R2, 2026-12-12): merge host resume acknowledgements per agent
-- so that a late `pending` can no longer erase a reported failure.
--
-- Replaces only atum.host_drain_ack from 0463, with two edits and nothing else:
--
--   1. Per agent, a resume-phase `pending` report never replaces a stored `failed`.
--      The order is pending, then failed, then resumed or stale. A report only moves
--      an agent forward; resumed/stale/drained stay final exactly as in 0463.
--   2. Per host row, an overall resume `pending` never replaces a stored overall
--      `failed`. A stored `resumed` stays final exactly as in 0463.
--
-- Everything else is 0463 verbatim: signature, security definer, search_path, binding
-- and shape validation, the drain phase (including drain-phase regression from
-- `failed` to `pending`, which is out of scope here), the stale/failed drain release,
-- and the refusal of overall `resumed` until every frozen binding is `resumed` or
-- `stale`, which now runs against the merged reports. A genuine sibling recovery
-- (`resumed` beside a late `pending`) is kept; 0463 kept it too but lost the other
-- agent's failure, and the reviewed draft discarded the whole report.
--
-- host_drain_poll, host_drain_status, host_drain_request, the tables and every row are
-- unchanged. No row is repaired: a failure already overwritten under 0463 stays
-- `pending`, which is true (not confirmed). This migration sends nothing, grants no
-- authority and changes no wire field. `create or replace` keeps every existing ACL,
-- including the operator-provisioned atum_host_bridge grant (deploy/activation).
--
-- The guard refuses unless the installed body is exactly 0463's (or already this one),
-- so a concurrent lane's replacement is never silently overwritten.
begin;
set local lock_timeout = '5s';

do $guard$
declare v_md5 text;
begin
  select md5(prosrc) into v_md5 from pg_catalog.pg_proc
  where oid = to_regprocedure('atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text)');
  if v_md5 is null or v_md5 not in ('20cf2b736131812713aa216abf8ac968','f535014b30eae42c46bf89ed3f05bddf') then
    raise exception '0633 refused: atum.host_drain_ack is not the 0463 body (md5 %)', v_md5;
  end if;
end $guard$;

create or replace function atum.host_drain_ack(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid,p_request uuid,p_phase text,p_agents jsonb,p_overall text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare h atum_private.owner_drain_hosts; r atum_private.owner_drains; a jsonb; b jsonb; reports jsonb; stale boolean:=false;
begin
 perform atum.agent_runtime_host_snapshot(p_computer,p_incarnation,p_digest);
 perform atum.host_drain_status(p_owner,p_request);
 select * into strict r from atum_private.owner_drains where owner=p_owner and request=p_request for update;
 select * into strict h from atum_private.owner_drain_hosts where owner=p_owner and request=p_request and computer=p_computer and incarnation=p_incarnation for update;
 if p_phase not in ('drain','resume') or jsonb_typeof(p_agents)<>'array'
 or (p_phase='drain' and p_overall not in ('pending','drained','failed'))
 or (p_phase='resume' and p_overall not in ('pending','resumed','failed')) then raise exception 'runtime_invalid'; end if;
 if p_phase='resume' and not r.resume_requested then raise exception 'runtime_invalid'; end if;
 reports:=case when p_phase='drain' then h.drain_reports else h.resume_reports end;
 for a in select value from jsonb_array_elements(p_agents) loop
  select value into b from jsonb_array_elements(h.bindings) where value->>'agent'=a->>'agent' and value->'generation'=a->'generation';
  if b is null or (select count(*) from jsonb_object_keys(a))<>3 or a->>'state' is null
    or (p_phase='drain' and a->>'state' not in ('pending','drained','failed','stale'))
    or (p_phase='resume' and a->>'state' not in ('pending','resumed','failed','stale')) then raise exception 'runtime_binding_invalid'; end if;
  if p_phase='drain' and a->>'state'='drained' and not exists(select 1 from atum_private.agent_runtime
    where owner=p_owner and agent=(a->>'agent')::uuid and generation=(a->>'generation')::bigint
    and computer=p_computer and incarnation=p_incarnation and runtime='hermes' and state='active') then stale:=true; end if;
  if a->>'state' in ('failed','stale') then stale:=true; end if;
  -- Completed per-agent acknowledgements never regress on a delayed retry.
  if coalesce(reports->(a->>'agent')->>'state','') not in ('drained','resumed','stale')
   and not (p_phase='resume' and a->>'state'='pending' and coalesce(reports->(a->>'agent')->>'state','')='failed')
  then reports:=reports||jsonb_build_object(a->>'agent',a); end if;
 end loop;
 if p_overall in ('drained','resumed') and exists(select 1 from jsonb_array_elements(h.bindings) e
   where coalesce(reports->(e->>'agent')->>'state','') not in (p_overall,case when p_phase='resume' then 'stale' else p_overall end)) then raise exception 'runtime_invalid'; end if;
 if p_phase='drain' then
  update atum_private.owner_drain_hosts set drain_reports=reports,drain_state=case when drain_state='drained' then drain_state else p_overall end
  where owner=p_owner and request=p_request and computer=p_computer and incarnation=p_incarnation;
  if stale or p_overall='failed' then
   update atum_private.owner_drains set state=case when state='pending' then 'failed' else state end,resume_requested=true where owner=p_owner and request=p_request;
  elsif r.state='pending' and not exists(select 1 from atum_private.owner_drain_hosts where owner=p_owner and request=p_request and drain_state<>'drained') then
   update atum_private.owner_drains set state='drained' where owner=p_owner and request=p_request;
  end if;
 else
  update atum_private.owner_drain_hosts set resume_reports=reports,resume_state=case when resume_state='resumed' or (resume_state='failed' and p_overall='pending') then resume_state else p_overall end
  where owner=p_owner and request=p_request and computer=p_computer and incarnation=p_incarnation;
 end if;
 return atum.host_drain_status(p_owner,p_request);
end $$;
revoke all on function atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text) from public,anon,authenticated;
grant execute on function atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text) to service_role;
commit;
