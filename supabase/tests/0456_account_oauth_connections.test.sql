begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
select set_config('g.owner',atum.matrix_resolve_principal('https://oauth.test','OWNER')->>'principal',true);
select set_config('g.sealed','v1.'||repeat('A',16)||'.'||repeat('B',22)||'.'||repeat('C',40),true);
select set_config('g.connection',atum.provider_oauth_connect(current_setting('g.owner')::uuid,current_setting('g.sealed'),1,clock_timestamp()+interval '1 hour',3600)::text,true);
select is(atum.provider_oauth_prepare(current_setting('g.owner')::uuid)->>'state','cached','outside margin uses stored pair');
update atum_private.provider_connections set token_expires_at=clock_timestamp()+interval '5 minutes' where provider='openai_codex';
select set_config('g.claim',atum.provider_oauth_prepare(current_setting('g.owner')::uuid)::text,true);
select is(current_setting('g.claim')::jsonb->>'state','refresh','margin claims refresh');
select is(atum.provider_oauth_prepare(current_setting('g.owner')::uuid)->>'state','cached','second computer gets unexpired token without refreshing');
select ok(not atum.provider_oauth_finish(current_setting('g.owner')::uuid,gen_random_uuid(),(current_setting('g.claim')::jsonb->>'attempt')::uuid,'success',current_setting('g.sealed'),clock_timestamp()+interval '1 hour',3600),'wrong connection fenced');
select ok((current_setting('g.claim')::jsonb->>'leaseUntil')::timestamptz > clock_timestamp()+interval '4 minutes 50 seconds','lease covers worst refresh plus completion budget');
-- Advance the lease by a simulated 90-second request/body/seal/finish delay: beyond old 45s.
update atum_private.provider_connections set refresh_lease_until=refresh_lease_until-interval '90 seconds' where provider='openai_codex';
select is(atum.provider_oauth_prepare(current_setting('g.owner')::uuid)->>'state','cached','concurrent second computer cannot steal slow refresh lease');
select is((select refresh_attempt::text from atum_private.provider_connections where provider='openai_codex'),current_setting('g.claim')::jsonb->>'attempt','slow attempt retains its fence');
select ok(atum.provider_oauth_finish(current_setting('g.owner')::uuid,current_setting('g.connection')::uuid,(current_setting('g.claim')::jsonb->>'attempt')::uuid,'success',current_setting('g.sealed'),clock_timestamp()+interval '1 hour',3600),'slow refresh rotation commits after concurrent mint');
update atum_private.provider_connections set token_expires_at=clock_timestamp()+interval '5 minutes' where provider='openai_codex';
select set_config('g.claim',atum.provider_oauth_prepare(current_setting('g.owner')::uuid)::text,true);
-- Simulate Shell crash/lost response after the provider consumed the old token.
update atum_private.provider_connections set refresh_lease_until=clock_timestamp()-interval '1 second' where provider='openai_codex';
select set_config('g.retry',atum.provider_oauth_prepare(current_setting('g.owner')::uuid)::text,true);
select is(current_setting('g.retry')::jsonb->>'state','refresh','lost answer gets one replay');
select ok(not atum.provider_oauth_finish(current_setting('g.owner')::uuid,current_setting('g.connection')::uuid,(current_setting('g.claim')::jsonb->>'attempt')::uuid,'success',current_setting('g.sealed'),clock_timestamp()+interval '1 hour',3600),'late first answer fenced');
update atum_private.provider_connections set refresh_lease_until=clock_timestamp()-interval '1 second' where provider='openai_codex';
select is(atum.provider_oauth_prepare(current_setting('g.owner')::uuid)->>'state','reconnect','second lost answer stops replay');
select atum.provider_oauth_disconnect(current_setting('g.owner')::uuid);
select is(atum.provider_oauth_prepare(current_setting('g.owner')::uuid)->>'state','disconnected','revocation stops mint');
select ok(not exists(select 1 from atum_private.provider_connections where owner=current_setting('g.owner')::uuid and secret_ciphertext is not null),'disconnect erases credential');
select ok(not has_function_privilege('authenticated','atum.provider_oauth_prepare(uuid)','execute'),'client cannot mint');
select ok(not has_function_privilege('anon','atum.provider_oauth_connect(uuid,text,integer,timestamptz,integer)','execute'),'anonymous cannot connect');
select is((select google_data from atum_private.provider_connection_policy where provider='openai_codex'),'unchecked','Google remains closed pending review');
-- Reconnect is a fresh connection. A successful successor is persisted atomically.
select set_config('g.connection',atum.provider_oauth_connect(current_setting('g.owner')::uuid,current_setting('g.sealed'),1,clock_timestamp()+interval '5 minutes',3600)::text,true);
select set_config('g.success',atum.provider_oauth_prepare(current_setting('g.owner')::uuid)::text,true);
select ok(atum.provider_oauth_finish(current_setting('g.owner')::uuid,current_setting('g.connection')::uuid,(current_setting('g.success')::jsonb->>'attempt')::uuid,'success',current_setting('g.sealed'),clock_timestamp()+interval '1 hour',3600),'success saves rotated pair');
select is(atum.provider_oauth_prepare(current_setting('g.owner')::uuid)->>'state','cached','success clears attempt');
select is((select revision from atum_private.provider_connections where owner=current_setting('g.owner')::uuid and provider='openai_codex'),5::bigint,'reconnect and refresh advance revision');
select ok(exists(select 1 from atum_private.provider_connection_audit where owner=current_setting('g.owner')::uuid and action='refresh_success'),'successful attempt audited without secret columns');
-- Known transient failures back off; they must never require reconnect.
update atum_private.provider_connections set token_expires_at=clock_timestamp()+interval '5 minutes' where provider='openai_codex';
do $$ declare i integer; r jsonb; begin
 for i in 1..3 loop
  update atum_private.provider_connections set refresh_lease_until=null where provider='openai_codex';
  r:=atum.provider_oauth_prepare(current_setting('g.owner')::uuid);
  perform atum.provider_oauth_finish(current_setting('g.owner')::uuid,(r->>'connectionId')::uuid,(r->>'attempt')::uuid,'retry');
 end loop;
