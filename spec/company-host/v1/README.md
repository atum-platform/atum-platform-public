# atum.company-host/1 — S5 D0

Additive G4/G14 company domain authority. This is **not** company-agent/1.1's
paused controller/lease protocol and does not enable that controller. Native
Hermes remains the scheduler, agent, memory and Matrix sender. Platform remains
the domain, membership, evidence, intent, revision and payer authority.

## Wire consumed by private D1

`POST /api/matrix/v1/cloud/host/company`, HTTPS JSON, no redirects/query/cookies/
Origin/principal/controller headers. Headers:

```
Authorization: Bearer <enrolled host credential, not process/controller bearer>
X-Atum-Computer: <computer UUID>
X-Atum-Incarnation: <physical incarnation UUID>
X-Atum-Runtime-Credential: <G12-style runtime bearer joined to this process>
X-Atum-Host-Bridge-Contract: atum.s2.host-bridge/1.0.0
X-Atum-Company-Host: 1
Content-Type: application/json
```

The closed JSON request is `CompanyHostRequestSchema` in
`packages/protocol/src/company-host.ts` (196608-byte maximum):

```json
{
  "profile": "atum.company-host/1",
  "binding": {
    "owner": "<company principal UUID>", "agent": "<agent UUID>",
    "computer": "<computer UUID>", "incarnation": "<physical incarnation UUID>",
    "generation": 1, "companyId": "<company principal UUID>",
    "memberPrincipal": "<current company owner / exact pair member UUID>",
    "membershipIncarnation": null, "membershipEpoch": 1,
    "authorityGeneration": 1, "bindingRevision": 1,
    "audience": {"kind": "company", "id": "<company principal UUID>"},
    "payer": "<same company principal UUID>",
    "budgetScope": "<same company principal UUID>"
  },
  "processCredentialId": "<64 lowercase hex G14 credential digest>",
  "operationId": "<live G14 operation ID>", "effectId": "<stable effect ID>",
  "source": {"kind": "schedule", "job": "bb3e9f102a61", "purpose": "company-project-refresh", "scheduledAt": 1794528000000},
  "call": {"operation": "project.work", "payload": {"cursor": null}}
}
```

Before issuing/opening a G14 operation, D1's company `RuntimeFence.current()` can
call **POST `/api/matrix/v1/cloud/host/company/binding`** with the same authenticated
headers and exactly `{}`. Response is `{profile:"atum.company-host/1",binding}`
(`CompanyHostBindingResponseSchema`), with the same no-store/version/error rules.
This is a read of the exact joined runtime, not a source/operation grant; no
operationId, effectId, caller-selected owner or payload is accepted. It avoids
inventing an operation merely to check the company fence. Personal G12 checks
remain unchanged. It neither starts nor renews a process.

Join the runtime bearer to the exact G14 credential, never an agent-wide "latest
token" lookup. Fetch a fresh binding snapshot per domain call. Its live domain
revisions do not require a conversation-prompt rebuild or an immutable-process
identity change. D1 compares the admitted owner/agent/computer/incarnation/
generation/audience/payer/budget identity, rechecks the source, then forwards that
fresh snapshot. Shell compares it before and after I/O. Never read a final-fence
refusal as proof that the effect did not execute.

For a pair, `audience={kind:"member",id:memberPrincipal}`,
`membershipIncarnation=<exact current pair incarnation>`, and
`budgetScope=<that incarnation UUID>`. `owner`/`companyId`/`payer` remain the
company principal, never the member's personal wallet. `memberPrincipal` in a
shared company binding is its current human owner, used only as a bound domain
read delegate; evidence writes retain the CoS actor and verified source author.
Bindings are returned by service-only `company_host_binding(p_credential text)`.
They are assertions, not authority supplied by a model. G14/supervisor supplies
the whole envelope from trusted process/source state and keeps it out of tool
payloads. Private D1 must reject mismatched responses and preserve these fields.

Success: `{profile,binding,operationId,effectId,operation,result}`. Native domain
`result` is incorporated unchanged unless specifically stated below. Echoed
bridge version and `Cache-Control:no-store` are mandatory. 400 invalid, 401/403
refused, 409 contract/conflict, 503 unavailable. Never return failed authority as
empty data. On ambiguous writes reconcile the existing G14 effect journal and
native domain receipt, never dispatch with a fresh effect ID.

