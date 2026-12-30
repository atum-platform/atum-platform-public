import { NextResponse } from "next/server";
import { createServiceRoleClient } from "@/lib/supabase/service";
import {
  protonPayOS,
  reconcileProtonOrder,
  verifyProtonWebhook,
} from "@/lib/proton-payos";
import { matrixProtonDatabase } from "@/lib/matrix-proton-checkout";
export const runtime = "nodejs";
export const maxDuration = 30;
const headers = { "cache-control": "no-store" };
export async function POST(request: Request) {
  const payos = protonPayOS();
  const db = createServiceRoleClient()?.schema("atum");
  if (!payos || !db)
    return NextResponse.json(
      { error: "unavailable" },
      { status: 503, headers },
    );
  const raw = await request.text();
  if (Buffer.byteLength(raw, "utf8") > 32768)
    return NextResponse.json(
      { error: "invalid_webhook" },
      { status: 413, headers },
    );
  let orderCode: number | null;
  try {
    orderCode = await verifyProtonWebhook(payos, JSON.parse(raw));
  } catch {
    return NextResponse.json(
      { error: "invalid_webhook" },
      { status: 400, headers },
    );
  }
  if (orderCode === null)
    return NextResponse.json({ received: true }, { headers });
  // Native Matrix orders own PayOS's code sequence and their owner is an
  // atum.principal. The lookup carries no caller-selected owner and nothing is
  // credited without a signed GET.
  const { data: nativeOrder, error: nativeError } = await db.rpc(
    "matrix_proton_topup_for_provider",
    { p_order_code: orderCode },
  );
  if (nativeError)
    return NextResponse.json(
      { error: "unavailable" },
      { status: 503, headers },
    );
  if (nativeOrder) {
    const nativeDb = matrixProtonDatabase(async (name, args) => {
      const { data, error } = await (db as any).rpc(name, args);
      if (error) throw new Error(error.message);
      return data;
    });
    const result = await reconcileProtonOrder(nativeDb, payos, nativeOrder);
    return NextResponse.json(
      result.reconciliation_pending
        ? { error: "reconciliation_pending" }
        : { received: true },
      { status: result.reconciliation_pending ? 503 : 200, headers },
    );
  }
  // The legacy desktop wallet checkout was retired on 2026-10-05
  // (docs/archive/legacy-desktop-checkout). Its order lookup is revoked, so a
  // code that is not a native Matrix order is a signed merchant probe or
  // another product's order: acknowledge it without creating or crediting
  // anything. Log the code (an identifier, never payer data) so a late payment
  // for a retired legacy order would be visible rather than silent.
  console.warn("atum_payos_unknown_order_code", { order_code: orderCode });
  return NextResponse.json({ received: true }, { headers });
}
