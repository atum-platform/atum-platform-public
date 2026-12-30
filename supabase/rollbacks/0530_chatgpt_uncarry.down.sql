-- Rollback of 0530 (ChatGPT un-carry, platform side).
-- This removes the ONE entry point that retires an account (`atum.chatgpt_uncarry`), so no further account can be moved. It deliberately
-- keeps everything that holds an account already moved: the `chatgpt_work_home` ratchet, the two fence triggers and the status function
-- (`work`, and "count only connected rows"). Plan §12: "Never re-enable cloud custody, on rollback or otherwise." There is no file in
-- this repository that reopens it, and a retired account's cloud ciphertext was nulled and cannot come back. Re-applying 0530 after this
-- file is safe (every statement in it tolerates what is kept).
begin;
set local lock_timeout='5s';
drop function if exists atum.chatgpt_uncarry(uuid,jsonb);
commit;
