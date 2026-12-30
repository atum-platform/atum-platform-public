\set ON_ERROR_STOP on
-- 0633 (S2b): host resume acknowledgements merge per agent. A late `pending` never
-- replaces a stored `failed`, per agent or overall; everything else is 0463.
-- The 0463 reference is rebuilt from the installed body by reverting exactly the two
-- S2b hunks and must hash to 0463's body, so the differential below compares 0633
-- with 0463 itself, not with a hand-copied mirror.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(53);

-- Signature, privileges and the untouched siblings.
select ok(to_regprocedure('atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text)') is not null, 'the 0463 signature is kept');
select is((select count(*)::int from pg_proc where proname='host_drain_ack' and pronamespace='atum'::regnamespace), 1, 'no overload is added');
select ok((select prosecdef and proconfig=array['search_path=pg_catalog, pg_temp'] from pg_proc
  where oid='atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text)'::regprocedure), 'security definer with the pinned search_path');
select ok(has_function_privilege('service_role','atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text)','EXECUTE'), 'service_role keeps execute');
select ok(not has_function_privilege('anon','atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text)','EXECUTE')
  and not has_function_privilege('authenticated','atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text)','EXECUTE'), 'no client grant');
select ok(not exists(select 1 from pg_proc p, aclexplode(p.proacl) x
  where p.oid='atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text)'::regprocedure and x.grantee=0), 'no public grant');
select is((select md5(prosrc) from pg_proc where oid='atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text)'::regprocedure),
  'f535014b30eae42c46bf89ed3f05bddf', 'the installed acknowledgement is the reviewed S2b body');
select ok((select md5(prosrc) in ('5b26f9a9b9f309967b3f51efade16865','2f61826f8bbbd7512829f2241778784e') from pg_proc where oid='atum.host_drain_poll(uuid,uuid,text,uuid)'::regprocedure),
  'the poll body is 0463 or its reviewed 0634 successor');
select is((select md5(prosrc) from pg_proc where oid='atum.host_drain_status(uuid,uuid,text)'::regprocedure),
  'a08359f5ee3cc7ede00f9924865a1bd9', 'the 0463 status body is unchanged');
select is((select md5(prosrc) from pg_proc where oid='atum.host_drain_request(uuid,uuid,jsonb,integer)'::regprocedure),
  '2e4cfcf9a9d833f8a3cd62f4d029f9a3', 'the 0463 request body is unchanged');

