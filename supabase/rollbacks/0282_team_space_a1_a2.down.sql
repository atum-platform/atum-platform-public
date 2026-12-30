-- 0282 rollback: remove only the additive schema-version-7 read RPCs. No data,
-- mutation wire, admission state, or invitation attempt is owned by 0282.
begin;
set local lock_timeout='10s';

do $guard$ begin
  if to_regprocedure('atum.company_channel_read_v16(uuid,text,uuid,uuid)') is null
    or to_regprocedure('atum.company_invitation_self_read_v16(uuid)') is null then
    raise exception '0282 rollback refused: expected read authority is missing';
  end if;
end $guard$;

drop function atum.company_invitation_self_read_v16(uuid);
drop function atum.company_channel_read_v16(uuid,text,uuid,uuid);

commit;
