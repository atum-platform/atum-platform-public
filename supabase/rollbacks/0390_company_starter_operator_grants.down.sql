-- Roll 0390 back to 0360's starter rule, only before an operator moved money or
-- retired a company. Ledger operations are append-only: a grant is undone with
-- atum.company_operator_grant_reverse (forward), never by this file. Deferral
-- rows are diagnostics and are dropped with their table.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regclass('ledger.company_operator_grants') is null
    or to_regclass('atum_private.company_operator_retirements') is null
    or to_regprocedure('atum.company_operator_grant_promo(text,uuid,uuid,bigint,text)') is null then
    raise exception '0390 rollback refused: migration is not fully applied';
  end if;
  if exists(select 1 from ledger.company_operator_grants)
    or exists(select 1 from atum_private.company_operator_retirements) then
    raise exception '0390 rollback refused: operator grant or retirement receipts exist';
  end if;
  if (select md5(prosrc) from pg_proc
      where oid='atum_private.company_starter_grant_for_identity(bytea)'::regprocedure)
    <> '06331d1e11ace3f4305dd194fc701d6e' then
    raise exception '0390 rollback refused: starter body is not 0390''s';
  end if;
  if to_regprocedure('atum.company_member_revoke_pre_0390(text,uuid,uuid,uuid,uuid,jsonb)') is null
    or (select md5(prosrc) from pg_proc
      where oid='atum.company_member_revoke_pre_0390(text,uuid,uuid,uuid,uuid,jsonb)'::regprocedure)
    <> 'a7a39090252b58675008ecf298bfa73a' then
    raise exception '0390 rollback refused: the 0286 revoke wrapper is not intact';
  end if;
end
$guard$;

drop function atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb);
alter function atum.company_member_revoke_pre_0390(text,uuid,uuid,uuid,uuid,jsonb)
  rename to company_member_revoke;
revoke all on function atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb) to service_role;
drop function atum.company_operator_grant_reverse(text,uuid,text);
drop function atum.company_operator_grant_promo(text,uuid,uuid,bigint,text);
drop function atum.company_operator_retire(text,uuid,uuid,text);
drop function atum.company_operator_funding_plan(uuid);
drop function atum_private.company_operator_args(text,uuid,text);
drop function atum.matrix_allowance_identity_deferred(uuid,text,text);
drop table atum_private.company_operator_retirements;
drop table ledger.company_operator_grants;
drop table ledger.allowance_identity_deferrals;
drop function atum_private.company_starter_live_candidates(bytea,uuid);

-- 0360's exact body (md5 d8ff64c5039c1dd4d9a4162711ecd02d).
create or replace function atum_private.company_starter_grant_for_identity(p_identity_key bytea)
returns boolean language plpgsql set search_path=pg_catalog,pg_temp as $$
declare
  v_candidate record;
  v_amount bigint;
  v_result jsonb;
begin
  if p_identity_key is null or octet_length(p_identity_key)<>32 then
    raise exception 'matrix_invalid';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'company-starter:'||encode(p_identity_key,'hex'),360));
  if exists(select 1 from ledger.company_starter_claims where identity_key=p_identity_key) then
    return false;
  end if;
  select c.company,c.creator into v_candidate
  from ledger.company_starter_candidates c
  join ledger.allowance_identity_bindings b on b.principal=c.creator
  where b.identity_key=p_identity_key
  order by c.company_created_at,c.company
  limit 1;
  if not found then return false;end if;
  select company_starter_amount into strict v_amount from ledger.allowance_policy where singleton;
  v_result:=atum_private.company_funding_grant_promo(
    v_candidate.company,v_amount,'company_starter',
    'company-starter:'||encode(p_identity_key,'hex'));
  insert into ledger.company_starter_claims(identity_key,principal,company,amount,operation)
  values(p_identity_key,v_candidate.creator,v_candidate.company,v_amount,
    (v_result->>'operation')::uuid);
  return true;
end $$;
revoke all on function atum_private.company_starter_grant_for_identity(bytea)
  from public,anon,authenticated,service_role,ledger_service;

do $restored$
begin
  if (select md5(prosrc) from pg_proc
      where oid='atum_private.company_starter_grant_for_identity(bytea)'::regprocedure)
    <> 'd8ff64c5039c1dd4d9a4162711ecd02d' then
    raise exception '0390 rollback failed: 0360 starter body not restored exactly';
  end if;
  if (select md5(prosrc) from pg_proc
      where oid='atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)'::regprocedure)
    <> 'a7a39090252b58675008ecf298bfa73a' then
    raise exception '0390 rollback failed: company_member_revoke is not the 0286 wrapper';
  end if;
end
$restored$;

commit;
