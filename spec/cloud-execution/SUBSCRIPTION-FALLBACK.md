# Additive subscriptions — 2026-11-10 amendment

Owner ruling (11-10, verbatim): "the chatgpt subscription is a nice to have. No core functionality - sweep, routine, agent behavior etc. - absolutely nothing can be blocked or negatively affected by this. It should be additive only."

This ruling supersedes the no-Atum-fallback clauses of cloud-execution/1.13 and /1.14 (the frozen historical packs remain byte-identical). It changes admission behavior; the existing managed and subscription grant shapes, pricing and gateway authority remain unchanged.

- A scheduled/unattended turn whose selected source is a subscription receives the agent's retained Atum-managed grant directly. Occurrences include Hermes cron, first learning, morning briefs, sweeps and warm-up nudges. Existing protected Google routing remains authoritative.
- An unavailable subscription at dispatch is admitted with managed authority immediately. Interactive inference failures may exchange the subscription grant once for a managed grant on the same invocation/reservation. Do not replay tools or the whole turn.
- `POST /model-fallback` on the authenticated controller surface accepts exactly `executorId`, `invocationId`, `leaseToken`, `token`, `reason`. Reasons are `subscription_unavailable`, `subscription_grant_invalid`, `subscription_refused`, `subscription_timeout`, `subscription_rate_limited`. Identity and lease must match the live grant. The response is the existing managed dispatch envelope.
- The platform rotates the random model token and updates only the turn's grant; it retains the saved subscription model choice. An old subscription token is revoked, and never accepted by the managed gateway. A second exchange is denied. A lost response does not authorize another exchange.
- The original funded reservation records `subscription_fallback_reason`; its ordinary usage/settlement records remain the billing receipt. Existing pricing, model ceiling, wallet/trial reservation, Stop, lease, expiry and protected Google checks apply unchanged. Owner billing choice: "Charge background; sub chats exempt". A healthy subscription interactive chat bypasses the early daily-cap refusal and adds no Atum model spend. Background work and every managed fallback inference retain the normal daily-cap reserve/charge checks.
- A managed funding/authority refusal remains a managed refusal. This amendment promises independence from subscription availability, not bypass of managed budget or Stop controls.

Deployment order: platform migration 0433 and Shell route first, then the controller. A predecessor controller remains safe but retains its earlier error behavior; a new controller needs the exchange endpoint to recover inference failures. No deployment is authorized by this source change.
