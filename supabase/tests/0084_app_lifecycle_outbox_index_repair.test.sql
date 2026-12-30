begin;
create extension if not exists pgtap with schema extensions;
select plan(4);

-- The two unique indexes 0058 defines must exist whether 0058 created them or
-- 0084 repaired them; an environment missing either would let duplicate
-- identity events or duplicate (installation, epoch) rows into the outbox.
select has_index('atum','app_claim_lifecycle_outbox','app_lifecycle_outbox_identity_event_key',
  array['identity_event_id'],
  'identity-event uniqueness index exists on the lifecycle outbox');
select index_is_unique('atum','app_claim_lifecycle_outbox','app_lifecycle_outbox_identity_event_key',
  'identity-event index is unique');
select has_index('atum','app_claim_lifecycle_outbox','app_lifecycle_outbox_installation_epoch_key',
  array['installation_id','link_epoch'],
  'installation/epoch uniqueness index exists on the lifecycle outbox');
select index_is_unique('atum','app_claim_lifecycle_outbox','app_lifecycle_outbox_installation_epoch_key',
  'installation/epoch index is unique');

select * from finish();
rollback;
