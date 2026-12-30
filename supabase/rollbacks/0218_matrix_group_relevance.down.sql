begin;
drop function atum.matrix_group_route_resolve(uuid,text,text,uuid,jsonb,uuid,bigint,boolean,text);
drop function atum.matrix_group_route_claim(uuid,text,text,jsonb,text);
drop table atum.matrix_group_routes;
commit;
