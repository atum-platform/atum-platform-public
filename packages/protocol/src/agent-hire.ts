import { z } from "zod";

/**
 * The hire-from-the-third-agent contract (atum.agent-hire/1).
 *
 * A person's first two active assistants are free; creating the third (and each
 * later) requires a confirmed hire of `AGENT_HIRE_PRICE_PROTONS` Protons per
 * 30 days, debited from their Proton wallet at the top-up rate. Everything is
 * denominated in Protons; no VND value appears in the wire contract, the ledger
 * or the copy.
 *
 * See spec/agent-hire/v1/README.md for the prose contract.
 */

/** The fixed hire price, in whole Protons (60,000,000,000 micro-Protons). */
export const AGENT_HIRE_PRICE_PROTONS = 60_000;
export const AGENT_HIRE_PRICE_MICRO_PROTONS = AGENT_HIRE_PRICE_PROTONS * 1_000_000;
/** The billing interval of one hire period. */
export const AGENT_HIRE_PERIOD_DAYS = 30;
/** The closed refusal code a creation answers when a hire confirmation is required. */
export const AGENT_HIRE_REFUSAL = "hire_required";
/** The closed refusal code a paused agent's cloud turn answers ("renew to continue"). */
export const AGENT_HIRE_RENEWAL_REQUIRED = "hire_renewal_required";

/** The `details.hire` payload carried by a `hire_required` refusal. */
export const AgentHireRefusalSchema = z.object({
  price_protons: z.literal(AGENT_HIRE_PRICE_PROTONS),
  price_micro_protons: z.literal(AGENT_HIRE_PRICE_MICRO_PROTONS),
});

/** The per-agent `hire` projection on a roster row. Absent means free. */
export const AgentHireSeatSchema = z.object({
  state: z.enum(["active", "paused"]),
  price_protons: z.number().int().positive(),
  period_end: z.iso.datetime({ offset: true }),
  renewal_error: z.enum(["insufficient_protons"]).nullable().optional(),
});
