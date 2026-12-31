-- Removes the withdrawal fence. Grants already cancelled stay cancelled, turns
-- already ended stay ended, and no receipt is deleted.
begin;
set local lock_timeout = '5s';
drop trigger scoped_work_account_off on atum_private.work_account_consents;
drop trigger scoped_work_plan_off on atum_private.work_consents;
drop trigger scoped_work_grants_cancelled on atum_private.company_base_mac_grants;
drop function atum.scoped_work_reply_check(text,text,text,jsonb,jsonb);
drop function atum.scoped_work_cleared_targets(uuid,bigint,uuid);
drop function atum.scoped_work_withdrawn_targets(uuid,text,bigint,uuid);
drop function atum.scoped_work_stop_route(text,text,text,text,uuid);
drop function atum_private.scoped_work_targets(uuid[]);
drop function atum_private.scoped_work_bound_route(atum_private.company_base_mac_grants,boolean);
drop function atum_private.scoped_work_consent_off();
drop function atum_private.scoped_work_grants_cancelled();
drop function atum_private.scoped_work_turn_close(uuid);
drop function atum_private.scoped_work_plan(text);
drop index atum_private.company_base_mac_grants_stopped;
-- Restore the two amended functions. Each edit needs exactly one matching
-- predecessor, including during rollback.
do $patch$
declare
  row record;
  definition text;
begin
  for row in select * from (values
    ('atum.scoped_work_route(text,text,text,text,uuid,text,text)',
      $before$select * into g from atum_private.company_base_mac_grants where turn_id = t.id;$before$,
      $after$if p_grant is null then
    select * into g from atum_private.company_base_mac_grants where turn_id = t.id;
  else
    select * into g from atum_private.company_base_mac_grants where turn_id = t.id for update;
    select x.* into t from atum_private.company_turns x
      where x.id = g.turn_id and x.admitted and x.state = 'open' and x.disposition = 'pending'
        and x.expires_at > pg_catalog.clock_timestamp();
    if not found or atum_private.company_turn_authority(t) is not true
       or atum_private.company_turn_room_proved(t) is not true then raise exception 'matrix_denied'; end if;
  end if;$after$),
    ('atum.company_base_mac_grant_revoke(uuid,uuid,text)',
      $before$if p_grant_id is not null then$before$,
      $after$perform 1 from atum_private.company_base_macs where company_id = p_company for share;
  perform 1 from atum_private.company_base_mac_grants
    where company_id = p_company and (p_grant_id is null or grant_id = p_grant_id)
      and (state = 'issued' or (state = 'redeemed' and cancel_requested_at is null))
    order by turn_id for update;
  v_now := pg_catalog.clock_timestamp();
  if p_grant_id is not null then$after$)
  ) as edits(signature,replacement,original)
  loop
    definition := pg_catalog.pg_get_functiondef(row.signature::regprocedure);
    if pg_catalog.array_length(pg_catalog.string_to_array(definition,row.original),1) <> 2 then
      raise exception 'unexpected definition: %', row.signature;
    end if;
    execute pg_catalog.replace(definition,row.original,row.replacement);
  end loop;
end $patch$;
notify pgrst, 'reload schema';
commit;
