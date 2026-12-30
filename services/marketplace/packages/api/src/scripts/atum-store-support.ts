import type { ExecArgs } from "@medusajs/framework/types";
import { Pool } from "pg";
import { ATUM_STORE_MODULE, AtumStoreService } from "../modules/atum-store/service";
import {
  parseSupportCommand,
  runSupport,
  supportJson,
  type PlatformPort,
  type StorePort,
} from "../modules/atum-store/support";

/**
 * Operator support and refunds, run only through deploy/marketplace/aws/operator.sh
 * (lookup, refunds-due, refund-purchase, refund-topup, refund-transferred). Dry run unless
 * ATUM_SUPPORT_APPLY=yes. ATUM_STORE_REVERSAL_DSN is the platform database as
 * ledger_operator (migration 0190); it never lives in the routine Marketplace env.
 * The result is one `SUPPORT {...}` line without credentials, keys or pet content.
 */
export default async function atumStoreSupport({ container }: ExecArgs) {
  const command = parseSupportCommand(process.env);
  const platformDsn = process.env.ATUM_STORE_REVERSAL_DSN;
  const storeDsn = process.env.DATABASE_URL;
  if (!platformDsn || !storeDsn) throw new Error("ATUM_STORE_REVERSAL_DSN and DATABASE_URL are required");
  // TLS comes from the DSN: host-operator.sh pins it to Supabase's root (verify-full).
  const platformPool = new Pool({ connectionString: platformDsn, max: 2 });
  const storePool = new Pool({ connectionString: storeDsn, max: 2 });
  // Reads run in read-only transactions; only the two refund functions and the
  // Store reversal write.
  const read = async (pool: Pool, sql: string, args: unknown[]) => {
    const client = await pool.connect();
    try {
      await client.query("begin read only");
      const result = await client.query(sql, args);
      await client.query("commit");
      return result.rows;
    } catch (error) {
      await client.query("rollback").catch(() => undefined);
      throw error;
    } finally {
      client.release();
    }
  };
  const platform: PlatformPort = {
    async lookup(query) {
      return (await read(platformPool, "select atum.operator_support_lookup($1) result", [query]))[0].result;
    },
    async refundsDue(days) {
      return (await read(platformPool, "select atum.operator_refunds_due($1::integer) result", [days]))[0].result;
    },
    async balances(principal) {
      try {
        return (await read(platformPool, "select ledger.balances($1::uuid) result", [principal]))[0].result;
      } catch {
        return null; // not a human principal: the seller may be a house account
      }
    },
    async topupRefund(input) {
      const { rows } = await platformPool.query(
        "select atum.operator_topup_refund($1::bigint,$2,$3,$4,$5::bigint,$6,$7,$8::bigint) result",
        [input.orderCode, input.category, input.requestId, input.actor, input.receivedVnd,
          input.incomingReference, input.apply, input.wrongAmountVnd],
      );
      return rows[0].result;
    },
    async topupTransferred(input) {
      const { rows } = await platformPool.query(
        "select atum.operator_topup_refund_transferred($1,$2,$3) result",
        [input.requestId, input.bankReference, input.actor],
      );
      return rows[0].result;
    },
  };
  const purchaseSql = `select p.*,
      (select jsonb_agg(to_jsonb(e) - 'renewal_offer_version') from atum_store.entitlement e where e.purchase_id=p.id) entitlements,
      (select jsonb_agg(jsonb_build_object('request_id',pp.request_id,'state',pp.state))
         from atum_store.pet_publication pp join atum_store.entitlement e on e.id=pp.credit_entitlement_id
        where e.purchase_id=p.id) publications
    from atum_store.purchase p`;
  const service = (container.resolve(ATUM_STORE_MODULE) as AtumStoreService).forRequest(container);
  const store: StorePort = {
    async purchase(id) {
      return (await read(storePool, `${purchaseSql} where p.id=$1`, [id]))[0] ?? null;
    },
    async purchasesFor(principal) {
      return read(storePool, `${purchaseSql} where p.principal=$1 order by p.created_at desc limit 100`, [principal]);
    },
    reverse: (id, reason, actor) => service.reversePurchase(id, reason, actor),
  };
  try {
    console.log("SUPPORT " + supportJson(await runSupport(command, { platform, store })));
  } finally {
    await Promise.allSettled([platformPool.end(), storePool.end()]);
  }
}
