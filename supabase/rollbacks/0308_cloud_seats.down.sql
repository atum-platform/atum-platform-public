-- Rollback of 0308: drop atum.cloud_seats(). It holds no data. The monitor treats an unreadable seat count as "no seat
-- metrics" (the seats alarm then reads INSUFFICIENT_DATA, never a breach), so the Lambda may stay as it is. A repeated
-- rollback is a no-op. The schema USAGE grant to ledger_monitor stays: 0236 owns it.
begin;
set local lock_timeout = '5s';
drop function if exists atum.cloud_seats();
commit;
