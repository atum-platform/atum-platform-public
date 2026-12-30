begin;

drop function if exists atum.chat_memory_list_admitted(text, text);
drop function if exists atum.company_base_mac_admitted(text, text, text, uuid, bigint, integer);
drop function if exists atum.company_board_wave_a_admitted(text, text, text, uuid, uuid, jsonb);
drop function if exists atum.company_bot_fleet_admitted(text, text, text, uuid, uuid, uuid, uuid, bigint, jsonb);
drop function if exists atum.company_people_roles_admitted(text, text, text, uuid, text, bigint, jsonb);
drop function if exists atum.matrix_contacts_admitted(text, text, text, uuid, bigint, text, text, text, text, jsonb, text);
drop function if exists atum.matrix_app_connection_states_batch(uuid, uuid[]);

notify pgrst, 'reload schema';
commit;
