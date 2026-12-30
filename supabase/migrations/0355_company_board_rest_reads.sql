-- 0355: make Company Board read RPC volatility match their locking authority path.
--
-- PostgREST opens STABLE RPCs in a read-only transaction. These five reads all
-- reach company_role_v13(), which calls company_actor() and intentionally takes
-- SELECT ... FOR SHARE to fence a concurrent identity change. Mark the public
-- RPCs VOLATILE, as the frozen /1 list/card RPCs already are, so PostgREST permits
-- that lock. No response,
-- authorization, grant, or function body changes.
begin;
set local lock_timeout='10s';

do $guard$
declare v record;v_oid regprocedure;v_volatility "char";v_body_md5 text;
begin
  for v in select * from (values
    ('atum.company_board_view(uuid,uuid)','0fa6883bfa0ee3136170f2aa8a43be11'),
    ('atum.company_board_card_read_v11(uuid,uuid,uuid)','d0faf49abe1d4219167be75c6152e18b'),
    ('atum.company_board_list_v11(uuid,uuid,jsonb)','709d4991aa2e3ed8d635e371f533600e'),
    ('atum.company_board_activity_v11(uuid,uuid,jsonb)','4fea5a45aa4a0f30207cbfb5b30fe05c'),
    ('atum.company_board_search_v11(uuid,uuid,jsonb)','1c7cf9a0b25343c56a769004fa6f844b')
  ) expected(signature,body_md5) loop
    v_oid:=to_regprocedure(v.signature);
    if v_oid is null then raise exception '0355 refused: predecessor % is absent',v.signature;end if;
    select p.provolatile,md5(p.prosrc) into v_volatility,v_body_md5 from pg_proc p where p.oid=v_oid;
    if v_volatility<>'s' or v_body_md5 is distinct from v.body_md5 then
      raise exception '0355 refused: predecessor % changed',v.signature;
    end if;
  end loop;
end
$guard$;

alter function atum.company_board_view(uuid,uuid) volatile;
alter function atum.company_board_card_read_v11(uuid,uuid,uuid) volatile;
alter function atum.company_board_list_v11(uuid,uuid,jsonb) volatile;
alter function atum.company_board_activity_v11(uuid,uuid,jsonb) volatile;
alter function atum.company_board_search_v11(uuid,uuid,jsonb) volatile;

do $post_guard$
declare v record;v_oid regprocedure;v_volatility "char";v_body_md5 text;
begin
  for v in select * from (values
    ('atum.company_board_view(uuid,uuid)','0fa6883bfa0ee3136170f2aa8a43be11'),
    ('atum.company_board_card_read_v11(uuid,uuid,uuid)','d0faf49abe1d4219167be75c6152e18b'),
    ('atum.company_board_list_v11(uuid,uuid,jsonb)','709d4991aa2e3ed8d635e371f533600e'),
    ('atum.company_board_activity_v11(uuid,uuid,jsonb)','4fea5a45aa4a0f30207cbfb5b30fe05c'),
    ('atum.company_board_search_v11(uuid,uuid,jsonb)','1c7cf9a0b25343c56a769004fa6f844b')
  ) expected(signature,body_md5) loop
    v_oid:=to_regprocedure(v.signature);
    select p.provolatile,md5(p.prosrc) into v_volatility,v_body_md5 from pg_proc p where p.oid=v_oid;
    if v_volatility<>'v' or v_body_md5 is distinct from v.body_md5 then
      raise exception '0355 apply refused: % was not changed exactly',v.signature;
    end if;
  end loop;
end
$post_guard$;

commit;
