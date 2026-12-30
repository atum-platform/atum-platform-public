-- Do not discard a used claim and let another Mac replace its identity.
do $$ begin
  if exists(select 1 from atum_private.matrix_agent_initializers) then
    raise exception '0147: initializer claims exist; preserve them and roll forward';
  end if;
end $$;
drop function atum.matrix_agent_identity(uuid,uuid);
drop table atum_private.matrix_agent_initializers;
