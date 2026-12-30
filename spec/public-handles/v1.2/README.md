# Public handles v1.2 — mandatory canonical identity; contacts/2

Built, not live. Owner 2026-11-09; Astra identity review and HANDLES-BELOW-NAMES.
MXIDs remain permanent and unchanged. Aliases are the unique renameable public
username. A usable principal has exactly one assigned canonical alias. Allocation
does not grant visibility, room membership, message permission or a verification badge.

## Provisioning and invariant

0424 keeps the partial unique index and adds deferred commit-time checks on alias
mutation and transitions into eligibility. Quarantine must replace the alias or
make the identity unavailable in the same transaction. Rename keeps its existing
atomic assignment/hold operation. An unrelated assistant profile edit does not
invoke allocation. Retired/suspended identities keep issued aliases as tombstones
but do not resolve publicly. Reactivation uses the existing allocator.

The authenticated Shell resolves MAS subject to MXID, reads native Matrix profile,
and calls `matrix_resolve_principal_named` atomically before returning a new usable
Atum identity. `matrix_identity_handle` returns an existing ready identity without
a profile-service dependency. Company/private CoS bind through named wrappers with
the authenticated Matrix profile and return a non-null private `_handle` assignment
to the Shell; their existing public binding shape remains compatible. Personal agents use the current assistant name.
Empty/unusable/reserved names get stable `user123456` / `helper123456_bot` defaults,
not MXID-derived hex. No legacy auth.users or atum.handles identity joins.

Missing existing identities are allocated from a reviewed profile manifest. See
`ops/scripts/handle-allocation-snapshot.sql`, `handle-allocation-manifest.mjs` and
`ops/manifests/2026-11-09-handles.proposed.json`. It is a proposal, not approval or
application. Snapshot and profile reads are GET/SELECT only. Apply loads reviewed
rows in transaction-local `atum.handle_manifest`; binding and proposed assignment
must still match. Races require refreshing/reviewing the manifest, never silent
reallocation. All assignments use the existing canonical policy/operator audit path.

## Wire compatibility

Existing contacts/1 request and response remain unchanged. The same endpoint
`POST /api/matrix/v1/aliases/contacts` accepts explicit `schemaVersion: 2`:

```json
{"schemaVersion":2,"matrixUsers":["@app-moon:atumplatform.com"]}
```

```json
{"schemaVersion":2,"revision":42,"contacts":[{"matrixUser":"@app-moon:atumplatform.com","status":"resolved","handle":"moon_bot","generation":2}]}
```

The response contains one entry per requested MXID in request order, at most 50.
Mappings include humans, matrix_agents and app_bots. Each MXID resolves at most once.
`resolved` includes a non-null handle and positive alias generation.
`not_visible` means an allocated live identity withheld by relationship/discovery;
`unknown` includes an unknown/inactive identity. Both have handle/generation null.
These distinctions intentionally replace contacts/1's indistinguishable nulls only
for explicit version 2. HTTP/network errors remain errors, never unknown contacts.

`revision` is the monotonic alias audit revision, suitable for invalidating cached
misses. Alias `generation` belongs to that spelling; after rename a new spelling may
have a lower generation. Reject older directory revisions, not a legitimate rename
whose new alias has generation 1. Revision is not a subscription: poll mounted people
lists at bounded intervals (desktop 60s). Recheck visibility after membership changes;
a newer revision is not required to revoke access. Account changes reset all caches.

## Discovery decision (owner 2026-11-09)

An exact @handle is like a phone number: the alias endpoint resolves it even if the
person opted out of name/partial search. The Synapse directory privacy module keeps
withholding all opted-out candidates from native name/partial results. Exact email
and room-based contacts retain their current discovery rule; company/paired-owner
relationships remain independently verified. This policy is server-side and common
to desktop and phone. Desktop's exact-alias insertion is retained. Possessing a
handle grants no chat authorization.

## Rollout

1. Server compatibility + configured trusted Matrix profile origin. Missing-function
   fallback is limited to confirmed pre-0424 SQL/PostgREST function absence.
2. Review fresh allocation manifest, apply 0424 transactionally, assert zero missing
   usable aliases and unchanged existing handle/generation pairs.
3. Release desktop contacts/2/cache updates. Phone contract consumption belongs to
   the separate lane; phone code is unchanged here.
4. Check existing accounts, fresh Google/password first sign-in, personal/company/
   private agents, app bots, quarantine, rename, restart and two devices.
5. Rollback SQL first, then Shell; SQL rollback keeps issued aliases and audit events.
   Chats never depend on a successful optional contacts enrichment call.

## Round 4 corrections (authoritative over the initial text above)

Retired company workspaces and their bound agents are unusable. Registered app
principals adopt app_bots.handle exactly and a deferred invariant rejects
canonical/registry divergence. Shared CoS defaults use the canonical company
handle plus _cos_bot; private CoS use company + member handle + _bot, within 30
characters with member-first truncation and numbered collisions. Prior assigned
CoS aliases are kept. Name facts are best-effort enrichment, not authorization:
identity promises only dedupe in-flight, and first sign-in uses a null name after
750 ms/failure. CoS passes the name already set without any profile read-back.

For all contacts requests, any discoverable allocated identity can return its
handle without a shared room/company link. SQL-known related identities retain
existing visibility. Unlinked opted-out and unknown IDs both answer unknown
with null handle/generation in version 2 (no existence signal). The not_visible
wire status remains accepted for compatibility; it is not an unlinked signal.
Exact @handle still finds opted-out people; name/partial search does not.

Desktop uses plain pooled 30-minute refresh, misses capped at two hours or cleared
by a directory revision change, and 96 requests/day/client in addition to the
existing 10-minute cap. Exact proof provenance survives withheld contacts. No
per-spelling generation map or rename epoch is required. Domain-off cancels work.
An old Shell's schemaVersion HTTP 400 triggers one contacts/1 fallback.

Quarantine automatically allocates a replacement before the deferred invariant
check for a still-live identity. Rollout: compatible Shell BEFORE 0424. Rollback:
SQL FIRST, then old Shell. The initial step 5 rollback ordering above is superseded.
Exact reviewed-manifest, migration-history recording and preview commands are in
`docs/session-logs/2026-11-09-handles-round4.md`.

## Contact invitations (additive, 0558, 2026-11-25)

Two authenticated alias actions, same transport, headers and error envelope as `search`:

- `POST /aliases/invite` `{email, locale: "vi"|"en", requestId: uuid}` → `{state:"invited", expiresAt}` |
  `{state:"limited", retryAfterSeconds}`. Queues a "join Atum" email; never reveals whether the address has an
  account (the client asks `search` first and invites only when it finds no one).
- `POST /aliases/accept` `{token}` (the `/j#<token>` bearer) → `{state:"accepted", inviterMatrixUser}` |
  `{state:"self"}` | `{state:"unavailable"}`. The client then opens the direct chat with `inviterMatrixUser`.

Older clients never call them; an older Shell answers 404. Operations: `docs/operations/team-space-invite-mail.md`.
