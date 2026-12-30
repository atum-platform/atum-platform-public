# Public handles v1 (`atum.public-handles/1`)

Status: build contract, 2026-10-08, for desktop 0.19.2 and the platform deploy before it.
Canonical schema: `packages/protocol/src/public-handles.ts`, package `@atum/protocol@0.7.24`.
Storage: migrations `0154_alias_directory.sql`, `0177_human_matrix_users.sql` and
`0208_alias_renames.sql`. Operations: `docs/operations/matrix-domain-authority.md`,
"Handle renames (0208)".

A public handle (`@lan`, `@lan_helper_bot`) is a changeable name over a permanent principal
and its permanent Matrix ID (`@user-<32 hex>`, `@agent-<20 hex>`). Mentions, rooms and
relationships follow the Matrix ID, never the handle. This contract writes down the five
routes of the alias directory under `/api/matrix/v1/aliases`, the first four as they shipped
in 0154 and 0177 (also listed for the phone in `spec/mobile-native-api/v1`), and the fifth,
the rename, which 0208 adds (public launch G4-18b).

## The owner's decisions

- Handles are aliases over permanent Matrix IDs (owner decision O5, the identity amendment
  of 2026-09-28). Alias text never becomes a MAS username or a sign-in key.
- One namespace for everyone. People, agents, app proxies and companies all take handles from
  the one directory, so no handle can equal another principal's.
- Bots end in `_bot`: agents and app proxies always, people and companies never.
- Reserved roots (G4-18e): Atum's service names, public figures and places, 12 religious and
  8 official-office roots, and since 0208 the names 0007 and 0069 already reserved (moon,
  ben, andy, taylor, troly, mod, helpdesk, abuse, root, api, www). Claims and renames wait
  until the owner approves the policy version (`alias_claims_closed` until then).
- Renames (G4-18b): one voluntary rename per principal per rolling 30 days, enforced on the
  server, and a 30-day hold on the old handle for its owner. Support and anti-impersonation
  actions are separate audited operator operations.

## Ownership

The platform owns the directory, its policy and every rule above. A client may check a
handle's grammar and suffix before it asks, to save a request, but it never decides
availability, reservation, the 30-day rule or ownership; it shows what the server answers.

## Grammar

A handle is lowercase ASCII, a letter first, then letters, digits or `_`, 3 to 32
characters: `^[a-z][a-z0-9_]{2,31}$`. Input may carry a leading `@` and capitals, which fold;
anything else (a hyphen, a dot, an accent) is refused, never mapped. Requests carry at most
33 bytes per handle.

## Routes

All five take a MAS bearer of the native domain client and nothing else: no `Origin`, no
cookie, no `x-atum-principal` (each `403`). The owner is the token's person; a request can
select only that person or, with `assistantId`, one of their own active assistants (an
unknown, retired or foreign one is `404`). App proxies and companies are named by operators.

| Route | Method | Input | Answer |
|---|---|---|---|
| `/aliases/check` | GET | query `handle`, optional `assistantId` | `{handle, available, code}` |
| `/aliases/lookup` | GET | query `handle` | `{handle, state}`, or the holder when `state` is `assigned` |
| `/aliases/current` | GET | optional query `assistantId` | `{handle, generation}`, or `null` |
| `/aliases/claim` | POST | `{handle, requestId}`, optional `assistantId` | `{handle, state: "assigned", principal, generation}` |
| `/aliases/rename` | POST | `{handle, from, requestId}`, optional `assistantId` | the claim's answer and `previous` |

`check` and `lookup` count against the owner's budgets (0177: 30 in ten minutes and 200 a
day each). A client checks when the person pauses or presses Check, never per keystroke.
`check` is advisory: a later claim or rename can still lose to someone else. `code` is one of
`alias_invalid`, `alias_bot_suffix_required`, `alias_bot_suffix_reserved`, `alias_reserved`
and `alias_unavailable`, and is `null` exactly when `available` is true. Since 0208 a handle
held for the asking person (their own old handle, or one an operator holds for them) checks as
available to them, and a hold that has ended checks as available to everyone.

`claim` gives a principal its first handle. A principal that has one is refused
(`409`); that is what `rename` is for. Both are idempotent per owner and `requestId`: the
same request answers what it answered the first time, with `replayed: true`, and the same
`requestId` for another change is `409`.

### The rename

```json
POST /api/matrix/v1/aliases/rename
{ "handle": "lan_helper_bot", "from": "lan_helpr_bot", "requestId": "<uuid>", "assistantId": "<uuid>" }

200
{ "handle": "lan_helper_bot", "state": "assigned", "principal": "<uuid>", "generation": 1,
  "previous": "lan_helpr_bot" }
```

- `from` is the handle the person was shown. If the target holds another handle now, or none,
  the rename is refused (`409`) and changes nothing; the client reads `current` again.
- `handle` must differ from `from`, pass the grammar, the suffix rule and the reserved roots,
  and be free or held for this person.
- On success the new handle is assigned (its generation is one more than any earlier holder's)
  and `previous` is held for the person for 30 days: during the hold only they can give it to
  themselves or one of their agents; afterwards anyone can take it. Nobody answers to it in
  the meantime (`lookup` answers `unavailable`).
- Every change to a handle is one audit event on that handle (`atum_private.alias_events`,
  action `rename`), naming the person who acted.

### Errors

Errors are `{"error": "matrix_<status>"}` with no SQL text; two carry a reason:

| Status | When | Body |
|---|---|---|
| `400` | malformed input, a handle outside the grammar, the suffix rule, or the same handle | `matrix_400` |
| `401` | no bearer, or a token MAS does not vouch for | `matrix_401` |
| `403` | the policy is not yet approved | `matrix_403`, `details.reason: "alias_claims_closed"` |
| `403` | not this person's to name, a suspended person, a retired agent | `matrix_403` |
| `404` | an unknown, retired or foreign `assistantId` | `matrix_404` |
| `409` | taken, reserved, replaced since it was shown, or a reused `requestId` | `matrix_409` |
| `429` | a check or lookup budget is spent | `Retry-After` seconds, at most a day |
| `429` | a second rename inside 30 days | `details.reason: "alias_rename_too_soon"`, `Retry-After` seconds until the next one, up to 30 days |
| `503` | the directory is unavailable, or answered outside this contract | `matrix_503` |

A client never treats an error as "no handle": a failed `current` is not `null`.

## Consumer rules

- Show the handle the server holds (`current`), and change it only through `rename` with that
  handle as `from`.
- Before a rename, say that the old handle is kept for the person for 30 days and that the
  next change is possible after 30 days. After a `429` with `alias_rename_too_soon`, say when
  (now plus `Retry-After`).
- After `403` with `alias_claims_closed`, say that handles are not open yet, not that the
  person lacks permission.
- Keep a sent claim or rename until its answer is known, and resend the same `requestId`
  after a lost answer.

## Order and rollback

Platform first: migration 0208, then the Shell with `/aliases/rename`, then clients. A client
that calls `rename` before the Shell has it gets `404`/`307` and shows the handle unchanged.
0208 adds the reserved roots only to an unapproved policy version, so it is applied before the
owner approves v1. Rollback: `supabase/rollbacks/0208_alias_renames.down.sql`, refused once
anyone has renamed or the policy holding the new roots is approved.

## Next revision (not in this build)

G4-18c's safe resolution (links and QR codes carry the target and its generation, and a stale
one shows a reassignment notice) and the phone's rename (`spec/mobile-native-api` v2).