Error replies after dispatch add `effectOutcome:"unknown"|"completed"` plus the
same `operationId` and `effectId`, but **never** the withheld domain result.
`completed` means SQL returned before the final fence/response gate failed;
`unknown` means the dispatch or checkpoint-refresh reply was ambiguous. Neither
is permission to resend. A confirmed SQL refusal rolls back its transaction and
has no such marker. D1 must preserve this distinction in the existing effect
journal: an HTTP 403 after a successful write is not proof that nothing happened.

## Closed vocabulary and native business contracts

All operations recheck runtime bearer expiry/revocation, active/running Hermes
generation, physical host incarnation, organization state, trusted company
enrollment, exact agent/company, current active human membership epoch and
binding revision. Company publication is only the shared CoS, not a pair. Shared
background knowledge is limited to the common permitted company audience;
restricted-channel activation needs the separate S5 audience-wall proof.

| Operation | Payload / native domain | Audience and additional checks |
|---|---|---|
| `company.read` | `{}`; workspace read | exact company, current member |
| `channels.list` | `{cursor:{rank,createdAt,id}|null,limit:1..100}` | company common/public or pair's admitted channels; native 1.8 paging |
| `members.list` | same page | current role; no invitations/mutations |
| `channel.members` | page + `channelId` | exact admitted channel, no private pair lookup |
| `board.list` | Board 1.1 list request | permission-filtered cards, counts and cursor before paging |
| `board.revision` | `{}` | native board revision |
| `board.card` | `{cardId}` | native card visibility and citations |
| `board.search` | Board 1.1 search | same pre-count visibility and source validity |
| `board.activity` | Board 1.1 activity | same card visibility |
| `board.evidence` | Board 1.1 evidence request | CoS only; server Synapse refetch, author/role/admission, acceptance class, redaction; stable requestId; no human-command impersonation |
| `project.work` | `{cursor:uuid|null}` | enabled projects only, exact company; no controller work assignment |
| `project.snapshot` | Brain 4.1 snapshot request | source/publication/assignment revisions and authoritative accepted tasks |
| `project.checkpoint` | Brain 4.1 checkpoint request | source epoch, publication generation, current server checkpoint expiry; not a caller-authored sync attestation |
| `project.receipt` | Brain 4 receipt **without holderId/leaseToken** | current source, membership, publication, factual checkpoint, exact native receipt |
| `project.summary` | Brain 4 summary **without holderId/leaseToken** | source receipts, evidence digest/citations, board/card/projection revisions; never a replacement accepted task list |
| `files.status` | native v1.2 file status request | exact file/company/audience, revision, viewer admission epoch and audience generation |
| `files.download` | native v1.2 download-grant request | same fences, request receipt; existing Drive bytes transport, no byte proxy |
| `files.preview` | native v1.2 preview request | same fences + transform revision; no upload/reserve/publish |
| `reminders.work` | `{cursor:uuid|null}` | CoS named schedule only, company/current recipients/due/source/revisions; existing occurrence/work token |
| `reminders.commit` | Board 1.1 reminder commit | exact claim generation/holder/token, card revision, observed event or explicit suppression; same occurrence identity |
| `welcome.work` | `{cursor:uuid|null}` | CoS named schedule only, exact company/agent/room/locale/body/transaction/board target |
| `welcome.commit` | existing welcome commit | exact intent/transaction/room and observed event ID; native duplicate/conflict semantics |

No arbitrary RPC, SQL, URL, executor, lease, funding, wallet transfer, purchase,
member mutation, personal account or other pair operation exists in this namespace.

## Sources and delivery

`source={kind:"owner_turn",room,event}` is allowed only after G14 independently
proves the configured owner's addressing event, current authoritative room
membership and sensitive-output gate. A pair permits only this source and its
own owner, never company-wide schedules or publishers. Shared CoS management
sources require current owner/admin policy; embedded evidence is data, not a
new instruction. Verified seeded schedule **purposes** are `company-attention` (reads),
`company-project-refresh` (board evidence/project receipts/publication and
scoped reads), `company-reminders` (reminder operations only), and
`company-welcome` (welcome operations only). `job` is the **unchanged opaque native
cron ID**, not a friendly name or purpose. Native `cron.jobs.create_job()` creates
its own random ID; D3 must not rewrite it to satisfy this contract. `purpose` is
derived by trusted G14 from the published seed receipt/policy for that exact ID,
never from a model payload or mutable job display name. G14 verifies the published seeded job revision,
enabled state and exact occurrence, not just the caller's string.

