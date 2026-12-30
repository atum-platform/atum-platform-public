-- In-place VietQR checkout for Proton packs. PayOS returns the bank-transfer
-- details (VietQR payload, BIN, account, holder, transfer memo) only in the
-- create response; a later status read never repeats them. Keep them with the
-- order, write-once from the one claimed POST, and project them only while
-- the order is payable, so the desktop can render the QR card in place
-- instead of opening the PayOS page. Without them the order is unchanged and
-- the desktop falls back to the checkout page.
alter table atum_private.proton_orders
  add column payment_qr_code text
    check (payment_qr_code is null or (length(payment_qr_code) between 1 and 1024 and payment_qr_code !~ '[[:cntrl:]]')),
  add column payment_bank_bin text
    check (payment_bank_bin is null or payment_bank_bin ~ '^[0-9]{6}$'),
  add column payment_account_number text
    check (payment_account_number is null or payment_account_number ~ '^[0-9A-Za-z]{1,32}$'),
  add column payment_account_name text
    check (payment_account_name is null or (length(payment_account_name) between 1 and 128 and payment_account_name !~ '[[:cntrl:]]')),
  add column payment_description text
    check (payment_description is null or (length(payment_description) between 1 and 64 and payment_description !~ '[[:cntrl:]]')),
  add constraint proton_order_payment_details_whole check (
    (payment_qr_code is null) = (payment_bank_bin is null)
    and (payment_qr_code is null) = (payment_account_number is null)
    and (payment_qr_code is null) = (payment_account_name is null)
    and (payment_qr_code is null) = (payment_description is null)
  );

-- Same shape as 0106 plus `payment`: null unless the order is pending and the
-- details were captured. The expiry is the one PayOS was given at the POST.
create or replace function atum_private.proton_order_projection(row_value atum_private.proton_orders)
returns jsonb language sql stable set search_path='' as $$
  select jsonb_build_object('id',row_value.id,'package_id',row_value.package_id,
    'amount_vnd',row_value.amount_vnd,'paid_protons',row_value.paid_protons,
    'bonus_protons',row_value.bonus_protons,'total_protons',row_value.paid_protons+row_value.bonus_protons,
    'order_code',row_value.order_code,'status',row_value.status,'checkout_url',row_value.checkout_url,
    'created_at',row_value.created_at,'paid_at',row_value.paid_at,
    'payment',case when row_value.status='pending' and row_value.payment_qr_code is not null
      and row_value.creation_expires_at is not null then jsonb_build_object(
        'qr_code',row_value.payment_qr_code,'bank_bin',row_value.payment_bank_bin,
        'account_number',row_value.payment_account_number,'account_name',row_value.payment_account_name,
        'description',row_value.payment_description,'expires_at',row_value.creation_expires_at)
      else null end);
$$;

-- Service authority records what the signed create response returned for this
-- exact order code and amount. Write-once: PayOS issues one link per order
-- code, so a second answer is ignored rather than trusted over the first.
create function atum.record_proton_payment_details(target_order_id uuid,target_order_code bigint,
  target_amount_vnd bigint,target_qr_code text,target_bank_bin text,target_account_number text,
  target_account_name text,target_description text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare order_row atum_private.proton_orders%rowtype;
begin
  if target_qr_code is null or target_bank_bin is null or target_account_number is null
    or target_account_name is null or target_description is null then
    raise exception 'invalid_payment' using errcode='22023';
  end if;
  select * into order_row from atum_private.proton_orders where id=target_order_id for update;
  if order_row.id is null then raise exception 'not_found' using errcode='P0002'; end if;
  if target_order_code is null or order_row.order_code<>target_order_code
    or target_amount_vnd is null or order_row.amount_vnd<>target_amount_vnd then
    raise exception 'payment_mismatch' using errcode='22023';
  end if;
  if not order_row.creation_claimed then
    raise exception 'payment_reconciliation_pending' using errcode='55000';
  end if;
  if order_row.payment_qr_code is not null or order_row.status not in ('creating','pending') then
    return atum_private.proton_order_projection(order_row);
  end if;
  update atum_private.proton_orders set payment_qr_code=target_qr_code,payment_bank_bin=target_bank_bin,
    payment_account_number=target_account_number,payment_account_name=target_account_name,
    payment_description=target_description
    where id=order_row.id returning * into order_row;
  return atum_private.proton_order_projection(order_row);
end;
$$;
revoke all on function atum.record_proton_payment_details(uuid,bigint,bigint,text,text,text,text,text)
  from public,anon,authenticated,service_role;
grant execute on function atum.record_proton_payment_details(uuid,bigint,bigint,text,text,text,text,text) to service_role;
