begin;
drop function if exists atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint);
drop function if exists atum.host_google_route(uuid,uuid,text,uuid,uuid,bigint,text,text,text,boolean);
delete from atum_private.agent_runtime_google_fences where route_digest in
 (select digest from atum_private.google_model_routes where providers=array['atum_nguyet_thuc_zdr']);
delete from atum_private.google_model_routes where providers=array['atum_nguyet_thuc_zdr'];
delete from atum_private.provider_connection_policy where provider='atum_nguyet_thuc_zdr';
commit;
