import type { MedusaRequest, MedusaResponse } from "@medusajs/framework/http";
import { principal, publicValue, sendError, service } from "../../_shared";

// The person's usable hatch credit, or null: the signed projection the Shell hands to
// atum.matrix_pet_rounds_left so a paid credit can draft outside the free subsidy caps.
export async function GET(req: MedusaRequest, res: MedusaResponse) {
  try {
    const owner = principal(req);
    res.json(publicValue(await service(req).petCredit(owner.principal)));
  } catch (error) {
    sendError(res, error);
  }
}
