# atum.company-board/1.2 — service-actor commands beside human /1.1

Frozen focused additive minor over /1.1. Human routes, commands, responses and
frozen bytes remain unchanged; no actor field is added to human request bodies.
New POST /api/matrix/v1/cloud/controller/company-board/commands is selected by
Atum-Company-Wire: 1.2. Proposed P3 migration 0426, dependent on P2/0425.

agent-command.request has kind=service_actor and a host-bound company-agent
context/authorityId/operationId beside the COMPLETE existing /1.1 command union:
create, patch, checklist, attachment, accept, archive and undo. Runtime Zod reuses
CompanyBoardCommandV11Schema directly. operationId equals command.requestId.
The model cannot submit an actor/principal/payer. SQL resolves company_service or
member_delegate from current authority and destination. Both are native command
actors; neither is limited to the old evidence-proposal path. Read/list/search
and activity use existing board projection/read predicates under the same current
authority. Never borrow an owner's human token or current membership as a shortcut.

Full commands include Done. Preserve actual completion evidence, truthful service
or “<member>'s CoS” attribution, expectedCardRevision/board revision fences,
field provenance, checklist/attachment semantics, activity and existing undo
availability. Done is an authorized command, never evidence that unfinished work
was completed. A stale revision returns typed conflict/currentRevision only when
read-authorized, never auto-overwrites. Human completion policy is not copied as
a new CoS approval tier. Autonomous action still needs valid task authority.

Success names card/board revisions and a company-retained shared record. Lost
mutation replies become outcome_unknown and read back by the same operation ID;
no new card on retry. Member delegation follows company-agent/1.1 retention:
pair purge preserves shared cards, comments, activity and audit. New records are
company custody, never private home attachments. Existing /1.1 human history
remains valid and readable; do not rewrite its provenance as a service action.

Verify all command variants through native bridge -> SQL, stale revision,
unauthorized destination, unknown-after-commit read-back, truthful Done, activity,
undo and pair-purge retention. Fixtures include the borrowed human command
shapes and explicit new service-kind/operation-ID checks. New service envelope
cannot be passed through the human MAS route. No SQL/runtime change here.
