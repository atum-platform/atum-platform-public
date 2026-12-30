import "server-only";

import { companyS2SessionWithdrawal } from "./company-s2-session-withdrawal.ts";
import { type Rpc } from "./matrix-authority.ts";
import { cachedMatrixAuthorityConfig, sharedMasAuthority } from "./shared-mas-authority.ts";
import { createServiceRoleClient } from "./supabase/service.ts";

export async function runCompanyS2SessionWithdrawal() {
  let config, service;
  try {
    config = cachedMatrixAuthorityConfig(process.env);
    service = createServiceRoleClient();
  } catch {
    throw new Error("s2_withdrawal_not_configured");
  }
  if (!config || !service) throw new Error("s2_withdrawal_not_configured");
  const store = service.schema("atum");
  const rpc: Rpc = async (name, args) => {
    try {
      const { data, error } = await store.rpc(name, args);
      if (!error) return data;
    } catch {
      // Neither transport exceptions nor PostgREST details are safe diagnostics.
    }
    throw new Error("s2_withdrawal_store_unavailable");
  };
  return companyS2SessionWithdrawal({ rpc, mas: sharedMasAuthority(config) });
}
