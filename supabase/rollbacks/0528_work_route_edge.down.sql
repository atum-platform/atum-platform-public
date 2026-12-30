-- Rolls back 0528. Drops the Work edge provisioner's four service functions, its row builder, the socket-shape trigger and helper, and the
-- edge_state column (a mark only; it changes no Work fact, no Mac route and no socket path already stored). A claim still held lapses with its 5-minute lease; Cloudflare objects the provisioner made (the `work-*` DNS records
-- and ingress rules) are NOT removed here: remove them with the provisioner's teardown (or the orphan sweep) before rolling back.
begin;
set local lock_timeout='5s';
drop function atum.work_route_edge_mark(uuid,uuid,text);
drop function atum.work_route_lease(uuid,uuid,boolean);
drop function atum.work_route_claim(uuid,text);
drop function atum.work_route_scan(text);
drop function atum_private.work_edge_row(uuid);
drop trigger work_routes_socket_guard on atum_private.work_routes;
drop function atum_private.work_socket_guard();
drop function atum_private.work_socket_valid(text);
alter table atum_private.work_routes drop column edge_state;
commit;
