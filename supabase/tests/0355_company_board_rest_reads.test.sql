-- 0355: PostgREST must not classify membership-locking Board reads as read-only.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select is((select count(*) from pg_proc where oid=any(array[
    'atum.company_board_view(uuid,uuid)'::regprocedure,
    'atum.company_board_card_read_v11(uuid,uuid,uuid)'::regprocedure,
    'atum.company_board_list_v11(uuid,uuid,jsonb)'::regprocedure,
    'atum.company_board_activity_v11(uuid,uuid,jsonb)'::regprocedure,
    'atum.company_board_search_v11(uuid,uuid,jsonb)'::regprocedure
  ])),5::bigint,'all five membership-checked Board read RPCs exist');

select ok((select bool_and(provolatile='v') from pg_proc where oid=any(array[
    'atum.company_board_view(uuid,uuid)'::regprocedure,
    'atum.company_board_card_read_v11(uuid,uuid,uuid)'::regprocedure,
    'atum.company_board_list_v11(uuid,uuid,jsonb)'::regprocedure,
    'atum.company_board_activity_v11(uuid,uuid,jsonb)'::regprocedure,
    'atum.company_board_search_v11(uuid,uuid,jsonb)'::regprocedure
  ])),'PostgREST opens every locking Board read RPC in a read-write transaction');

select ok((select bool_and(prosecdef and proconfig=array['search_path=pg_catalog, pg_temp'])
    from pg_proc where oid=any(array[
      'atum.company_board_view(uuid,uuid)'::regprocedure,
      'atum.company_board_card_read_v11(uuid,uuid,uuid)'::regprocedure,
      'atum.company_board_list_v11(uuid,uuid,jsonb)'::regprocedure,
      'atum.company_board_activity_v11(uuid,uuid,jsonb)'::regprocedure,
      'atum.company_board_search_v11(uuid,uuid,jsonb)'::regprocedure
    ])),'the volatility repair preserves security-definer and pinned search paths');

select ok((select position('for share' in lower(prosrc))>0 from pg_proc
    where oid='atum_private.company_actor(uuid)'::regprocedure),
  'the repair preserves the membership concurrency fence instead of weakening authority');

select ok((select bool_and(
      has_function_privilege('service_role',signature,'EXECUTE')
      and not has_function_privilege('authenticated',signature,'EXECUTE')
      and not has_function_privilege('anon',signature,'EXECUTE'))
    from unnest(array[
      'atum.company_board_view(uuid,uuid)',
      'atum.company_board_card_read_v11(uuid,uuid,uuid)',
      'atum.company_board_list_v11(uuid,uuid,jsonb)',
      'atum.company_board_activity_v11(uuid,uuid,jsonb)',
      'atum.company_board_search_v11(uuid,uuid,jsonb)'
    ]) signature),'the repair preserves service-only execution grants');

select * from finish();
rollback;
