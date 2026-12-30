begin;
set local lock_timeout='10s';

drop function if exists atum.company_board_view(uuid,uuid);

commit;
