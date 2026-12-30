begin;

drop function if exists atum.company_work_capabilities_list(uuid);
drop function if exists atum.company_work_client_identity_admitted(text, text, text, uuid, text, uuid, integer, integer, integer, boolean);
drop function if exists atum.company_work_admitted(text, text, text, uuid, text, jsonb, integer, integer, boolean);
drop function if exists atum.work_phone_revoke_admitted(text, text, text, uuid, integer, integer, boolean);
drop function if exists atum.work_phone_mint_admitted(text, text, text, uuid, uuid, text, integer, integer, boolean);
drop function if exists atum.work_phone_hosts_admitted(text, text, text, uuid, integer, integer, boolean);

notify pgrst, 'reload schema';
commit;
