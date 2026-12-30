# Owner Work plan eligibility

Migration `0555_work_plan_eligibility_read.sql` provides the read behind this
operation.

Send [request.json](request.json) to `POST /api/matrix/v1/device-services`
using the signed-in owner's existing Matrix API session. The request contains
exactly `operation: "work_plan_eligibility_read"` and `agentPrincipal` (a
lowercase UUID). Shell resolves the owner from the session. A successful read
returns HTTP 200 with `Cache-Control: no-store`. See [response.json](response.json).

`plans` contains one row per Mac plan the server supports, in server catalogue
order. Treat `plan` as an extensible string ID. Current IDs are `codex`, `claude`,
and `antigravity`. The model picker can render the array as received.

| `status` | Meaning |
| --- | --- |
| `selectable` | The agent is eligible. At least one reported model is available on an active Mac with a current enrollment and an unexpired T3 publication. The agent has an existing choice, or the managed policy and its default model are active so the first choice can be saved. |
| `connect` | The agent is eligible. The account has no active, currently enrolled Mac reporting this plan as connected or stale. |
| `unavailable` | The agent is ineligible, or the plan is connected and either the first choice cannot be initialized or the Macs supply no displayable models with a current publication. |

Each selectable model is a pair of strings, `id` and `displayName`, in model ID
order. Both use the existing account plan fact format. IDs match
`^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$` and names match
`^[A-Za-z0-9][A-Za-z0-9 ._()/+:-]{0,119}$`. IDs are unique within a plan.
If published Macs report the same ID, the
most recently recorded report supplies its name, with Mac ID breaking ties.
The Mac that supplied the model must be the one with the current publication.
Stale plan facts remain eligible while the publication is current. Other rows
have an empty `models` array, including legacy Codex connections that published
with an empty catalogue. The reply contains no Mac identifiers or route secrets.

An active owned app agent receives only unavailable rows. Missing, inactive,
and foreign agents get HTTP 404 through the owner gate. An inactive owner is
denied with HTTP 403. Malformed requests return HTTP 400. An unavailable backend
or malformed backend reply returns HTTP 503.

Read the current revision with `work_selection_read` and use it as
`expectedRevision` on `work_selection_set`. Pass `"provider": "atum-work"`,
the row's `plan`, and the exact model `id` as `model`. The write accepts
an optional `effort` of `low`, `medium`, or `high` for every supported
plan. Treat eligibility as a snapshot. Subsequent changes to the account or
Mac can affect the write or dispatch.

## Choosing a Mac (`atum.work-route/1.5`)

A request that carries `x-atum-work-selection-device: 1` also receives `machines` on each plan row: the ids of the owner's Macs that are signed in to
that plan and covered by the plan consent for this assistant, best first, at most 16, asleep Macs included. It is read beside the rows above
(`device_service_work_plan_machines_read`, migration `0592`), and the rows themselves are unchanged. Without the header the reply is exactly the reply
above and contains no Mac identifier. To choose a Mac, send the same header on `work_selection_set` with `selection.deviceServiceId` (a UUID from
`machines`, or `null` for Automatic); see `spec/work-route/v1.5/README.md`.
