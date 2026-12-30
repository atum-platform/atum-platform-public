-- Remove 0393's usage billing only before it has recorded or moved anything.
-- Usage lines and usage ledger operations are append-only money records and are
-- never silently undone. Restores 0314's exact ledger.charge, the exact pre-0393
-- ledger.reverse (body and grants) and the kind constraint.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regclass('ledger.usage_lines') is null or to_regclass('ledger.usage_rates') is null
    or to_regclass('atum_private.usage_billing_predecessors') is null
    or (select count(*) from atum_private.usage_billing_predecessors) <> 3 then
    raise exception '0393 rollback refused: migration is not fully applied';
  end if;
  if exists (select 1 from ledger.usage_lines)
    or exists (select 1 from ledger.operations where kind in ('usage_storage', 'usage_email')) then
    raise exception '0393 rollback refused: usage lines or usage charges exist';
  end if;
end
$guard$;

drop function ledger.charge_usage(uuid, text, text, text, bigint, timestamptz, timestamptz, text, text);
drop function ledger._usage_line_json(ledger.usage_lines);
drop function ledger._usage_price(bigint, ledger.usage_rates);
drop function ledger._usage_rate_at(text, timestamptz);
drop function ledger.reverse(uuid, text, text, text);
alter function ledger._reverse_pre_0393(uuid, text, text, text) rename to reverse;
drop table ledger.usage_lines;
drop table ledger.usage_rates;
drop function ledger._usage_time(timestamptz);
drop function atum_private.usage_line_guard();
drop function atum_private.usage_rate_guard();
drop function ledger._usage_rate_lock(text, boolean);

do $restore$
declare v_definition text; v_acl aclitem[]; v_grantee text;
begin
  select definition into v_definition from atum_private.usage_billing_predecessors
    where object_name = 'ledger.charge(uuid,bigint,text,text,text)';
  execute v_definition;
  if md5((select prosrc from pg_proc where oid = 'ledger.charge(uuid,bigint,text,text,text)'::regprocedure))
      <> '1129f27bc4b419c10cee34801b2a75d0' then
    raise exception '0393 rollback refused: restored ledger.charge is not 0314''s body';
  end if;
  -- The renamed predecessor keeps its bytes; give back exactly the grants it had.
  select acl into v_acl from atum_private.usage_billing_predecessors
    where object_name = 'ledger.reverse(uuid,text,text,text)';
  revoke all on function ledger.reverse(uuid, text, text, text) from public;
  for v_grantee in select coalesce(r.rolname, 'public') from aclexplode(v_acl) x
      left join pg_roles r on r.oid = x.grantee
      where x.privilege_type = 'EXECUTE' and x.grantee <> (select proowner from pg_proc
        where oid = 'ledger.reverse(uuid,text,text,text)'::regprocedure) loop
    execute format('grant execute on function ledger.reverse(uuid, text, text, text) to %s',
      case v_grantee when 'public' then 'public' else quote_ident(v_grantee) end);
  end loop;
  if md5((select prosrc from pg_proc where oid = 'ledger.reverse(uuid,text,text,text)'::regprocedure))
      not in ('a34c167615984faaf0768e349c8d2e4e', 'd3f2c57fee64eaa681d875a71f4ed249')
    or exists ((select * from aclexplode((select proacl from pg_proc
        where oid = 'ledger.reverse(uuid,text,text,text)'::regprocedure)) except select * from aclexplode(v_acl))
      union all (select * from aclexplode(v_acl) except select * from aclexplode((select proacl from pg_proc
        where oid = 'ledger.reverse(uuid,text,text,text)'::regprocedure)))) then
    raise exception '0393 rollback refused: restored ledger.reverse differs from its predecessor';
  end if;
  select definition into v_definition from atum_private.usage_billing_predecessors
    where object_name = 'ledger.operations.operations_kind_check';
  alter table ledger.operations drop constraint operations_kind_check;
  execute 'alter table ledger.operations add constraint operations_kind_check ' || v_definition;
end
$restore$;
drop function ledger._usage_accounts(uuid);
drop table atum_private.usage_billing_predecessors;

commit;
