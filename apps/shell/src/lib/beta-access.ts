export type BetaAccess = "granted" | "denied" | "unavailable";

type BetaAccessClient = {
  schema: (name: string) => {
    rpc: (name: string) => PromiseLike<{ data: unknown; error: unknown }>;
  };
};

export function closedBetaEnabled(
  environment: Readonly<Record<string, string | undefined>> = process.env,
) {
  return environment.ATUM_CLOSED_BETA_ENABLED === "true";
}

/**
 * The database is the authority. `atum.has_beta_access()` answers only about the
 * calling user and reads the private enforcement flag with definer rights, so a
 * denied caller cannot distinguish "gate off" from "I hold a grant".
 *
 * An unreachable gate returns `unavailable` rather than `denied`: the caller
 * decides whether to fail open or closed, exactly as the membership check does.
 */
export async function betaAccess(client: BetaAccessClient): Promise<BetaAccess> {
  try {
    const { data, error } = await client.schema("atum").rpc("has_beta_access");
    if (error || typeof data !== "boolean") return "unavailable";
    return data ? "granted" : "denied";
  } catch {
    return "unavailable";
  }
}
