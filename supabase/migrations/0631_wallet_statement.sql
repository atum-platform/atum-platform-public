-- Display only. Preserve the hold and Apple event cursors. No money movement.
begin;
do $guard$
begin
  if (select md5(prosrc) from pg_proc
      where oid='atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)'::regprocedure)
      is distinct from '427eaa346f0ef603b04315e42333fe71' then
    raise exception '0631 wallet history predecessor drift';
  end if;
end $guard$;

create or replace function atum.matrix_wallet_history(p_owner uuid,p_limit integer,p_before_at timestamptz,p_before_id uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare a ledger.principal_accounts; result jsonb;
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active';
  if not found then raise exception 'matrix_denied'; end if;
  if p_limit is null or p_limit not between 1 and 101 or (p_before_at is null)<>(p_before_id is null) then raise exception 'matrix_invalid'; end if;
  select * into a from ledger.principal_accounts where principal=p_owner;
  if not found then return '[]'::jsonb; end if;
  with holds as (
    select h.id,h.created_at at,h.purpose kind,case h.state when 'open' then 'pending' when 'settled' then 'charged' else 'released' end status,
      case h.state when 'open' then -h.amount when 'settled' then -h.charged else 0 end amount,
      case when h.purpose='purchase' and h.state='settled' then c.reference end reference,h.closed_at
    from ledger.holds h left join ledger.operations c on c.id=h.closed_by where h.principal=p_owner
      and (p_before_at is null or (h.created_at,h.id)<(p_before_at,p_before_id))
  ), operation_moves as (
    select (t.metadata->>'operation')::uuid id,max(e.created_at) at,
      case t.metadata->>'kind' when 'topup' then 'topup' when 'grant_promo' then 'grant'
        when 'settle_purchase' then 'sale' when 'agent_hire' then 'agent_hire'
        when 'agent_hire_renewal' then 'agent_hire_renewal'
        when 'usage_model' then 'usage' when 'usage_storage' then 'usage'
        when 'usage_email' then 'usage' when 'usage_embedding' then 'usage' when 'usage_pet' then 'usage'
        when 'company_member_transfer' then 'company_transfer' else 'reversal' end kind,
      sum(e.amount)::bigint amount,
      -- Keep existing public references (including company ID). Never project
      -- provider-key digests or clawback source operation IDs.
      max(t.metadata->>'reference') filter (where t.metadata->>'kind' in
        ('topup','grant_promo','settle_purchase','reverse','agent_hire','agent_hire_renewal','company_member_transfer')) reference
    from ledger.pgledger_entries e join ledger.pgledger_transfers t on t.id=e.transfer_id
    -- One operation can spend multiple buckets. Exclude hold, release and
    -- settle_usage transfers because the holds CTE already accounts for them.
    where e.account_id in(a.paid,a.earned,a.promo) and t.metadata->>'kind' in
      ('topup','grant_promo','settle_purchase','reverse','agent_hire','agent_hire_renewal','company_member_transfer',
       'usage_model','usage_storage','usage_email','usage_embedding','usage_pet','claw_back')
    group by t.metadata->>'operation',t.metadata->>'kind'
  ), classified as (
    select *,case when kind in ('topup','grant') and reference ~ '^apple-(production|sandbox):[0-9]{1,32}$'
      then reference end apple_reference from operation_moves
  ), moved as (
    select id,at,kind,case when kind='usage' then 'charged' else 'completed' end status,
      amount,reference,null::timestamptz closed_at
    from classified where apple_reference is null
    union all
    -- Collapse both Production legs (or the single Sandbox leg) before pagination.
    -- The newest underlying operation supplies a deterministic time/id cursor.
    select (array_agg(id order by at desc,id desc))[1],max(at),'topup','completed',
      sum(amount)::bigint,null::text,null::timestamptz
    from classified where apple_reference is not null group by apple_reference
  ), activity as (select * from holds union all select * from moved where p_before_at is null or (at,id)<(p_before_at,p_before_id))
  select coalesce(jsonb_agg(jsonb_build_object('id',x.id,'at',x.at,'kind',x.kind,'status',x.status,
    'amount',x.amount,'reference',case when x.reference ~ '^apple-(production|sandbox):' then null else x.reference end,'closed_at',x.closed_at) order by x.at desc,x.id desc),'[]'::jsonb)
    into result from(select * from activity order by at desc,id desc limit p_limit)x;
  return result;
end $$;

commit;
