-- After 0193: a freshly proven hatch credit drafts outside the free caps and while the
-- subsidy is disabled, within its lifetime budget; free rounds count exactly as before and
-- rounds_left agrees with reserve.  No wallet is touched.
create function pg_temp.refuses(statement text, state text, message text) returns void
language plpgsql as $$
begin
  execute statement;
  raise exception 'accepted: %', statement using errcode='XX193';
exception when others then
  if sqlstate='XX193' or sqlstate<>state or sqlerrm<>message then
    raise exception 'expected % %, got % % for %', state, message, sqlstate, sqlerrm, statement using errcode='XX193';
  end if;
end $$;

do $$
declare
  alice uuid := '01930000-0000-4000-8000-000000000001';
  bob uuid := '01930000-0000-4000-8000-000000000002';
  carol uuid := '01930000-0000-4000-8000-000000000003';
  e1 text := '01930000-0000-4000-8000-0000000000e1';
  e2 text := '01930000-0000-4000-8000-0000000000e2';
  proof jsonb;
  result jsonb;
  left_now integer;
  free_today integer;
  i integer;
  today timestamptz := date_trunc('day',now() at time zone 'UTC') at time zone 'UTC';
begin
  insert into atum.principals(id,kind) values(alice,'human'),(bob,'human'),(carol,'human');
  insert into atum.principal_identities(issuer,subject,principal) values
    ('https://fixture.pets','alice-0193',alice),('https://fixture.pets','bob-0193',bob),('https://fixture.pets','carol-0193',carol);
  proof := jsonb_build_object('credit',jsonb_build_object('entitlementId',e1,'itemId','pet/hatch'));

  -- Grants: the gateway reserves, the Shell reads; nobody else.
  if not has_function_privilege('ledger_service','atum.matrix_pet_draft_reserve(uuid,uuid,bigint)','EXECUTE')
    or not has_function_privilege('service_role','atum.matrix_pet_draft_reserve(uuid,uuid,bigint)','EXECUTE')
    or not has_function_privilege('service_role','atum.matrix_pet_rounds_left(uuid,jsonb)','EXECUTE')
    or has_function_privilege('ledger_service','atum.matrix_pet_rounds_left(uuid,jsonb)','EXECUTE')
    or has_function_privilege('authenticated','atum.matrix_pet_rounds_left(uuid,jsonb)','EXECUTE')
    or has_function_privilege('anon','atum.matrix_pet_draft_reserve(uuid,uuid,bigint)','EXECUTE')
    or has_function_privilege('service_role','atum_private.matrix_pet_free_rounds_left(uuid)','EXECUTE')
    or has_table_privilege('service_role','atum_private.matrix_pet_hatch_credits','SELECT,INSERT,UPDATE,DELETE') then
    raise exception 'credit-round grants are wrong'; end if;

  -- Disabled subsidy, no proof: refused exactly as before.
  update atum_private.matrix_pet_subsidy_policy set enabled=false where singleton;
  perform pg_temp.refuses(format('select atum.matrix_pet_draft_reserve(%L,%L,100)',bob,'01930000-0000-4000-8000-0000000000b1'),'42501','pet_unavailable');
  perform pg_temp.refuses(format('select atum.matrix_pet_draft_reserve(%L,%L,100)',alice,'01930000-0000-4000-8000-0000000000a0'),'42501','pet_unavailable');

  -- The Shell records the Store's fresh projection; rounds_left reports it separately.
  result := atum.matrix_pet_rounds_left(alice,proof);
  if result<>jsonb_build_object('free',0,'credit',10,'creditEntitlementId',e1) then raise exception 'first proof: %',result; end if;

  -- Disabled subsidy: the credit holder drafts; a round keeps its two calls; others cannot.
  perform atum.matrix_pet_draft_reserve(alice,'01930000-0000-4000-8000-0000000000a1',100);
  perform atum.matrix_pet_draft_reserve(alice,'01930000-0000-4000-8000-0000000000a1',100);
  perform pg_temp.refuses(format('select atum.matrix_pet_draft_reserve(%L,%L,100)',alice,'01930000-0000-4000-8000-0000000000a1'),'42501','pet_draft_denied');
  if (select credit_entitlement_id::text from atum_private.matrix_pet_draft_rounds where operation='01930000-0000-4000-8000-0000000000a1')<>e1 then
    raise exception 'credit round is not attributed to its credit'; end if;
  perform pg_temp.refuses(format('select atum.matrix_pet_draft_reserve(%L,%L,100)',bob,'01930000-0000-4000-8000-0000000000b1'),'42501','pet_unavailable');
  if atum.matrix_pet_rounds_left(alice)<>0 or (atum.matrix_pet_rounds_left(alice,null)->>'credit')::int<>9 then
    raise exception 'rounds_left after one credit round: % %',atum.matrix_pet_rounds_left(alice),atum.matrix_pet_rounds_left(alice,null); end if;
  -- The per-call ceiling bound still applies to a credit holder.
  perform pg_temp.refuses(format('select atum.matrix_pet_draft_reserve(%L,%L,10000000001)',alice,'01930000-0000-4000-8000-0000000000a9'),'P0001','matrix_invalid');

  -- Global cap spent: free people are refused, the credit holder is not, and credit rounds
  -- never move the free count.
  select count(*)::integer into free_today from atum_private.matrix_pet_draft_rounds where created_at>=today and credit_entitlement_id is null;
  update atum_private.matrix_pet_subsidy_policy set enabled=true,daily_limit=free_today where singleton;
  perform pg_temp.refuses(format('select atum.matrix_pet_draft_reserve(%L,%L,100)',bob,'01930000-0000-4000-8000-0000000000b2'),'PT429','pet_daily_limit');
  perform atum.matrix_pet_draft_reserve(alice,'01930000-0000-4000-8000-0000000000a2',100);
  if (select count(*)::integer from atum_private.matrix_pet_draft_rounds where created_at>=today and credit_entitlement_id is null)<>free_today
    or atum.matrix_pet_rounds_left(bob)<>0 then raise exception 'credit rounds moved the free count'; end if;

  -- With free room, the free subsidy is used first, as before; the credit is kept.
  update atum_private.matrix_pet_subsidy_policy set daily_limit=free_today+100 where singleton;
  perform atum.matrix_pet_draft_reserve(alice,'01930000-0000-4000-8000-0000000000a3',100);
  if (select credit_entitlement_id from atum_private.matrix_pet_draft_rounds where operation='01930000-0000-4000-8000-0000000000a3') is not null
    or atum.matrix_pet_rounds_left(alice,null)<>jsonb_build_object('free',2,'credit',8,'creditEntitlementId',e1) then
    raise exception 'free-first order broken: %',atum.matrix_pet_rounds_left(alice,null); end if;
  -- Free users keep exactly 3 a day.
  perform atum.matrix_pet_draft_reserve(bob,'01930000-0000-4000-8000-0000000000b3',100);
  perform atum.matrix_pet_draft_reserve(bob,'01930000-0000-4000-8000-0000000000b4',100);
  perform atum.matrix_pet_draft_reserve(bob,'01930000-0000-4000-8000-0000000000b5',100);
  perform pg_temp.refuses(format('select atum.matrix_pet_draft_reserve(%L,%L,100)',bob,'01930000-0000-4000-8000-0000000000b6'),'PT429','pet_daily_limit');

  -- A free round stops with the subsidy; a credit round does not.
  update atum_private.matrix_pet_subsidy_policy set enabled=false where singleton;
  perform pg_temp.refuses(format('select atum.matrix_pet_draft_reserve(%L,%L,100)',alice,'01930000-0000-4000-8000-0000000000a3'),'42501','pet_unavailable');
  perform atum.matrix_pet_draft_reserve(alice,'01930000-0000-4000-8000-0000000000a2',100);

  -- The budget is per credit and lifetime: a previous day's rounds still count.
  update atum_private.matrix_pet_draft_rounds set created_at=created_at-interval '2 days'
    where credit_entitlement_id is not null and owner=alice;
  if (atum.matrix_pet_rounds_left(alice,proof)->>'credit')::int<>8 then raise exception 'the budget reset with the day'; end if;
  -- rounds_left and reserve agree to the last round.
  for i in 1..8 loop
    left_now := (atum.matrix_pet_rounds_left(alice,null)->>'credit')::int;
    if left_now<>9-i then raise exception 'rounds_left % before credit round %',left_now,i; end if;
    perform atum.matrix_pet_draft_reserve(alice,('01930000-0000-4000-8000-0000000001'||lpad(i::text,2,'0'))::uuid,100);
  end loop;
  if atum.matrix_pet_rounds_left(alice,proof)<>jsonb_build_object('free',0,'credit',0,'creditEntitlementId',e1) then
    raise exception 'spent budget still reported'; end if;
  perform pg_temp.refuses(format('select atum.matrix_pet_draft_reserve(%L,%L,100)',alice,'01930000-0000-4000-8000-0000000001ff'),'42501','pet_unavailable');
  update atum_private.matrix_pet_subsidy_policy set enabled=true,daily_limit=free_today where singleton;
  perform pg_temp.refuses(format('select atum.matrix_pet_draft_reserve(%L,%L,100)',alice,'01930000-0000-4000-8000-0000000001ff'),'PT429','pet_daily_limit');

  -- A new credit replaces the old proof at once; the old one stays spent.
  result := atum.matrix_pet_rounds_left(alice,jsonb_build_object('credit',jsonb_build_object('entitlementId',e2,'itemId','pet/hatch')));
  if result<>jsonb_build_object('free',0,'credit',10,'creditEntitlementId',e2)
    or (select proven_at from atum_private.matrix_pet_hatch_credits where credit_entitlement_id=e1::uuid) is not null then
    raise exception 'second credit: %',result; end if;
  perform atum.matrix_pet_draft_reserve(alice,'01930000-0000-4000-8000-0000000002a1',100);
  -- A fresh projection without a credit (published or refunded) withdraws it at once.
  result := atum.matrix_pet_rounds_left(alice,'{"credit":null}'::jsonb);
  if result<>jsonb_build_object('free',0,'credit',0,'creditEntitlementId',null) then raise exception 'withdrawal: %',result; end if;
  perform pg_temp.refuses(format('select atum.matrix_pet_draft_reserve(%L,%L,100)',alice,'01930000-0000-4000-8000-0000000002a2'),'PT429','pet_daily_limit');
  -- A stale proof (older than 30 minutes) funds nothing; SQL null leaves the file alone.
  perform atum.matrix_pet_rounds_left(alice,jsonb_build_object('credit',jsonb_build_object('entitlementId',e2,'itemId','pet/hatch')));
  update atum_private.matrix_pet_hatch_credits set proven_at=now()-interval '31 minutes' where credit_entitlement_id=e2::uuid;
  if (atum.matrix_pet_rounds_left(alice,null)->>'credit')::int<>0 then raise exception 'stale proof still counted'; end if;
  perform pg_temp.refuses(format('select atum.matrix_pet_draft_reserve(%L,%L,100)',alice,'01930000-0000-4000-8000-0000000002a2'),'PT429','pet_daily_limit');

  -- Another person cannot borrow a credit id; it stays bound to its first owner.
  result := atum.matrix_pet_rounds_left(carol,jsonb_build_object('credit',jsonb_build_object('entitlementId',e2,'itemId','pet/hatch')));
  if (result->>'credit')::int<>0 or result->'creditEntitlementId'<>'null'::jsonb
    or (select owner from atum_private.matrix_pet_hatch_credits where credit_entitlement_id=e2::uuid)<>alice then
    raise exception 'cross-owner proof: %',result; end if;
  perform pg_temp.refuses(format('select atum.matrix_pet_draft_reserve(%L,%L,100)',carol,'01930000-0000-4000-8000-0000000003a1'),'PT429','pet_daily_limit');

  -- Malformed projections are refused before anything is recorded.
  perform pg_temp.refuses(format('select atum.matrix_pet_rounds_left(%L,%L::jsonb)',alice,j),'P0001','matrix_invalid')
    from unnest(array['[]','{}','{"credit":1}','{"credit":null,"x":1}',
      '{"credit":{"entitlementId":"not-a-uuid","itemId":"pet/hatch"}}',
      '{"credit":{"entitlementId":"01930000-0000-4000-8000-0000000000e3","itemId":"pet/gigi"}}',
      '{"credit":{"entitlementId":"01930000-0000-4000-8000-0000000000e3"}}',
      '{"credit":{"entitlementId":"01930000-0000-4000-8000-0000000000e3","itemId":"pet/hatch","x":1}}']) j;
  if exists(select 1 from atum_private.matrix_pet_hatch_credits where credit_entitlement_id='01930000-0000-4000-8000-0000000000e3') then
    raise exception 'malformed proof was recorded'; end if;
end $$;
