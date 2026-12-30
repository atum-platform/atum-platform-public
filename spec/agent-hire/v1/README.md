# `atum.agent-hire/1`: hire the third (and later) agent

- **Row:** owner instruction 2026-10-26 — start charging for the 3rd agent onward.
- **Base:** the Matrix agent-creation path (`atum.matrix_agent_create_begin` /
  `atum.matrix_agent_create_finish`, 0146/0192) and the Proton ledger (0142/0143).
- **Price:** 60,000 Protons per 30 days. A fixed Proton amount; the wire contract,
  ledger, copy and tests carry no VND value. Only Proton top-up packs are priced in
  real currency (VND today).
- **Money:** a new ledger API `ledger.charge` debits the person's available buckets
  (promo → earned → paid) to the system `usage` account, recorded as a normal ledger
  operation with kind `agent_hire` (first period) or `agent_hire_renewal` (every later
  period). Idempotent by `(kind, key)`, never overdraws, never mints or refunds.

## The rule

- A person's first two **active** assistants are free. The count is the person's
  `atum.assistants` rows with `status = 'active'` and `hire_grandfathered = false`
  (the default assistant included). Official/app bots are not assistant rows; the
  Founder (`account_verifications.role = 'founder'`) never hires.
- Every assistant row present when migration 0314 applies is `hire_grandfathered =
  true` and free forever.
- The third and each later active assistant requires a confirmed hire.

## `POST /agents`

The body accepts, in addition to `requestId` and `displayName` (and the optional
`disclosureVersion`), an optional `hireConfirmed: boolean`:

```json
{ "requestId": "<uuid>", "displayName": "Third", "hireConfirmed": true }
```

Without `hireConfirmed`, the third+ creation is refused (see below). With it, the
debit and the creation happen in one transaction in `matrix_agent_create_finish`,
idempotent on the request id: a retried finish charges nothing.

## Refusals

| Reason | Status | When | `details` |
|---|---|---|---|
| `hire_required` | 409 | third+ creation without `hireConfirmed` | `{ reason: "hire_required", hire: { price_protons: 60000, price_micro_protons: 60000000000 } }` |
| `hire_insufficient_protons` | 409 | confirmed creation or renewal cannot cover 60,000 Protons | `{ reason: "hire_insufficient_protons", hire: { price_protons: 60000, price_micro_protons: 60000000000 } }` |
| `hire_renewal_required` | closed (cloud admission denial) | a paused agent's cloud turn | `{ state: "denied", reason: "hire_renewal_required" }` |

A short balance at creation (or a confirmed hire) answers the ledger's closed
`ledger_insufficient_protons`; the client opens the existing top-up flow and retries.

## Roster

Each active roster row (`GET /agents`, `atum.matrix_agents_projection`) carries a
`hire` object, absent for a free agent:

```json
{ "state": "active", "price_protons": 60000, "period_end": "<iso>", "renewal_error": null }
```

`state` is `paused` once a renewal debit has failed (`renewal_error =
"insufficient_protons"`); the agent is never deleted. A paused agent's cloud turns
are refused `hire_renewal_required`, and the client shows the renew prompt.

Grandfathered assistants are excluded from the count by design. After launch,
rollback is intentionally one-way: it refuses once any hire seat/debit exists.

## Renewal

- Every 30 days from the hire, idempotent per `(seat, period)`, by pg_cron
  (`atum-agent-seat-renewals`, every 5 minutes).
- A short balance at renewal pauses the agent (never deletes); a later successful
  debit resumes it. The explicit `atum.agent_hire_renew` (the "Gia hạn" action)
  resumes immediately, idempotent on the caller's request id.
- Retiring an agent stops its renewals, with no partial refund.

## Copy (short)

- Title "Thuê trợ lý mới", line "60.000 Proton/tháng", buttons "Thuê" / "Để sau".
- Paused: "Trợ lý này đang tạm dừng. Gia hạn 60.000 Proton/tháng để tiếp tục."
  with "Gia hạn". Same sense in en, zh, zh-hant, ja (en: "60,000 Protons/month").
