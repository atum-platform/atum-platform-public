import type { Pool } from "pg";

/** Read-only, one snapshot. Account-wide skills apply to every assistant of this owner. */
export async function assistantPaidContent(
  db: Pick<Pool, "query">,
  principal: string,
  assistantId: string,
): Promise<boolean> {
  const { rows } = await db.query(
    `select exists (
      select 1 from atum_store.entitlement e
      join atum_store.purchase p on p.id=e.purchase_id and p.principal=e.principal
      where e.principal=$1 and (e.assistant_id is null or e.assistant_id=$2)
        and e.kind in ('skill','agent') and e.state='active'
        and p.amount_micro_protons>0 and p.ledger_settled
        and p.state in ('granted','completed') and p.refusal_code is null
        and p.reversal_reason is null
        and (e.subscription_state is null or
          (e.subscription_state in ('active','cancelled') and e.renew_at>now()))
    ) as has_paid_content`,
    [principal, assistantId],
  );
  if (typeof rows[0]?.has_paid_content !== "boolean")
    throw new Error("store_paid_content_unavailable");
  return rows[0].has_paid_content;
}
