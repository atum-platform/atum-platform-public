import type { ProtonLedger } from "../../proton-payment/ledger";

/** These disposable proofs seed human principals only, never company hires.
 * Keep the personal classification explicit and fail if a company callback runs.
 */
export const personalHireProof = {
  companyHireReady: async () => null,
  companyHireEnabled: async () => null,
  companyHireSync: async () => { throw new Error("company hire sync in personal-only proof"); },
  companyHireReleased: async () => { throw new Error("company hire release in personal-only proof"); },
} satisfies Required<Pick<ProtonLedger,
  "companyHireReady" | "companyHireEnabled" | "companyHireSync" | "companyHireReleased">>;
