-- Remove the batch contact-handle read. No table or data is touched; a client that still calls
-- /aliases/contacts gets 503 from the Shell and shows names without handles.
begin;
set local lock_timeout = '5s';
drop function atum.alias_directory_contacts(uuid, text[]);
drop function atum_private.alias_contacts_bound(uuid);
commit;
