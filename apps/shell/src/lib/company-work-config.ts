import type { Rpc } from "./matrix-authority.ts";

export function companyS2RuntimeEnabled(env: Record<string, string | undefined> = process.env): boolean {
  return env.ATUM_COMPANY_S2_RUNTIME_ENABLED === "true";
}

export function companyBaseMacEnabled(env: Record<string, string | undefined> = process.env): boolean {
  return env.ATUM_COMPANY_BASE_MAC_ENABLED === "true";
}

export function companyWorkRolloutEnabled(
  env: Record<string, string | undefined> = process.env,
): boolean {
  return env.ATUM_COMPANY_WORK_ENABLED === "true";
}

export function companyWorkTargetAudience(
  env: Record<string, string | undefined> = process.env,
): "internal" | "public" {
  return env.ATUM_COMPANY_WORK_AUDIENCE === "public" ? "public" : "internal";
}

export async function isCompanyWorkCallerEntitled(
  rpc: Rpc,
  ownerPrincipal: string,
  targetAudience: "internal" | "public" = companyWorkTargetAudience(process.env),
): Promise<boolean> {
  const raw = await rpc("roster_policy_effective", { p_owner: ownerPrincipal });
  const policy =
    raw !== null && typeof raw === "object" && !Array.isArray(raw)
      ? (raw as Record<string, unknown>)
      : null;
  if (!policy || (policy.audience !== "internal" && policy.audience !== "public")) {
    return false;
  }
  return policy.audience === "internal" || targetAudience === "public";
}
