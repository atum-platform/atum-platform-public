-- Removes the controller's definition read and instructions write. Without them the Shell's
-- two executor definition routes answer 503 and the controller keeps each home's copy.
-- Instructions an agent already saved stay in its definition: they are ordinary card
-- edits, and the card keeps showing and editing them.
begin;

drop function atum.cloud_controller_definition_soul(uuid,uuid,text,bigint,text);
drop function atum.cloud_controller_definition(uuid,uuid,text);
drop function atum_private.cloud_controller_definition_envelope(uuid,jsonb);
drop function atum_private.cloud_controller_assistant(uuid,uuid,text);

commit;
