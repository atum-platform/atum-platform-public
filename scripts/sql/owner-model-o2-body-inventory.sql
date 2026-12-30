-- Optional source inventory only; behavioral parity runs in default mode.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
-- Remove only the added eligibility clauses from the replayed successors.
-- Everything else is compared to the actual predecessor captured this run.
create temp table o2_guard_fragments(guarded text,predecessor text);
insert into o2_guard_fragments values
 ($o2$join atum.principals owner_kind on owner_kind.id=g.owner and owner_kind.kind='human'
    join atum.assistants s on$o2$,$o2$join atum.assistants s on$o2$),
 ($o2$from atum.assistants where (owner_principal is null and owner_user_id is not null) or exists(select 1 from atum.principals owner_kind where owner_kind.id=assistants.owner_principal and owner_kind.kind='human')$o2$,$o2$from atum.assistants$o2$),
 ($o2$begin
  if not exists(select 1 from atum.principals where id=new.owner and kind='human') then return new; end if;
$o2$,$o2$begin
$o2$),
 ($o2$  if not exists(select 1 from atum.principals where id=p_owner and kind='human') then raise exception 'matrix_denied' using errcode='42501'; end if;
  perform 1 from atum.matrix_agents$o2$,$o2$  perform 1 from atum.matrix_agents$o2$),
 ($o2$  if not exists(select 1 from atum.principals where id=v_enrollment.owner and kind='human') then raise exception 'matrix_denied'; end if;
  select lifecycle.*$o2$,$o2$  select lifecycle.*$o2$),
 ($o2$  if admitted->>'funding'='company_wallet' or coalesce(admitted->>'grantProfile','') like 'atum.company-%' then raise exception 'matrix_denied' using errcode='42501'; end if;
  select jsonb_build_object('owner'$o2$,$o2$  select jsonb_build_object('owner'$o2$),
 ($o2$select case when exists(select 1 from atum.principals where id=p_owner and kind='human') then atum_private.agent_profiles(p_owner,p_origin,p_input,null,false) else jsonb_build_object('error','denied') end;$o2$,$o2$select atum_private.agent_profiles(p_owner,p_origin,p_input,null,false);$o2$),
 ($o2$  if e.kind not in ('cloud','owner_reader') or not exists(select 1 from atum.principals where id=e.owner and kind='human') then raise exception 'matrix_denied'; end if;
  select * into x$o2$,$o2$  select * into x$o2$),
 ($o2$where e.kind in ('cloud','owner_reader') and exists(select 1 from atum.principals owner_kind where owner_kind.id=e.owner and owner_kind.kind='human') and e.controller=p_controller$o2$,$o2$where e.controller=p_controller$o2$);
insert into o2_guard_fragments values
 ($o2$from atum.matrix_invocations i
    join atum.principals invocation_owner on invocation_owner.id=i.owner and invocation_owner.kind='human'
$o2$,$o2$from atum.matrix_invocations i
$o2$),
 ($o2$from atum_private.cloud_invocation_outcomes o
    join atum.matrix_invocations i on i.fence=o.invocation
    join atum.principals outcome_owner on outcome_owner.id=i.owner and outcome_owner.kind='human' group by 1, 2$o2$,$o2$from atum_private.cloud_invocation_outcomes group by 1, 2$o2$),
 ($o2$join atum.matrix_invocations i on i.fence = o.invocation
    join atum.principals latency_owner on latency_owner.id=i.owner and latency_owner.kind='human'
$o2$,$o2$join atum.matrix_invocations i on i.fence = o.invocation
$o2$),
 ($o2$from atum_private.cloud_enrollments
        join atum.principals enrollment_owner on enrollment_owner.id=cloud_enrollments.owner and enrollment_owner.kind='human'
$o2$,$o2$from atum_private.cloud_enrollments
$o2$),
 ($o2$from atum_private.cloud_enrollments
          join atum.principals enrollment_owner on enrollment_owner.id=cloud_enrollments.owner and enrollment_owner.kind='human' group by 1$o2$,$o2$from atum_private.cloud_enrollments group by 1$o2$),
 ($o2$where cloud_enrollments.kind = 'cloud' and cloud_enrollments.state not in$o2$,$o2$where kind = 'cloud' and state not in$o2$),
 ($o2$where cloud_enrollments.state not in ('revoking', 'revoked'))$o2$,$o2$where state not in ('revoking', 'revoked'))$o2$),
 ($o2$select cloud_enrollments.kind || '/' || cloud_enrollments.state as k$o2$,$o2$select kind || '/' || state as k$o2$);
create function pg_temp.o2_personal_body(body text) returns text language plpgsql as $$
declare fragment record;
begin
 for fragment in select * from o2_guard_fragments loop
   body:=replace(body,fragment.guarded,fragment.predecessor);
 end loop;
 return regexp_replace(body,E'  -- O2: ownership kind is a server-owned database fact.\\n  if [^\\n]*\\n','');
end $$;
select is((select count(*) from public.o2_pre_functions b
 join pg_proc p on p.oid=to_regprocedure(b.signature)
 where pg_temp.o2_personal_body(p.prosrc) is distinct from b.prosrc),0::bigint,
 'all pre-existing function bodies unchanged apart from owner-kind guard');
select * from finish();
rollback;
