# atum.company-agent/1.1 — current domain authority and retained disclosure

Frozen focused additive minor over /1. All S0.N wire and pins stay unchanged.
Adds authority.request/response, shared.record and operation receipt read-back.
Built-not-live contract, proposed P2 migration 0425. The company authority remains
platform-owned; domain plugins/bridges are thin clients of canonical APIs.

## Existing equivalents and trust boundaries

Use existing controller company lease/task authorization and domain SQL/byte-I/O
ACLs. Existing chats/routines ports remain in place; only board/files/brain/people
use the company plugin bridge. No second scheduler, chat tool, memory engine,
MCP daemon or approval service. Common bridge_context from company-agent/1 binds
native session, task/invocation, request, current home lease and audience.

Controller POST /api/matrix/v1/cloud/controller/company-agent/authority receives
an out-of-band HOST-authored authority.request, not model-controlled identity.
The platform re-derives company, CoS, member/incarnation, current ACL and exact
destination from authenticated controller + task/lease + DB facts; mismatches
are refused. authorityId is opaque server-created state, not a self-signed claim.
It binds context, actor, domain, read/write right, destination/generation and
expiry. Every subsequent operation rechecks current authority, not only expiry.
Never expose service tokens or a human MAS bearer to the model or sandbox.

Company channel turns act as company_service; they may read/write only currently
authorized company resources. Private member turns act as member_delegate with
rights no broader than that member's CURRENT company/destination rights. Owner
or admin rank never overrides channel/conversation participation, archive state,
file audience or source disclosure. Member A's CoS cannot name member B, impersonate
the company service or inherit a personal connector/device. Removal/revocation
immediately prevents the next read/write/publication even during cleanup.

Authorization is checked before private bodies/balances/existence are disclosed,
and again immediately before external side effects and byte I/O. Current task,
lease, authority generation, exact operation hash and destination must match;
stale authority returns authority_stale, denied returns authority_denied. Neither
is empty content. Conflict only returns a revision after read permission succeeds.
A model's domain arguments never override host context, tenant, actor or payer.

## Deliberate private-to-shared writes

An authorized member-directed task may deliberately publish selected content to
its target audience without a second approval prompt. The host/platform derive
that direction from the authenticated member task; a model cannot forge it with
a boolean. Copy only content needed for the operation, never hidden transcripts,
archives or unrelated private attachments. The company service cannot consume
private-pair source material by borrowing a member delegate's authority.

Shared card/comment, brain fact/correction, Drive file and channel post writes
record immutable shared.record: company, domain object/revision/hash, operation,
task, exact destination audience and actor. member_delegate stores BOTH member
and CoS principal IDs plus membership incarnation. Localized display is
“<member>'s CoS”; company_service is attributed as Chief of Staff. Do not claim
human authorship or fabricate completion evidence.

These objects follow COMPANY retention: retention=company_shared,
pairErase=exclude, auditRetention=company. Private pair purge removes private
homes/transcripts/caches/credentials and private-only artifacts, while shared
objects, domain history/audit and finance records remain. A departed member's
retained provenance does not grant them future access. Shared objects are created
in company custody; never retroactively move them into pair purge custody.
This does not weaken separate company-wide lawful retention/deletion policies.

## Unknown writes and scheduled/delegated work

POST /api/matrix/v1/cloud/controller/company-agent/operations/result receives
receipt.request. The server checks current authority then reads back by the SAME
operationId. `found` returns the authorized shared record; `absent` requires proof
from the canonical operation ledger. Timeout/no row visibility is outcome_unknown,
not proof of absence. Only authoritatively absent original idempotent requests may
retry. Reusing an operationId with different domain/arguments/destination conflicts.
Never replay unknown writes or automatically overwrite a newer card/fact revision.

Routines/occurrences/hand-offs bind this same authority to their durable existing
peer schedule/task IDs, exact destination and linked funded invocation. Recheck
member/company/destination rights at fire and delivery time. Revoked authority
prevents execution; no personal owner/wallet fallback. Existing native cronjob,
agent-profiles, agent-client, cloud-computer and MCP custody are reused; this pack
adds no replacement runtime or renewable funding. Resource absence uses S0.N's
typed factual reason. Authority must never be cached as permanent permission.

## Acceptance

Both CoS kinds: native tool -> host context -> real authenticated API -> SQL/bytes.
Member A shared writes succeed with delegated attribution; B/no-write destination,
retired incarnation, stale generation and cross-company authority fail before I/O.
Pair purge deletes all private versions but preserves shared domain objects and
audit; subsequent reads require current audience authority. Test unknown write
read-back by the original operation ID, false-absence prevention, and exact replay
conflict. Vectors enforce typed envelopes/provenance, not claim runtime proof.
Loading/empty/error/partial/denied remain distinct. Use pnpm verify:cos-domain-contracts.
