-- 0249 rollback: drop the destination-choice record. It only adds objects, so the reversal is a plain
-- drop. Never discard an accepted owner choice or cap: the rollback refuses while any Mac destination
-- choice or a stored daily cap exists. The agent-wide revision counters and replay rows are derived
-- state and go with the tables; a cloud choice lives in 0226's matrix_model_choices and is untouched.
-- Forward migration: supabase/migrations/0249_model_destination_choice.sql. A repeat is a no-op.
begin;

do $$ begin
  -- A repeat finds the tables gone; a plain AND over the table references would fail to plan, so branch first.
  if to_regclass('atum_private.matrix_model_destination_choices') is not null then
    if exists(select 1 from atum_private.matrix_model_destination_choices)
        or exists(select 1 from atum_private.matrix_model_destination_state where daily_protons is not null) then
      raise exception '0249 rollback refused: accepted destination choice or daily cap exists';
    end if;
  end if;
end $$;

drop function if exists atum.matrix_model_daily_cap_write(uuid,uuid,jsonb);
drop function if exists atum.matrix_model_destination_write(uuid,uuid,jsonb);
drop function if exists atum.matrix_model_destination_read(uuid,uuid);
drop trigger if exists matrix_model_destination_bump on atum_private.matrix_model_choices;
drop function if exists atum_private.matrix_model_destination_gate(uuid,uuid,uuid,text,bigint);
drop function if exists atum_private.matrix_model_destination_snapshot(uuid,uuid);
drop function if exists atum_private.matrix_model_destination_bump();
drop table if exists atum_private.matrix_model_destination_requests;
drop table if exists atum_private.matrix_model_destination_choices;
drop table if exists atum_private.matrix_model_destination_state;

commit;
