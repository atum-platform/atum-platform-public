# `atum.company-ai/1`: shared company Chief of Staff

Status: frozen Company AI Release B identity, membership, intake, scoped-context
and publication contract. It composes the existing agent-home/1.8 queue/home/
outbox and cloud-execution/1.12 invocation operations; it does not reinterpret a
personal payload or add another general home protocol.

Each company has exactly one shared, nonterminal service participant named
**Chief of Staff**, role `company_chief_of_staff`, at Matrix power 0. The owner
branch is explicit: `{kind:"company",companyId}`. No company message can carry
`ownerUserId`, `ownerMasUser`, a human bearer or a personal payer/profile. The
company identity survives owner transfer and uses one authoritative cloud home.

Native routes derive the human actor from MAS:

- `GET /api/matrix/v1/companies/{companyId}/ai`
- `POST /api/matrix/v1/companies/{companyId}/ai`
- `POST /api/matrix/v1/companies/{companyId}/ai/tasks/{taskId}/stop`

Controller routes authenticate the current controller credential and assignment:

- `GET /api/matrix/v1/cloud/controller/company-ai/work`
- `GET /api/matrix/v1/cloud/controller/company-ai/membership-work`
- `GET /api/matrix/v1/cloud/controller/company-ai/channel-members`
- `POST /api/matrix/v1/cloud/controller/company-ai/membership`
- `POST /api/matrix/v1/cloud/controller/company-ai/intake`
- `POST /api/matrix/v1/cloud/controller/company-ai/executors/{executorId}/{lease|session|custody|agent|invocations|context}`

The `agent` resource freezes task-bound `take|receipt|dispatched|release|recover|
commit|abandon|outbox|published|home|learn` envelopes. The `invocations` resource
freezes `claim|dispatch|complete|result`. These are Company AI schema-1 bodies
on the `/company-ai/` route, never Personal bodies with an owner changed in
place. A `take` still lists stale sequence numbers in `stale` and adds an
order-matched `staleItems` entry `{seq,taskId,state,dispatched,hold,
invocationId}`. A new lease holder may `adopt` such a row and replay the same
task, or `release` an undispatched row for one exact refund; a dispatched row
stays on the uncertain-settlement path. The pack pins agent-home/1.8
`63df8c1273f545fc11b2a7fba50bb9acb27cd8cf207ab7a6557dd0ba1c97b418`
and cloud-execution/1.12
`d8f556eba8d40ea7761e271faee028cb2c1af8660144cf2a755acddcdf9741ef`
as its exact reuse bases. Dispatch carries the SQL discriminators `taskKind:"company_ai"`,
`grantProfile:"atum.company-ai/1"` and `funding:"company_wallet"`. Company
commit requires a task, invocation and outbox; agent-home/1.8's occurrence-only
`delivery:"silent"` variant is invalid here.

Membership work carries the complete combined service roster. Service users are
tagged `project_reader` or `company_cos`; an old manager that cannot preserve
both gets `update_required`. An acknowledgement contains observed membership,
the held manager term, policy witness and combined digest. It never names a
desired roster as observed authority.

Intake accepts only `{requestId,executorId,roomId,eventId}`. Verified Matrix
event/root/sender/membership facts are private adapter-to-SQL data and never a
controller field. A company answer scope is server-issued, channel/thread bound,
and carries all authority, admission, source and correction generations. The
answer profile has `tools:[]`; personal memory, Google, web, terminal, devices,
external send, cron and delegation are unavailable.

`company_ai_publish_check` takes only task, outbox, scope digest and correction
revision. The platform derives the destination. A channel-A task attempting to
use channel-B evidence is refused at context fetch and again at publish check.
Publish refusal is a body-free terminal result with `retry:"none"`; it never
retries into a wider room. P4/R2 acceptance must exercise that sibling-channel
case plus independent scope-digest and correction-revision mismatches.

Time formats do not silently mix. Lease/home/executor times inherited from the
existing contracts stay epoch milliseconds. New evidence and validity times
stay UTC RFC3339. R2/P4 converts both to UTC instants before comparison rather
than comparing raw numbers with strings or comparing RFC3339 text lexically.

R2 consumes assignment, membership, intake, context and outbox fixtures. D1
consumes Company AI view/configuration/Stop. D2 renders those native results and
never controller fields. P3 supplies identity/membership providers and P4
supplies intake/execution/publication behind these exact interfaces.
