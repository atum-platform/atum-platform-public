\set ON_ERROR_STOP on
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
-- 0530 rollback and re-apply (the ChatGPT un-carry). The rollback removes the one entry point that retires an account and KEEPS everything
-- that holds an account already retired: the ratchet, both fence triggers and the status. There is no path back to cloud custody.

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text;
begin execute p_sql; return 'no error';
exception when others then get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text; return v_state||':'||v_msg; end $$;
select set_config('r.owner',atum.matrix_resolve_principal('https://uncarry.test','O-UNC-RB')->>'principal',true);
select atum.provider_oauth_connect(current_setting('r.owner')::uuid,'v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',24),1,now()+interval '1 hour',3600);
select is(atum.chatgpt_uncarry(current_setting('r.owner')::uuid)->>'state','work','before: the account is retired');

\i :down0530
select ok(to_regprocedure('atum.chatgpt_uncarry(uuid,jsonb)') is null,'the rollback removes the entry point');
select is(atum.chatgpt_carry_status(current_setting('r.owner')::uuid),'work','a retired account still reads work');
select is((select state from atum_private.chatgpt_work_home where owner=current_setting('r.owner')::uuid),'work','the ratchet is kept');
select is(pg_temp.err(format('select atum.provider_oauth_connect(%L,%L,1,now()+interval ''1 hour'',3600)',current_setting('r.owner'),'v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',24))),
  'PT409:chatgpt_in_work','cloud custody cannot be re-enabled after the rollback');
select is((select state from atum_private.provider_connections where owner=current_setting('r.owner')::uuid and provider='openai_codex'),'revoked','and the revoked row stays revoked');
select is((select count(*)::int from pg_trigger where tgname in ('chatgpt_cloud_custody_fence','chatgpt_relay_fence') and not tgisinternal),2,'both fence triggers are kept');

\i :up0530
select ok(to_regprocedure('atum.chatgpt_uncarry(uuid,jsonb)') is not null,'applying 0530 again restores the entry point');
select is(atum.chatgpt_uncarry(current_setting('r.owner')::uuid),'{"state":"work","revoked":false,"selections":0}'::jsonb,'... and an already retired account answers work, idempotently');
select is((select count(*)::int from pg_trigger where tgname in ('chatgpt_cloud_custody_fence','chatgpt_relay_fence') and not tgisinternal),2,'with exactly one of each trigger');
select * from finish();
rollback;
