import "server-only";

import {NextResponse} from "next/server";
import {runCompanyPrivateCosErasureSweep} from "@/lib/company-private-cos-erasure-runtime";
import {isAuthorizedCronRequest} from "@/lib/cron-auth";

export const runtime="nodejs";
export const maxDuration=60;

type ErasureFailurePhase =
  | "erasure_config"
  | "erasure_store"
  | "erasure_claim_validate"
  | "erasure_inventory_validate"
  | "erasure_progress"
  | "erasure_aws"
  | "erasure_unknown";

type ErasureFailureCode =
  | "not_configured"
  | "store_unavailable"
  | "claim_invalid"
  | "inventory_unavailable"
  | "progress_refused"
  | "sts_unavailable"
  | "sts_invalid"
  | "s3_unavailable"
  | "list_invalid"
  | "delete_incomplete"
  | "scope_invalid"
  | "backup_unavailable"
  | "native_inventory_invalid"
  | "internal";

const CLOSED_ERASURE_ERRORS: Readonly<Record<string, Readonly<{ phase: ErasureFailurePhase; code: ErasureFailureCode }>>> = {
  home_erasure_not_configured: { phase: "erasure_config", code: "not_configured" },
  home_erasure_store_unavailable: { phase: "erasure_store", code: "store_unavailable" },
  home_erasure_claim_invalid: { phase: "erasure_claim_validate", code: "claim_invalid" },
  home_erasure_inventory_unavailable: { phase: "erasure_inventory_validate", code: "inventory_unavailable" },
  home_erasure_progress_refused: { phase: "erasure_progress", code: "progress_refused" },
  home_erasure_sts_unavailable: { phase: "erasure_aws", code: "sts_unavailable" },
  home_erasure_sts_invalid: { phase: "erasure_aws", code: "sts_invalid" },
  home_erasure_s3_unavailable: { phase: "erasure_aws", code: "s3_unavailable" },
  home_erasure_list_invalid: { phase: "erasure_aws", code: "list_invalid" },
  home_erasure_delete_incomplete: { phase: "erasure_aws", code: "delete_incomplete" },
  home_erasure_scope_invalid: { phase: "erasure_aws", code: "scope_invalid" },
  home_erasure_backup_unavailable: { phase: "erasure_aws", code: "backup_unavailable" },
  home_erasure_native_inventory_invalid: { phase: "erasure_inventory_validate", code: "native_inventory_invalid" },
};

function classifyErasureFailure(error: unknown): Readonly<{ phase: ErasureFailurePhase; code: ErasureFailureCode }> {
  const message = error instanceof Error ? error.message : "";
  const exact = CLOSED_ERASURE_ERRORS[message];
  if (exact) return exact;
  if (message.startsWith("home_erasure_backup_unavailable ")) {
    return { phase: "erasure_aws", code: "backup_unavailable" };
  }
  return { phase: "erasure_unknown", code: "internal" };
}

export function GET(request:Request){return POST(request)}
export async function POST(request:Request){
  if(!isAuthorizedCronRequest(request))return NextResponse.json({error:"unauthorized"},{status:401});
  // Operator pause for the destructive worker, separate from the T5 admission flag: turning the flag
  // off stops new erasure requests, but intents already admitted keep progressing unless paused here.
  if((process.env.ATUM_COMPANY_PRIVATE_COS_ERASURE_PAUSED??"").trim()==="true"){
    console.info("company private CoS erasure sweep paused");
    return NextResponse.json({paused:true});
  }
  try{
    const result=await runCompanyPrivateCosErasureSweep();
    console.info("company private CoS erasure sweep",result);
    return NextResponse.json(result);
  }catch(error){
    const diagnostic=classifyErasureFailure(error);
    console.warn("atum_private_cos_erasure_failure",{
      route:"cron/company-private-cos-erasure",
      operation:"sweep",
      phase:diagnostic.phase,
      code:diagnostic.code,
      status:503,
    });
    return NextResponse.json({error:"erasure_unavailable"},{status:503});
  }
}
