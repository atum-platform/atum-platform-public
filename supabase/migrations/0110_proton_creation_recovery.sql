-- A claimed POST is never retried. Pin its expiration before dispatch, and
-- release only definite pre-dispatch/authentication failures. A timeout/404
-- remains reconciliation work; elapsed time is not evidence of non-payment.
alter table atum_private.proton_commercial_settings add constraint proton_checkout_requires_spending
  check(not checkout_enabled or spending_enabled);
alter table atum_private.proton_orders add column creation_expires_at timestamptz;
create table atum_private.proton_creation_rejections (
  order_id uuid primary key references atum_private.proton_orders(id),
  reason text not null check(reason in ('provider_unauthorized','provider_forbidden','deadline_elapsed_before_post')),
  created_at timestamptz not null default now()
);
create trigger proton_creation_rejections_append_only before update or delete on atum_private.proton_creation_rejections
  for each row execute function atum.guard_action_append_only();
alter table atum_private.proton_creation_rejections enable row level security;
revoke all on atum_private.proton_creation_rejections from public,anon,authenticated,service_role;

create or replace function atum.claim_proton_order_creation(target_order_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare order_row atum_private.proton_orders%rowtype; claimed boolean:=false;
begin
  select * into order_row from atum_private.proton_orders where id=target_order_id for update;
  if order_row.id is null then raise exception 'not_found' using errcode='P0002'; end if;
  if not order_row.creation_claimed and order_row.status='creating' then
    if not (select checkout_enabled and spending_enabled from atum_private.proton_commercial_settings where singleton) then
      raise exception 'checkout_unavailable' using errcode='55000';
    end if;
    update atum_private.proton_orders set creation_claimed=true,creation_expires_at=now()+interval '30 minutes'
      where id=target_order_id returning * into order_row;
    claimed:=true;
  end if;
  return jsonb_build_object('claimed',claimed,'order',atum_private.proton_order_projection(order_row)
    || jsonb_build_object('provider_id',order_row.provider_id,'checkout_origin',order_row.checkout_origin,
      'creation_expires_at',order_row.creation_expires_at));
end;
$$;

-- Service authority supplies a narrow proven rejection, never a guessed
-- business error. Late verified paid evidence still wins in record_proton_payment.
create function atum.record_proton_creation_rejection(target_order_id uuid,target_reason text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare order_row atum_private.proton_orders%rowtype;
begin
  if target_reason is null or target_reason not in ('provider_unauthorized','provider_forbidden','deadline_elapsed_before_post') then
    raise exception 'invalid_request' using errcode='22023';
  end if;
  select * into order_row from atum_private.proton_orders where id=target_order_id for update;
  if order_row.id is null then raise exception 'not_found' using errcode='P0002'; end if;
  if order_row.status<>'creating' or order_row.provider_id is not null then return atum_private.proton_order_projection(order_row); end if;
  if not order_row.creation_claimed or order_row.creation_expires_at is null then
    raise exception 'payment_reconciliation_pending' using errcode='55000';
  end if;
  if target_reason='deadline_elapsed_before_post' and order_row.creation_expires_at>now() then
    raise exception 'invalid_request' using errcode='22023';
  end if;
  insert into atum_private.proton_creation_rejections(order_id,reason) values(target_order_id,target_reason);
  update atum_private.proton_orders set status='cancelled' where id=target_order_id returning * into order_row;
  return atum_private.proton_order_projection(order_row);
end;
$$;
revoke all on function atum.record_proton_creation_rejection(uuid,text) from public,anon,authenticated,service_role;
grant execute on function atum.record_proton_creation_rejection(uuid,text) to service_role;