D1 MUST assert live G14 source/fence immediately before and after platform I/O,
join the runtime bearer to the exact credential/socket address/generation/
incarnation, consume effect IDs durably before dispatch, discard closedAfter
results, and close/interrupt on Stop, membership loss or rotation. Shell verifies
the independently enrolled host attestation and rechecks SQL authority before,
inside, and after the domain call. This platform contract cannot infer native
G14 operation liveness from a controller queue. No new journal is introduced.

Use the existing native delivery ledger and frozen send plan. Reminder transaction
ID is `atum-board-reminder-{occurrenceId}`; preserve the existing platform claim
as a **work token**, not an agent execution lease. `board_attention` remains
suppressed. Welcome sends exactly its server body/locale/room/transactionId and
board target. Revalidate unsent work before send; ACK only after observing the
Matrix event, and refetch/reconcile the same intent after lost ACK. Process/device
rotation needs receipt reconciliation, never a distributed exactly-once claim.
No stdout delivery, new sender/outbox, per-card cron or model-funded welcome.

Native `reminders.work` incorporates Board 1.1 work with two additive item fields:
`claimGeneration:positive safe integer` (echo it unchanged in the ACK) and
`transactionId:"atum-board-reminder-"+occurrenceId`. This closes the frozen 1.1
work page's missing ACK generation without changing that older contract. Existing
`claim.{holderId,leaseToken,leaseExpiresAt}` names are compatibility names for the
**platform work claim**, never a controller execution lease. The ACK retains
`{schemaVersion:1,occurrenceId,cardId,cardRevision,reminderKind,claimGeneration,
claimHolderId,claimToken,outcome,publishedEvent}`. Published requires an observed
event; suppression requires null. Preserve the same occurrence and frozen native
send after ambiguous ACK. A successful script exit is not a delivery receipt.

Work and publication recheck the existing native business-day window in the
card's due timezone. `validUntil` is capped at that day's 18:00 close as well as
the existing short work lifetime. Outside-window work waits; it is not silently
sent or permanently suppressed. The only clock is the native scheduler plus a
platform observation of PostgreSQL time, not a replacement timer.

`welcome.work` returns the existing `{schemaVersion:1,items,nextCursor}` page;
each item is exactly `{schemaVersion:1,intentId,companyId,executorId,
agentPrincipal,agentUserId,channelId,roomId,transactionId,locale,body,
boardTarget:{companyId,boardId,cardId}}`. ACK payload is exactly
`{schemaVersion:1,intentId,transactionId,roomId,eventId}`. Receipt is
`{schemaVersion:1,intentId,state:"published",duplicate:boolean}`. Neither a
different room nor a replacement transaction or observed event can be substituted.

## Deployment boundary

0467 is additive and operator-enrolled only: it creates no account, company,
runtime, enrollment, bearer or job and changes no runtime choice. It accepts only
an already-provisioned company/pair G12-style row/credential in the existing
private runtime stores, joined to the existing company enrollment and identity.
Personal G12 helpers remain human-only. D1/G5 provisioning must explicitly
provide that company start/check/renew path before activation; personal G12
start cannot mint company authority. Existing controllers remain for unmoved
scopes. Private homes, private pair history, and D5 erasure APIs are never exposed.

Project publication has a separate, explicit cutover marker on the **existing**
`company_project_readers.host_agent` row. Null means unmoved and retains its old
controller authority. The coordinator-only service RPC
`company_host_project_bind(p_company uuid,p_project uuid,p_agent uuid,
p_assignment_epoch bigint,p_fence jsonb)` checks the live company binding,
expected publication assignment and actual old-reader fence evidence
`{drained:true,stopped:true,credentialsRevoked:true,storageFenced:true}`. A live old
reader lease refuses cutover. It advances assignment/lease fences without minting
a lease and returns `{executorId,assignmentEpoch}`. It is not exposed on the host
HTTP route or in the tool vocabulary. Native work/publication requires this
marker; a pair's move cannot retire a shared publisher or another project.

Company-common project cutover also requires every active human company member
to belong to the project, with all sources in the permitted common audience.
Restricted projects stay on the old reader pending the S5 hard-wall proof.
Common board reads retain public accepted cards but redact restricted project
IDs, including historical tag changes. Member-pair reads retain their own
current member's project visibility. These scope gates are not proof of native
home/memory confidentiality; the S5 storage/audience-wall activation gate remains.
