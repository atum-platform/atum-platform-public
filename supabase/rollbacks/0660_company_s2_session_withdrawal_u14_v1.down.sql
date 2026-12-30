-- Preserve the 0655 ledger. All transitions made by a claim remain valid.
begin;
drop function atum.company_s2_session_withdrawal_claim(uuid, integer);
drop function atum.company_s2_session_withdrawal_pending();
drop function atum_private.company_s2_session_withdraw_reason(uuid);
notify pgrst, 'reload schema';
commit;
