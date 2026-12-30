export type AccountMembershipAccess = "active" | "inactive" | "unavailable";

type MembershipAccessClient = {
  schema: (name: string) => {
    rpc: (name: string) => PromiseLike<{ data: unknown; error: unknown }>;
  };
};

export async function accountMembershipAccess(
  client: MembershipAccessClient,
): Promise<AccountMembershipAccess> {
  try {
    const { data, error } = await client.schema("atum").rpc("has_active_account_membership");
    if (error || typeof data !== "boolean") return "unavailable";
    return data ? "active" : "inactive";
  } catch {
    return "unavailable";
  }
}
