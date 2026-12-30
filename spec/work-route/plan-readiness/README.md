# Owner Work plan readiness

Send [request.json](request.json) to `POST /api/matrix/v1/device-services` with
the signed-in owner's Matrix API bearer. The request has one field,
`operation`. The Shell binds the owner from the session. Successful reads
return HTTP 200 with `Cache-Control: no-store`. See [response.json](response.json).

The closed `atum.work-plan-readiness/1` response contains `profile`, `checkedAt`
and `plans`. The plan map requires exactly `codex`, `claude` and `antigravity`.
Each entry contains its `state`. A ready entry also requires `validUntil`.
Both timestamps are integer epoch milliseconds and `validUntil` is greater
than `checkedAt`.

| State | Meaning |
| --- | --- |
| `ready` | At least one of the cloud runtime's selected Macs reports the plan signed in under its current enrollment. `validUntil` is the latest expiry across the selected Macs signed in to that plan. |
| `grant_expired` | No selected Mac reports the plan signed in and at least one signed-in Mac holds an expired publication. |
| `grant_missing` | At least one active, currently enrolled Mac reports the plan signed in. None is selected by the runtime and none holds an expired publication. |
| `not_connected` | No active, currently enrolled Mac reports the plan signed in. |

The cloud runtime selects the first 16 unexpired Connect MCP publications
from the owner's active Macs, ordered by device service ID. The sign-in and
selected publication must be on the same Mac. A sleeping Mac can qualify
with a report older than 24 hours. After native key rotation, the Mac must
re-enroll and report its plan again. A client displaying a cached answer
must stop displaying a plan as ready when its `validUntil` is reached. A
fresh read reflects acknowledged withdrawals and sign-outs. The response
carries only the plan states and timestamps.

The desktop publishes while Work and plan reporting are enabled and clears the
publication when either is disabled. While a withdrawal is pending or failed,
the platform can only assess the last accepted facts and publication through
its expiry. This snapshot has no assistant-specific selection or consent
requirements. Use [plan eligibility](../plan-eligibility/README.md) for model
selection. Existing installed clients can continue to read
`atum.account-connections/1` with `account_connections_read`.

Malformed requests and unknown operations return HTTP 400. A missing bearer
returns HTTP 401. An inactive owner is denied with HTTP 403. An unavailable
database or invalid database reply returns HTTP 503.

## Local verification

The device-services Node suite reads both wire fixtures and the Shell route
suite exercises bearer binding and operation dispatch. The native Work replay
reapplies 0556 and checks the rollout through re-enrollment, fresh reporting,
and the 16-publication boundary. Exact commands and results are in the
[session log](../../../docs/session-logs/2026-11-28-work-plan-readiness.md).
