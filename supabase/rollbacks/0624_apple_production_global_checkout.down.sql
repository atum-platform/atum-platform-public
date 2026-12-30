-- Roll back 0624's checkout opening: close Production checkout and restore the
-- 0439/0570 pre-launch CHECK. A closed environment issues no new appAccountToken
-- and reports checkoutOpen=false, so no new purchase can bind.
-- Deliberately kept: the two Production SKUs stay enabled and d1 keeps accepting
-- any well-formed storefront, so purchases already in flight still settle.
-- Disabling a SKU would set disabled_at and permanently retire its Apple ID
-- (apple_product_guard); do that only by a separate owner decision.
begin;
set local lock_timeout='5s';
set local statement_timeout='60s';
update atum_private.apple_checkout_settings set apple_checkout_enabled=false where environment='production';
do $gate$
begin
  if not exists(select 1 from pg_constraint where conrelid='atum_private.apple_checkout_settings'::regclass
    and contype='c' and pg_get_expr(conbin,conrelid)='((environment = ''sandbox''::text) OR (NOT apple_checkout_enabled))') then
    alter table atum_private.apple_checkout_settings
      add constraint apple_checkout_settings_check check(environment='sandbox' or not apple_checkout_enabled);
  end if;
end $gate$;
comment on column atum_private.apple_checkout_settings.apple_checkout_enabled is
  '0624 rolled back: Production checkout closed pending a separate owner decision.';
commit;
