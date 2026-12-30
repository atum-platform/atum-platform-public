-- Roll back 0280 agent-home slice 1 platform authority.
begin;
set local lock_timeout = '10s';

drop trigger if exists agent_home_mac_key_sync on atum_private.device_services;

drop function if exists atum.agent_home_mac_executor_key(uuid,uuid,text);
drop function if exists atum.agent_home_publication_enqueue(uuid,uuid,jsonb,text,boolean);
drop function if exists atum.agent_home_erase(uuid,uuid,jsonb);
drop function if exists atum.agent_home_restore(uuid,uuid,jsonb);
drop function if exists atum.agent_home_readiness_report(uuid,uuid,jsonb);
drop function if exists atum.agent_home_checkpoint_commit(uuid,uuid,jsonb);
drop function if exists atum.agent_home_checkpoint_reserve(uuid,uuid,jsonb);
drop function if exists atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean);
drop function if exists atum.agent_home_move_supersede(uuid,uuid,jsonb);
drop function if exists atum.agent_home_move_abort(uuid,uuid,jsonb);
drop function if exists atum.agent_home_move_commit(uuid,uuid,jsonb);
drop function if exists atum.agent_home_move_drain_ack(uuid,uuid,jsonb);
drop function if exists atum.agent_home_move_request(uuid,uuid,jsonb);
drop function if exists atum.matrix_agent_home_read(uuid,uuid);

drop function if exists atum_private.agent_home_ensure(uuid,uuid);
drop function if exists atum_private.agent_home_replay_admit(uuid,text,jsonb);
drop function if exists atum_private.agent_home_current_executor(uuid,uuid);
drop function if exists atum_private.agent_home_owned(uuid,uuid);
drop function if exists atum_private.agent_home_mac_key_sync();
drop function if exists atum_private.agent_home_placement_json(atum_private.agent_home_placements);
drop function if exists atum_private.agent_home_move_json(atum_private.agent_home_moves);
drop function if exists atum_private.agent_home_location(text,uuid);

alter table if exists atum_private.agent_home_placements
  drop constraint if exists agent_home_active_move_fk;
drop table if exists atum_private.agent_home_publication_outbox;
drop table if exists atum_private.agent_home_readiness;
drop table if exists atum_private.agent_home_executor_replays;
drop table if exists atum_private.agent_home_mac_executor_keys;
drop table if exists atum_private.agent_home_tombstones;
drop table if exists atum_private.agent_home_checkpoints;
drop table if exists atum_private.agent_home_moves;
drop table if exists atum_private.agent_home_placements;
drop table if exists atum_private.agent_home_policies;

commit;