end $$;
update atum_private.provider_connections set refresh_lease_until=null where provider='openai_codex';
select set_config('g.recovered',atum.provider_oauth_prepare(current_setting('g.owner')::uuid)::text,true);
select is(current_setting('g.recovered')::jsonb->>'state','refresh','429 storm recovers after cooldown without reconnect');
select ok(atum.provider_oauth_finish(current_setting('g.owner')::uuid,current_setting('g.connection')::uuid,(current_setting('g.recovered')::jsonb->>'attempt')::uuid,'success',current_setting('g.sealed'),clock_timestamp()+interval '1 hour',3600),'success after 429 storm saves rotation');
select is(atum.provider_oauth_prepare(current_setting('g.owner')::uuid)->>'state','cached','recovered login stays usable');
select ok(exists(select 1 from atum_private.provider_connection_audit where action='refresh_reconnect'),'lost-answer reconnect is audited');
-- Exact mixed rate-limit/lost-answer regression from N3.
update atum_private.provider_connections set token_expires_at=clock_timestamp()+interval '5 minutes' where provider='openai_codex';
do $$ declare r jsonb; i int; begin
 for i in 1..2 loop
  update atum_private.provider_connections set refresh_lease_until=null where provider='openai_codex';
  r:=atum.provider_oauth_prepare(current_setting('g.owner')::uuid);
  perform atum.provider_oauth_finish(current_setting('g.owner')::uuid,(r->>'connectionId')::uuid,(r->>'attempt')::uuid,'retry');
 end loop;
 update atum_private.provider_connections set refresh_lease_until=null where provider='openai_codex';
 r:=atum.provider_oauth_prepare(current_setting('g.owner')::uuid);
 perform atum.provider_oauth_finish(current_setting('g.owner')::uuid,(r->>'connectionId')::uuid,(r->>'attempt')::uuid,'ambiguous');
 update atum_private.provider_connections set refresh_lease_until=clock_timestamp()-interval '1 second' where provider='openai_codex';
end $$;
select is(atum.provider_oauth_prepare(current_setting('g.owner')::uuid)->>'state','refresh','429 429 timeout permits bounded replay without constraint crash');
update atum_private.provider_connections set refresh_lease_until=clock_timestamp()-interval '1 second' where provider='openai_codex';
select is(atum.provider_oauth_prepare(current_setting('g.owner')::uuid)->>'state','reconnect','mixed storm ends in explicit reconnect after bounded replay');
select * from finish();
rollback;
