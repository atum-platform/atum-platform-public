-- Application/route/flag rollback happens first. Retain logical channels and
-- their request ledger so a later repair can reconcile any Matrix room effect.
begin;
revoke execute on function atum.company_channel_command(uuid,text,uuid,uuid,jsonb)
  from service_role;
commit;
