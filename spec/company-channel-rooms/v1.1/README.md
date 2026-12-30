# `atum.company-channel-rooms/1.1`: admission-scoped room plans

Status: frozen successor to `atum.company-channel-rooms/1`. It adds no SQL,
route, controller, Matrix mutation, process, deployment or activation.

Base pin: `3f3f7a6d141d8f6cc4e1da20e9e416af5352c1c32cedd0f41e080f02aecb823e`.

The hosted, fenced manager remains the only company-room provisioner. Room
version, immutable create binding, invite-only/no-guests policy, shared history,
manager power 100, human power 0, uncertain-create recovery, custody, lease and
assignment fencing are unchanged from v1.

## Exact plan

Every current-plan read is keyed by `(companyId,channelId)` and carries exact:

- company, channel and plan generations;
- desired active admission recipients, each with membership admission epoch and
  channel admission generation;
- exclusions that must be banned, even when another admission is unresolved;
- unresolved admissions, separately classified from exclusion work;
- possible Matrix grants: acknowledged joins plus every issued or uncertain
  invitation that may have granted access;
- lifecycle action, metadata revision and posting policy.

The manager treats arrays as complete sets, not deltas. It may page work-list
scheduling, but a plan itself is complete and bounded. A missing or oversized
plan is typed failure, never an empty roster.

## Exclusions are independent work

An unmapped desired recipient never blocks bans for mapped exclusions. The
manager processes every resolvable exclusion first, records individual effects,
and leaves only the unresolved admission pending. It does not acknowledge the
plan as reconciled until desired recipients, exclusions, metadata and policy all
match the same current generation.

Before or atomically with sending a Matrix invitation, durable work records the
exact Matrix user and admission identity. A timeout, crash or unacknowledged
invite is a possible grant. Removal completion therefore requires witnessed bans
for both acknowledged room members and every possible grant. An uncertain
invitation is never treated as “probably absent.”

If a member cannot yet be mapped, the plan lists that admission under
`unresolvedAdmissions`; it does not omit the person or synthesize a Matrix ID.
If a departing member's historical invite identity is known, it remains an
exclusion/possible grant even when their current profile mapping is unavailable.
An exclusion whose principal has no current or historical Matrix user ID is
skipped as identity-less; it never fabricates an ID and never blocks mapped
exclusions. Exclusion plans are capped at 100. After a ban is fully witnessed
and no possible grant remains, prune the oldest fully witnessed exclusions so a
long-lived channel cannot become permanently `plan_too_large`.

## Reconciliation and replay

The manager reads the exact plan immediately before and after each bounded pass.
Mutation requests carry assignment epoch, holder, lease token and plan generation.
The platform rejects stale generation or a target mismatch. Effects are
idempotent by exact room/user/action identity.

`reconciled` reports exact invited recipients, banned exclusions, witnessed
possible-grant bans, metadata revision and policy witness. The platform accepts
it only when those sets equal the current plan. A changed plan returns stale and
the manager starts a new pass; already completed bans remain safe.

The reconciliation trace is
`planned -> effects_started -> witnessed -> complete`. A restart may resume from
`effects_started`; it never fabricates completion. Archive/restore retain the v1
room and require current-plan readback.

For `#general` readmission, an epoch N exclusion and epoch N+1 recipient may
coexist. The manager witnesses unban of the old epoch identity before inviting
the new epoch; invite-before-unban is non-conformant.

## C2 and R1 boundary

This successor is compatible with the R1 offboarding fix:

- SQL revocation remains immediate and Matrix completion witnessed/pending.
- Pending or uncertain invitations count as possible live grants.
- Exclusions proceed even when desired admissions lack mappings.
- Company removal aggregates every channel plan and completes only when every
  possible grant is covered.
- In a multi-room removal, only the final room witness advances the aggregate
  operation to complete; earlier room witnesses leave it pending.

C2 activation advances the manager assignment epoch. Rollback disables new
admissions first and retains this exact-plan/exclusion work; it never returns to
company-wide roster derivation.

## Audience and errors

This internal contract is visible only to the assigned manager and platform
authority. Native clients, models and Matrix events receive none of its
principals, user IDs, lease fields or possible-grant ledger.

Closed reasons are `stale_plan`, `target_mismatch`, `plan_too_large`,
`mapping_unresolved`, and `witness_incomplete`, inside the established
`matrix_400|403|404|409|429|503` envelope. Responses are no-store.
