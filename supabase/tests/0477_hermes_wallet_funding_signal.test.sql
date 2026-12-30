begin;
select plan(8);
select ok(not has_function_privilege('authenticated','atum.hermes_wallet_notice(text,boolean)','EXECUTE'), 'funding proof stays behind host authority');
select set_config('funding.owner',atum.matrix_resolve_principal('https://funding-test.invalid','payer')->>'principal',true);
insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state)
values(repeat('7',64),current_setting('funding.owner')::uuid,current_setting('funding.owner')::uuid,'owner',current_setting('funding.owner')::uuid,
'{"gateway":0,"settled":0,"applied_limit":100,"allowance_micro_usd":100,"write_state":"idle","provider_disabled":false,"final":false}');
select is(atum.hermes_wallet_notice(repeat('7',64))->>'state','pending','zero wallet creates notice');
update atum_private.hermes_owner_notices set published_event='$delivered' where owner=current_setting('funding.owner')::uuid;
select is(atum.hermes_wallet_notice(repeat('7',64))->>'wallet_funded','false','delivered notice at zero is not proof of funding');
select ledger.topup(current_setting('funding.owner')::uuid,100000000,'funding-test','funding-test');
select is(atum.hermes_wallet_notice(repeat('7',64))->>'wallet_funded','true','settled provider limit and ledger topup prove funding');
select is(atum.hermes_wallet_notice(repeat('7',64))->>'wallet_funded','true','repeated poll and host restart retain proof');
update atum_private.hermes_usage_keys set state=jsonb_set(state,'{write_state}','"in_flight"') where key_hash=repeat('7',64);
select is(atum.hermes_wallet_notice(repeat('7',64))->>'wallet_funded','false','unsettled provider write cannot release cron');
update atum_private.hermes_usage_keys set state=state||'{"write_state":"idle","provider_disabled":true}' where key_hash=repeat('7',64);
select is(atum.hermes_wallet_notice(repeat('7',64))->>'wallet_funded','false','disabled provider cannot release cron');
update atum_private.hermes_usage_keys set state=state||'{"provider_disabled":false,"applied_limit":0}' where key_hash=repeat('7',64);
select is(atum.hermes_wallet_notice(repeat('7',64))->>'wallet_funded','false','wallet alone cannot release an exhausted provider limit');
select * from finish();
rollback;