-- The 0463 reference: revert the two S2b hunks in the installed text.
do $ref$
declare src text;
begin
  select prosrc into src from pg_proc where oid='atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text)'::regprocedure;
  src:=replace(src,$h1$')
   and not (p_phase='resume' and a->>'state'='pending' and coalesce(reports->(a->>'agent')->>'state','')='failed')
  then$h1$,$h1$') then$h1$);
  src:=replace(src,$h2$ or (resume_state='failed' and p_overall='pending')$h2$,'');
  perform set_config('t.ref_md5',md5(src),true);
  execute 'create function pg_temp.ref_ack(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid,p_request uuid,p_phase text,p_agents jsonb,p_overall text) returns jsonb language plpgsql set search_path=pg_catalog,pg_temp as '||quote_literal(src);
end $ref$;
select is(current_setting('t.ref_md5'), '20cf2b736131812713aa216abf8ac968', 'reverting exactly the two S2b hunks yields the 0463 body');

-- Fixtures. One registered synthetic host; each case gets its own owner and request.
select from atum.agent_runtime_host_register('46330000-0000-4000-8000-000000000001','46330000-0000-4000-8000-000000000002',repeat('a',64));
create function pg_temp.mk(n int, release boolean default true) returns jsonb language plpgsql as $$
declare o uuid:=gen_random_uuid(); q uuid:=gen_random_uuid(); ag jsonb;
begin
  select jsonb_agg(jsonb_build_object('owner',o,'computer','46330000-0000-4000-8000-000000000001','incarnation','46330000-0000-4000-8000-000000000002',
    'agent',gen_random_uuid(),'generation',1,'desired','running')) into ag from generate_series(1,n);
  perform atum.host_drain_request(o,q,jsonb_build_array(jsonb_build_object('owner',o,'computer','46330000-0000-4000-8000-000000000001',
    'incarnation','46330000-0000-4000-8000-000000000002','bindings',ag)),300);
  if release then perform atum.host_drain_status(o,q,'resume'); end if;
  return jsonb_build_object('owner',o,'request',q,'agents',(select jsonb_agg(e->'agent') from jsonb_array_elements(ag) e));
end $$;
-- states[i] is agent i's report; a null entry leaves that agent out of the report.
create function pg_temp.ack(c jsonb, states text[], overall text, phase text default 'resume', impl text default 'new') returns jsonb language plpgsql as $$
declare rows jsonb:='[]';
begin
  for i in 1..cardinality(states) loop
    if states[i] is not null then
      rows:=rows||jsonb_build_array(jsonb_build_object('agent',c->'agents'->>(i-1),'generation',1,'state',states[i]));
    end if;
  end loop;
  if impl='new' then
    return atum.host_drain_ack('46330000-0000-4000-8000-000000000001','46330000-0000-4000-8000-000000000002',repeat('a',64),
      (c->>'owner')::uuid,(c->>'request')::uuid,phase,rows,overall);
  end if;
  return pg_temp.ref_ack('46330000-0000-4000-8000-000000000001','46330000-0000-4000-8000-000000000002',repeat('a',64),
    (c->>'owner')::uuid,(c->>'request')::uuid,phase,rows,overall);
end $$;
create function pg_temp.host(c jsonb) returns jsonb language sql as $$
  select atum.host_drain_status((c->>'owner')::uuid,(c->>'request')::uuid)->'hosts'->0 $$;
create function pg_temp.states(c jsonb, phase text default 'resume') returns text[] language sql as $$
  select array_agg(pg_temp.host(c)->(phase||'_reports')->(c->'agents'->>(i-1))->>'state' order by i)
  from generate_series(1,jsonb_array_length(c->'agents')) i $$;
create function pg_temp.listed(c jsonb) returns boolean language sql as $$
  select exists(select 1 from jsonb_array_elements(atum.host_drain_poll('46330000-0000-4000-8000-000000000001',
    '46330000-0000-4000-8000-000000000002',repeat('a',64),(c->>'owner')::uuid)) e where e->>'requestId'=c->>'request') $$;
create function pg_temp.use(name text, c jsonb) returns void language sql as $$ select set_config('t.'||name,c::text,true) $$;
create function pg_temp.c(name text) returns jsonb language sql as $$ select current_setting('t.'||name)::jsonb $$;

-- Mixed: a genuine sibling recovery beside a late pending keeps the other failure.
select from pg_temp.use('mixed',pg_temp.mk(2));
select from pg_temp.ack(pg_temp.c('mixed'),array['failed','failed'],'failed');
select from pg_temp.ack(pg_temp.c('mixed'),array['resumed','pending'],'pending');
select is(pg_temp.states(pg_temp.c('mixed')),array['resumed','failed'], 'mixed: sibling recovery kept, failure kept against late pending');
select is(pg_temp.host(pg_temp.c('mixed'))->>'resume_state','failed', 'mixed: overall failed is not replaced by pending');
select throws_ok($$select pg_temp.ack(pg_temp.c('mixed'),array['resumed','pending'],'resumed')$$,'P0001','runtime_invalid',
  'mixed: overall resumed refused while the merged reports hold a failure');
select ok(pg_temp.listed(pg_temp.c('mixed')), 'mixed: the unconfirmed release stays listed by the unchanged poll');
select from pg_temp.ack(pg_temp.c('mixed'),array[null,'resumed'],'resumed');
select is(pg_temp.states(pg_temp.c('mixed')),array['resumed','resumed'], 'mixed: the failed agent recovers genuinely');
select is(pg_temp.host(pg_temp.c('mixed'))->>'resume_state','resumed', 'mixed: complete recovery is accepted');
select ok(not pg_temp.listed(pg_temp.c('mixed')), 'mixed: a confirmed release leaves the poll as in 0463');

-- Reordered: the earlier pending arrives after the failure; progress still only moves forward.
select from pg_temp.use('reord',pg_temp.mk(2));
select from pg_temp.ack(pg_temp.c('reord'),array['resumed','failed'],'failed');
select from pg_temp.ack(pg_temp.c('reord'),array['pending','pending'],'pending');
select is(pg_temp.states(pg_temp.c('reord')),array['resumed','failed'], 'reordered: a delayed all-pending report regresses neither agent');
select is(pg_temp.host(pg_temp.c('reord'))->>'resume_state','failed', 'reordered: overall stays failed');
select from pg_temp.use('reord2',pg_temp.mk(2));
select from pg_temp.ack(pg_temp.c('reord2'),array['resumed','pending'],'pending');
select from pg_temp.ack(pg_temp.c('reord2'),array['failed','failed'],'failed');
select is(pg_temp.states(pg_temp.c('reord2')),array['resumed','failed'], 'reordered: a late failure cannot undo a recovery, and records the other');
select is(pg_temp.host(pg_temp.c('reord2'))->>'resume_state','failed', 'reordered: pending then failed is failed');

-- Lost replies: a pending sent first and delayed, a failure whose reply was lost, then retries.
select from pg_temp.use('lost',pg_temp.mk(2));
select from pg_temp.ack(pg_temp.c('lost'),array['failed','failed'],'failed');
select is(pg_temp.ack(pg_temp.c('lost'),array['failed','failed'],'failed')->'hosts'->0->>'resume_state','failed', 'lost reply: an identical failed retry is idempotent');
select from pg_temp.ack(pg_temp.c('lost'),array['pending','pending'],'pending');
select is(pg_temp.states(pg_temp.c('lost')),array['failed','failed'], 'lost reply: the delayed pending cannot erase the committed failure');
select is(pg_temp.host(pg_temp.c('lost'))->>'resume_state','failed', 'lost reply: overall failure kept');
select ok(pg_temp.listed(pg_temp.c('lost')), 'lost reply: the release stays listed for the retry');
select from pg_temp.ack(pg_temp.c('lost'),array['resumed','resumed'],'resumed');
select is(pg_temp.host(pg_temp.c('lost'))->>'resume_state','resumed', 'lost reply: the retry that finds both agents running confirms');

-- Complete recovery is final; nothing regresses it.
select from pg_temp.use('done',pg_temp.mk(2));
select from pg_temp.ack(pg_temp.c('done'),array['failed','failed'],'failed');
select from pg_temp.ack(pg_temp.c('done'),array['resumed','stale'],'resumed');
select is(pg_temp.host(pg_temp.c('done'))->>'resume_state','resumed', 'recovery: resumed plus stale completes as in 0463');
select from pg_temp.ack(pg_temp.c('done'),array['failed','pending'],'failed');
select from pg_temp.ack(pg_temp.c('done'),array['pending','pending'],'pending');
select is(pg_temp.states(pg_temp.c('done')),array['resumed','stale'], 'recovery: terminal agents stay terminal');
select is(pg_temp.host(pg_temp.c('done'))->>'resume_state','resumed', 'recovery: confirmed overall stays confirmed');

-- Legacy: a release whose failure 0463 already overwrote with pending is not repaired.
select from pg_temp.use('legacy',pg_temp.mk(2));
select from pg_temp.ack(pg_temp.c('legacy'),array['failed','failed'],'failed','resume','ref');
select from pg_temp.ack(pg_temp.c('legacy'),array['pending','pending'],'pending','resume','ref');
select is(pg_temp.states(pg_temp.c('legacy')),array['pending','pending'], 'legacy: the 0463 reference reproduces the regression');
select is(pg_temp.host(pg_temp.c('legacy'))->>'resume_state','pending', 'legacy: 0463 regressed the overall too');
select from pg_temp.ack(pg_temp.c('legacy'),array['pending','pending'],'pending');
select is(pg_temp.host(pg_temp.c('legacy'))->>'resume_state','pending', 'legacy: stays pending, which is true, and is not relabelled');
select ok(pg_temp.listed(pg_temp.c('legacy')), 'legacy: still listed by the unchanged poll');
select from pg_temp.ack(pg_temp.c('legacy'),array['failed','resumed'],'failed');
select from pg_temp.ack(pg_temp.c('legacy'),array['pending',null],'pending');
select is(pg_temp.states(pg_temp.c('legacy')),array['failed','resumed'], 'legacy: a fresh failure is now kept against a late pending');
select is(pg_temp.host(pg_temp.c('legacy'))->>'resume_state','failed', 'legacy: fresh overall failure kept');

-- Incomplete overall and validation are 0463's.
select from pg_temp.use('inc',pg_temp.mk(2));
select throws_ok($$select pg_temp.ack(pg_temp.c('inc'),array['resumed',null],'resumed')$$,'P0001','runtime_invalid', 'incomplete: an unreported binding blocks overall resumed');
select throws_ok($$select pg_temp.ack(pg_temp.c('inc'),array['resumed','pending'],'resumed')$$,'P0001','runtime_invalid', 'incomplete: a pending binding blocks overall resumed');
select is(pg_temp.host(pg_temp.c('inc'))->>'resume_state','pending', 'incomplete: a refused report writes nothing');
select throws_ok($$select pg_temp.ack(pg_temp.c('inc'),array['drained','pending'],'pending')$$,'P0001','runtime_binding_invalid', 'validation: drain state in a resume report');
select throws_ok($$select pg_temp.ack(pg_temp.c('inc'),array['resumed','pending'],'drained')$$,'P0001','runtime_invalid', 'validation: drain overall in a resume report');
select throws_ok($$select atum.host_drain_ack('46330000-0000-4000-8000-000000000001','46330000-0000-4000-8000-000000000002',repeat('a',64),
  (pg_temp.c('inc')->>'owner')::uuid,(pg_temp.c('inc')->>'request')::uuid,'resume',
  jsonb_build_array(jsonb_build_object('agent',gen_random_uuid(),'generation',1,'state','failed')),'failed')$$,'P0001','runtime_binding_invalid', 'binding: an unknown agent is refused');
select throws_ok($$select atum.host_drain_ack('46330000-0000-4000-8000-000000000001','46330000-0000-4000-8000-000000000002',repeat('a',64),
  (pg_temp.c('inc')->>'owner')::uuid,(pg_temp.c('inc')->>'request')::uuid,'resume',
  jsonb_build_array(jsonb_build_object('agent',pg_temp.c('inc')->'agents'->>0,'generation',2,'state','failed')),'failed')$$,'P0001','runtime_binding_invalid', 'binding: a wrong generation is refused');
select throws_ok($$select atum.host_drain_ack('46330000-0000-4000-8000-000000000001','46330000-0000-4000-8000-000000000002',repeat('a',64),
  (pg_temp.c('inc')->>'owner')::uuid,(pg_temp.c('inc')->>'request')::uuid,'resume',
  jsonb_build_array(jsonb_build_object('agent',pg_temp.c('inc')->'agents'->>0,'generation',1,'state','failed','extra',true)),'failed')$$,'P0001','runtime_binding_invalid', 'binding: an extra field is refused');
select throws_ok($$select atum.host_drain_ack('46330000-0000-4000-8000-000000000001','46330000-0000-4000-8000-000000000002','wrong',
  (pg_temp.c('inc')->>'owner')::uuid,(pg_temp.c('inc')->>'request')::uuid,'resume','[]','failed')$$,'P0001','runtime_host_denied', 'host: a wrong digest is refused');
select from pg_temp.use('open',pg_temp.mk(1,false));
select throws_ok($$select pg_temp.ack(pg_temp.c('open'),array['failed'],'failed')$$,'P0001','runtime_invalid', 'resume before release is refused');

-- Drain phase keeps 0463 semantics, including its own failed-to-pending regression.
select from pg_temp.ack(pg_temp.c('open'),array['failed'],'failed','drain');
select from pg_temp.ack(pg_temp.c('open'),array['pending'],'pending','drain');
select is(pg_temp.states(pg_temp.c('open'),'drain'),array['pending'], 'drain: per-agent drain reports are 0463 (out of scope)');
select is(pg_temp.host(pg_temp.c('open'))->>'drain_state','pending', 'drain: drain_state is 0463 (out of scope)');

-- Differential against 0463 over every ordered pair of reports for two agents.
create function pg_temp.diff(phase text) returns jsonb language plpgsql as $$
declare
  st text[]:=case when phase='resume' then array['pending','resumed','failed','stale'] else array['pending','drained','failed','stale'] end;
  ov text[]:=case when phase='resume' then array['pending','resumed','failed'] else array['pending','drained','failed'] end;
  ops jsonb:='[]'; o1 jsonb; o2 jsonb; c jsonb; impl text; res jsonb; e1 text; e2 text; snap jsonb;
  n int:=0; differ int:=0; bad jsonb:='[]';
begin
  for i in 1..4 loop for j in 1..4 loop for k in 1..3 loop
    ops:=ops||jsonb_build_array(jsonb_build_object('s',jsonb_build_array(st[i],st[j]),'o',ov[k]));
  end loop; end loop; end loop;
  for i in 1..4 loop for k in 1..3 loop
    ops:=ops||jsonb_build_array(jsonb_build_object('s',jsonb_build_array(st[i],null),'o',ov[k]),jsonb_build_object('s',jsonb_build_array(null,st[i]),'o',ov[k]));
  end loop; end loop;
  for o1 in select value from jsonb_array_elements(ops) loop
    for o2 in select value from jsonb_array_elements(ops) loop
      n:=n+1; res:='{}';
      foreach impl in array array['new','ref'] loop
        -- Each run is rolled back on purpose: its rows, row locks, advisory locks and
        -- subtransaction ids are released, so 10k runs fit the default lock table.
        begin
          c:=pg_temp.mk(2,phase='resume'); snap:='[]';
          e1:=null; e2:=null;
          begin perform pg_temp.ack(c,array[o1->'s'->>0,o1->'s'->>1],o1->>'o',phase,impl); exception when others then e1:=sqlerrm; end;
          snap:=snap||jsonb_build_array(jsonb_build_object('a',to_jsonb(pg_temp.states(c,phase)),'h',pg_temp.host(c)->>(phase||'_state')));
          begin perform pg_temp.ack(c,array[o2->'s'->>0,o2->'s'->>1],o2->>'o',phase,impl); exception when others then e2:=sqlerrm; end;
          snap:=snap||jsonb_build_array(jsonb_build_object('a',to_jsonb(pg_temp.states(c,phase)),'h',pg_temp.host(c)->>(phase||'_state')));
          res:=res||jsonb_build_object(impl,jsonb_build_object('e',jsonb_build_array(e1,e2),'snap',snap,
            'host',pg_temp.host(c)-'computer'-'incarnation','drain',(select jsonb_build_object('state',state,'resume_requested',resume_requested)
              from atum_private.owner_drains where owner=(c->>'owner')::uuid and request=(c->>'request')::uuid),
            'listed',pg_temp.listed(c)));
          raise exception 'pg_temp_diff_rollback';
        exception when others then
          if sqlerrm<>'pg_temp_diff_rollback' then raise; end if;
        end;
      end loop;
      -- Agent ids differ between the two runs; compare by position.
      if phase='drain' then
        if res->'new'->'e'<>res->'ref'->'e' or res->'new'->'snap'<>res->'ref'->'snap' or res->'new'->'drain'<>res->'ref'->'drain'
          or res->'new'->'listed'<>res->'ref'->'listed' or (res->'new'->'host'->'resume_reports')<>'{}' then
          bad:=bad||jsonb_build_array(jsonb_build_array(o1,o2,res));
        end if;
      else
        if res->'new'->'e'<>res->'ref'->'e' or res->'new'->'drain'<>res->'ref'->'drain' or res->'new'->'listed'<>res->'ref'->'listed' then
          bad:=bad||jsonb_build_array(jsonb_build_array('error/drain/listing',o1,o2,res));
        end if;
        if res->'new'->'snap'<>res->'ref'->'snap' then differ:=differ+1; end if;
        for s in 0..1 loop
          -- 0633 equals 0463, or 0463 shows pending where 0633 keeps a failure.
          for a in 0..1 loop
            if (res->'new'->'snap'->s->'a'->>a) is distinct from (res->'ref'->'snap'->s->'a'->>a)
              and not (res->'ref'->'snap'->s->'a'->>a='pending' and res->'new'->'snap'->s->'a'->>a='failed') then
              bad:=bad||jsonb_build_array(jsonb_build_array('agent',s,a,o1,o2,res));
            end if;
          end loop;
          if (res->'new'->'snap'->s->>'h') is distinct from (res->'ref'->'snap'->s->>'h')
            and not (res->'ref'->'snap'->s->>'h'='pending' and res->'new'->'snap'->s->>'h'='failed') then
            bad:=bad||jsonb_build_array(jsonb_build_array('overall',s,o1,o2,res));
          end if;
        end loop;
        -- 0633 never moves an agent or the overall from failed back to pending, or off a terminal state.
        for a in 0..1 loop
          if (res->'new'->'snap'->0->'a'->>a='failed' and res->'new'->'snap'->1->'a'->>a='pending')
            or (res->'new'->'snap'->0->'a'->>a in ('resumed','stale') and res->'new'->'snap'->1->'a'->>a is distinct from res->'new'->'snap'->0->'a'->>a) then
            bad:=bad||jsonb_build_array(jsonb_build_array('regress',a,o1,o2,res));
          end if;
        end loop;
        if (res->'new'->'snap'->0->>'h'='failed' and res->'new'->'snap'->1->>'h'='pending')
          or (res->'new'->'snap'->0->>'h'='resumed' and res->'new'->'snap'->1->>'h'<>'resumed') then
          bad:=bad||jsonb_build_array(jsonb_build_array('regress overall',o1,o2,res));
        end if;
      end if;
    end loop;
  end loop;
  return jsonb_build_object('sequences',n,'differ',differ,'violations',jsonb_array_length(bad),'first',bad->0);
end $$;
select from pg_temp.use('dres',pg_temp.diff('resume'));
select from pg_temp.use('ddrain',pg_temp.diff('drain'));
select is((pg_temp.c('dres')->>'sequences')::int, 5184, 'differential: every ordered pair of resume reports was run');
select is(pg_temp.c('dres')->'first', 'null'::jsonb, 'differential: resume errors, release state and listing equal 0463; stored states differ only where 0633 keeps a failure 0463 lost, and never regress');
select ok((pg_temp.c('dres')->>'differ')::int > 0, 'differential: the merge changes some outcome (the check is not vacuous)');
select is((pg_temp.c('ddrain')->>'sequences')::int, 5184, 'differential: every ordered pair of drain reports was run');
select is(pg_temp.c('ddrain')->'first', 'null'::jsonb, 'differential: drain-phase outcomes are identical to 0463');

select * from finish();
rollback;
