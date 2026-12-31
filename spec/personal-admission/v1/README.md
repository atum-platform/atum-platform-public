# atum.personal-admission/1

An optional companion to agent-home/2.5. This profile changes no existing header, owner write,
device grant, phone door or scoped relay. It permits one unattended personal document operation
in the verified owner's encrypted two-party DM. All readers and writers start disabled.

## Negotiation and authority

1. Before content, probe the exact authenticated Work process with no user data. Require the
   closed `host` response, matching the independently enrolled environment, possession of its
   pinned key and current process generation on this connection. Require the same exact profile
   on the online Platform receiver. A link, Hello, phone entitlement, general MCP tool list,
   company binding or profile echo alone proves none of this. Unknown, missing, stale, disabled
   or unavailable means stop before disclosing anything. Never retry on another profile or payer.
2. Verify the independent agent device, source, sender, exact room and readers, membership,
   relations, history and address. Exclude callbacks, human chats, groups, company contexts and
   schedules. Seal input before sync acknowledgement. Resolve the original invocation atomically
   by owner, agent, room, event and audience revision across hosts. Never re-admit a changed
   audience as a new invocation for an old event. Use the invocation UUID as requestId and Work
   clientRequestId. inputDigest is SHA-256 of the exact sealed input bytes.
3. Send the metadata-only `check` inside the closed Mac executor envelope
   `{meta, fence, host, check}`. Inherit agent-home/2.1 Mac executor signed bytes with action
   `PersonalAdmissionV1` over the entire envelope excluding only meta.signature. Verify
   signature, key, sequence, nonce, command replay and validity online. The fence echoes the
   server's invocation. The receiver derives all authority independently. Neither host nor
   model can set the owner, provider, workspace, file destination, audience, grant or receipt.
4. Under the home lock, compare active placement (no move), generation, executor term and exact
   live lease, enrolled device, account and connection epochs, current unrevoked personal grant,
   authenticated process, and the original binding. The grant fixes one disposable workspace,
   one new document handle and one recipient (the owner in this DM). No general files, shell,
   other tools, inherited credentials, cross-account fallback, company or billing rights.
   Require enforced isolation and current explicit personal unattended eligibility. Bind approved
   driver/build, model, account, consent, entitlement, mode, data and zero-spend policy together
   in providerBindingSha256 (SHA-256 of canonical JSON of the authority's immutable selection).
   A provider change cannot resume the same invocation.

## Receipts and rollback

The receiver's private decision is never a transferable token. Validate facts with
`PersonalAdmissionFactsSchema` inside the transaction. Resolve one durable slot per invocation
and phase. Its expected check comes from trusted receipts, never the incoming request.

- Create launch only after sealing. Reserve it before the model sees input. Bind the Work
  principal, launch fingerprint, thread and run from the durable Work launch receipt.
- Create document only for that launch and its explicitly approved bytes. Verify documentSha256
  over those bytes at the opened handle. No path argument, overwrite, link traversal or extra
  recipient. Create publish only from the committed file receipt with that same hash and run.
  Commit result and outbox intent together. Bind the existing outbox id, immutable payload hash,
  Matrix session and transaction id. Publish only through a receiving fence that preserves E2EE.
- Only the atomic winner changing the matching slot from not_started to started may act. Record
  the outcome using the device ledger vocabulary. Changed arguments conflict. Any other state,
  including unknown or lost acknowledgement, requires original receipt lookup, never a second
  launch, write or post. Missing evidence pauses. A later denial does not undo committed work.
- Recheck live authority at every resume, effect and disclosure, including delivery retries.
  Stop fences first. Loss of authority, clock certainty or connectivity withholds content.
  Preserve Stop, cleanup and reconciliation. On rollback disable new admissions, quiesce,
  reconcile old receipts and fence the old writer before transfer. A heartbeat gap cannot
  establish quiescence. Keep old readers and their traffic unchanged. Ship compatible readers
  before enabling writers. Without a proven send fence or provider isolation keep this off.

Fixture digests use UTF-8 with a final LF, `Create one document` and `One document` respectively.
