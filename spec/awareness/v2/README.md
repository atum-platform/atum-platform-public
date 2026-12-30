# `atum.awareness/2`: recall authority, invalidation and honest erasure

Status: frozen M0a contract checkpoint. This pack adds authority and privacy
messages beside the immutable `atum.awareness/1` ingestion/evidence contract. It
does not activate recall, create a database table, migrate data, call an embedding
provider, or change any v1 bytes.

## Compatibility and version boundary

`atum.awareness/2` cross-pins `spec/awareness/v1` at the digest recorded in
`contract.json`. The v1 managed/local envelopes remain the ingestion wire, and
the v1 citation union remains exactly `matrix_event | drive_file | memory`. The
v2 pack carries one byte-identical v1 managed-envelope fixture and one
byte-identical cited v1 retrieval fixture. The focused contract test compares
the preserved schemas and fixture bytes to the frozen predecessor.

The new managed-recall profile is selected only by
`capabilityVersion: "atum.awareness/2"`. Existing v1 request, response, envelope
and citation consumers remain supported. A capability-version change starts a
fresh session; it never rewrites a cached past turn.

## Authority snapshot and run binding

Every admitted v2 run binds the trusted authority-selected owner, agent,
audience, session, capability digest and this exact control snapshot:

```text
{ state, revision, policyGeneration, keyGeneration, serviceGeneration }
```

All five counters are positive safe integers. A run is admitted only when
`state` is `on`. A control advance strictly increases `revision` and never
decreases a policy, key or service generation. A consumer must compare the
complete snapshot, not only `revision`: any later field invalidates the run.
Unknown or unavailable authority denies admission.

The model-facing tool arguments contain only query, bounded limits and optional
filters. Owner, agent, audience, session, run, capability and control fields are
forbidden there. A trusted controller constructs the run binding after
authentication and current authority reads. Matching UUID shapes alone never
confer access.

Personal and company owners are different union branches. Personal-private runs
bind the human owner in both owner and audience. Company runs bind one company
and one current company channel. The same-ID invariants reject forged account or
audience combinations.

## Personal and company evidence lineage

Every v2 evidence item retains the unchanged v1 citation and adds one required
lineage branch:

- `personal` carries the personal owner and source-policy generation;
- `company` carries company, source-policy and membership generations plus the
  originating company channel.

A personal assistant may use currently authorized company evidence privately,
but the evidence stays company lineage. It never becomes a personal fact merely
because it was recalled in a personal run. A company run accepts only evidence
for its bound company and channel. Membership or policy generation change
invalidates the run before publication.

## Off, Forget and terminal erase are separate

- **Off** is the reversible `on -> off` control transition. It stops ingestion
  and recall immediately and retains data. `off -> on` creates a newer revision;
  it cannot revive an older run or cached recall.
- **Fact/source Forget** records a durable suppression for an evidence item or
  source. It does not change the account to a terminal state. Recall stops at
  the recorded boundary; purge progress is reported separately.
- **Terminal erase** is an account-wide command and the only transition to
  `forgotten`. `forgotten` is terminal. There is no transition back to `on` or
  `off`; restartable reset would require a future brain-incarnation contract
  that preserves the old suppression lineage.

The product may label the terminal action “erase”, but the frozen control state
stays `forgotten` to match the existing 0259 authority. It must never be exposed
as a friendly restartable “Forget everything” action.

## Invalidation

Authority events are monotonic and owner-bound. `off`, fact/source Forget,
terminal erase, policy/key/service changes and company membership revocation
move an admitted run through `active -> invalidated -> cancelling -> retired`.
No event rehabilitates a retired run. Consumers stop future tool, stream and
final publication and retire contaminated session/compression/api-content
lineage; they do not edit the middle of cached history.

An invalidation for another owner/company is rejected. An event snapshot may
not regress any generation and must be newer in at least one field than the run
it invalidates.

## Purge receipts

Fact/source Forget and terminal erase first return a `recorded` receipt after
durable suppression. Every receipt has `recallBlocked: true`; no later purge
failure re-enables recall. `purgeBy` is at most 24 hours after
`suppressionRecordedAt`.

The receipt machine is:

```text
recorded -> active_purge_pending -> active_purged
active_purged -> recoverable_copies_pending -> complete
```

No-active-byte and no-recoverable-copy shortcuts are explicit. A bounded
`blocked` state can retry, but cannot claim completion. `active_purged` means
only active storage was removed. `complete` requires
`physicalPurge: "verified"` and all inventoried recoverable copies removed;
every other state says `not_proven`. Offline devices, backups, WAL, replicas or
archives therefore stay pending instead of being hidden behind a logical
success.

## Metered embedding amendment

The v1 sentence that background indexing never debits balance is superseded for
semantic embeddings only. Each v2 run binds one explicit policy:

- `keyword`: included, non-billable and the required fallback;
- `metered`: `atum.brain-embedding-meter/2`, BGE-M3/1024, account payer,
  approved per-operation ceiling, notice revision, and keyword fallback.

There is no hidden paid fallback. Insufficient balance, revoked capability,
provider refusal or unavailable semantic service uses keyword retrieval. The
metered fields authorize no provider call by themselves; runtime activation and
an attributable paid receipt remain later gates.

## Conformance and consumer handoff

Run both independent pack validators and the focused protocol suite:

```sh
python3 spec/_tools/contract_pack.py spec/awareness/v1 spec/awareness/v2
node spec/_tools/contract_pack.mjs spec/awareness/v1 spec/awareness/v2
node --test spec/_tools/awareness_v2_contract.test.mjs
pnpm --filter @atum/protocol exec vitest run test/managed-recall.test.ts
```

M0b in `atum-app` must vendor the complete `spec/awareness/v2` directory and
its exact `PINNED-SHA256`, retain the existing v1 fixture compatibility test,
and mirror the exported `@atum/protocol` v2 schemas. It must not hand-author an
authority shape or activate a host.
