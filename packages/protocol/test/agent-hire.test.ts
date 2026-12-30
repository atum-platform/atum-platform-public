import { describe, expect, it } from 'vitest'

import {
  AGENT_HIRE_PRICE_MICRO_PROTONS,
  AGENT_HIRE_PRICE_PROTONS,
  AgentHireRefusalSchema,
  AgentHireSeatSchema,
} from '../src/agent-hire.js'

describe('agent hire price', () => {
  it('uses the ledger unit of one million micro-Protons per Proton', () => {
    expect(AGENT_HIRE_PRICE_MICRO_PROTONS).toBe(AGENT_HIRE_PRICE_PROTONS * 1_000_000)
    expect(AGENT_HIRE_PRICE_MICRO_PROTONS).toBe(60_000_000_000)
    expect(AgentHireRefusalSchema.parse({
      price_protons: AGENT_HIRE_PRICE_PROTONS,
      price_micro_protons: AGENT_HIRE_PRICE_MICRO_PROTONS,
    })).toEqual({
      price_protons: 60_000,
      price_micro_protons: 60_000_000_000,
    })
    expect(() => AgentHireRefusalSchema.parse({
      price_protons: 60_000,
      price_micro_protons: 60_000_000,
    })).toThrow()
  })
})

describe('AgentHireSeatSchema', () => {
  it('accepts an active jsonb_strip_nulls projection without renewal_error', () => {
    expect(AgentHireSeatSchema.parse({
      state: 'active',
      price_protons: 60_000,
      period_end: '2026-11-25T00:00:00+00:00'
    })).toEqual({
      state: 'active',
      price_protons: 60_000,
      period_end: '2026-11-25T00:00:00+00:00'
    })
  })
})
