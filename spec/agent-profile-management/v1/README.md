# atum.agent-profile-management/1

Frozen wire revision for O1, protocol 0.10.5. Charging stays disabled pending coordinator review. Existing clients retain their four operations and existing RPC signatures. The new host signature carries a run UUID outside model-controlled input. Release order is protocol, platform, controller and Mac host, tool, clients.

## Operations and authority

`list`, `read`, `update` and `avatar` retain the current input, output, executor authority and self/sibling distinctions. Avatar continues through the existing photo API, then the old read operation. The new SQL signature delegates list/read/update directly to the hash-guarded predecessor. It does not handle image bytes.

New closed operations are `create`, `set_model`, `set_skills`, `set_tools`, `propose_hire` and `propose_retire`. The host attaches `runId`. Identity, owner, role and consent are absent from model input. A current main agent of the same personal owner may manage definitions. Company activation belongs to O4. Private pairs cannot become management targets through this personal path.

The O1 platform adapter admits live dispatched owner-device turns with a full, untainted 0285 room witness, plus dispatched occurrences joined to owner-created routine projections. Missing, unknown, expired, system, follow-up, other-agent and reply-only runs fail closed. Mac and cloud hosts must attach the platform run reference from their trusted turn record. A Mac turn without a platform room witness requires a trusted run-proof adapter before activation. Hosts must prove the rules of owner-model §3.3 without adding agent-selectable authority.

Create uses the existing name reservation, lifetime quota and finish binding. At most five accepted agent create requests per UTC day per owner. A paid proposal does not consume a reservation. Concurrent free begins can reserve accounts. Finish serializes on the existing owner lock and returns confirmation_required if another finish used the final free place. The same request must subsequently become a proposal and reuse that account.

Model selection uses the existing definition CAS and becomes effective next turn. Skills use the existing owned-bundle and catalog checks and become effective next session. Tool selection is a separate revision-fenced overlay. The controller and Mac host must read this overlay at the next session boundary. The platform does not rebuild an active conversation.

## Records and consent

Shared proposals contain owner, owner kind, requesting person, visibility, operation, intent, exact quote, request ID, timestamps and state. Personal visibility is requester. Company visibility and private-origin sharing are reserved for O4. No shared record contains origin agent, run, room or home fields. Origins point to proposals and audit rows in a separate private table. Human-session placement must fetch origins only for the authenticated person.

A proposal lasts 24 hours from creation. Its immutable payload may transition from pending to consumed, void or expired. Replays use one consumption request ID. The agent result carries only a proposal ID and confirmation_required. The human-session card must fetch authoritative contents. Model text can never act as consent.

An authorised paid-create action records owner, request ID, proposal ID, exact amount in micro-Protons, 30-day renewable period, policy version, definition SHA-256, confirmer and confirmation time. Expiry is exactly 24 hours after confirmation. The quote and definition digest are immutable. States are authorised, awaiting_funds, finished, terms_changed and expired.

| Event | Proposal | Action | Debit |
| --- | --- | --- | --- |
| Confirm with insufficient balance | pending | absent | zero |
| Confirm after target, revisions, terms or proposer changed | void | absent | zero |
| Successful finish | consumed | finished | exact confirmed amount once |
| Free place opens before finish | consumed | finished | zero |
| Funds spent between begin and finish | consumed | awaiting_funds | zero until retry |
| Binding, definition or charge differs | consumed | terms_changed | savepoint rolls back binding and debit |
| Lost answer or retry | consumed | replay same request | once |
| Unfinished after 24 hours | consumed | expired | zero, late finish refused |

The hire-policy guard includes both open actions and legacy confirmed, unbound requests. All 0314 functions and ledger functions remain byte-identical. An outer finish must compare binding, definition digest and ledger operation after invoking the unchanged finish in a subtransaction. A paid confirmation requires an owner-session route that derives the person independently of any agent/controller credential.

## Implementation boundary of this checkpoint

The charging policy is constrained false in SQL. The private confirmation function has no client or service-role execute grant. Thus this checkpoint cannot accept an owner confirmation through agent/controller credentials. Synthetic rollback-only tests remove that constraint locally to prove authorised actions and the outer finish against the real 0314 code. The outer finish checks the quote, definition digest, bound target and ledger receipt inside a subtransaction. Short funds preserve the action for retry. Terms mismatch rolls back binding and debit. Expiry releases the legacy pending confirmation bit. Operational reversal leaves authorised delivery and expiry paths intact.

Retire consumption uses the existing retirement transaction and calls the existing home-erasure function when a placement exists. S1 must extend that same erasure seam to persistent OS rooms and copy inventory. Marketplace proposals validate an active listed agent offer. Their purchase consumption is unavailable while the charging surface remains closed. The owner-session Store adapter must consume the recorded offer through the existing Store transaction after the review gate.

Human-session fetch, confirm, card placement and readable-log routes remain integration work. They must independently authenticate the owner, map snake-case SQL records to these wire schemas, and keep private origins requester-only. The private SQL confirmation function is an internal transaction seam. It must never be granted to an agent/controller role. A human-session adapter must pass the principal derived from that session. Company confirmation and sharing remain O4.

The protocol result's creation payload is host-only provisioning data. The controller and Mac handler complete provisioning and project a model-facing status/profile before returning to the tool. They must never forward account usernames or transport records into model text. No host, tool or client activation is supplied here.

## Reversal

The down script switches new operations off while retaining all new rows, agents and definition revisions. Existing operations keep their original implementation. Reapplying 0446 switches new operations on again and preserves proposals and history. No financial history is discarded. Charging activation requires coordinator review and an owner-session adapter.

## Cache boundary

The roster is fetched through list. No roster, result or operation modifies the acting conversation's system prompt or tool list. Hosts pin schemas for a build, migrate an older build at its first new-build turn exactly once, and apply target model/skills/tools changes at the stated boundaries. P3 runtime hashes require controller/tool coverage in their later rounds.
