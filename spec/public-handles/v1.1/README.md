# Public handles v1.1: handles for people you already know (`atum.public-handles/1`, additive)

Status: build contract, 2026-11-05. Adds one route to the five of
[`../v1/README.md`](../v1/README.md); nothing in v1 changes. Canonical schemas:
`packages/protocol/src/public-handles.ts` (`PublicHandleContactsRequestSchema`,
`PublicHandleContactsResponseSchema`). Storage: migration `0405_alias_directory_contacts.sql`.
Shell: `apps/shell/src/lib/matrix-alias-contacts.ts`.

Owner request, 2026-11-05: handle names go below display names everywhere a person is found or
picked, "excluding in chat ... when we already know who it is, only need display name, otherwise
include handle". The desktop half is `atum-app` PR #848. Its known gap is the reverse of
`/aliases/lookup`: the directory answers handle to holder, and there was no way to ask which public
handle a Matrix user ID has, so a contact nobody had searched for showed no handle.

## The route

`POST /api/matrix/v1/aliases/contacts`, a MAS bearer of the native domain client and nothing else
(no `Origin`, no cookie, no `x-atum-principal`: each `403`), `Content-Type: application/json`,
body at most 16 KiB.

```json
{ "matrixUsers": ["@user-4c65a1b2c3d4e5f60718293a4b5c6d7e:atumplatform.com", "@agent-aaaaaaaaaaaaaaaaaaaa:atumplatform.com"] }

200
{ "contacts": [
  { "matrixUser": "@user-4c65a1b2c3d4e5f60718293a4b5c6d7e:atumplatform.com", "handle": "poon" },
  { "matrixUser": "@agent-aaaaaaaaaaaaaaaaaaaa:atumplatform.com", "handle": null } ] }
```

- 1 to 50 **distinct** local Matrix user IDs (`^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$`,
  at most 255 bytes). Anything else, a duplicate, an extra field or an empty list is `400`.
- The answer has exactly one entry per requested ID, in request order, with `matrixUser` and
  `handle` only. `handle` is the stored form (`^[a-z][a-z0-9_]{2,31}$`) or `null`. No room ID,
  principal, kind, generation or reason is ever returned.
- A person's own Matrix ID, a contact's, an agent's and an app proxy's all go in the same list.

## Who can be answered (the privacy rule)

A handle is returned only for a person the caller **already knows**. All of these must hold:

1. **A relationship the platform can verify**, one of
   - the caller themself, or one of the caller's own assistants (`atum.matrix_agents.owner`);
   - a person who is an **active member of a company the caller is an active member of**
     (`atum_private.company_memberships`, read in SQL, 0405); the company roster already shows
     that person's handle, so nothing new is revealed;
   - a person (or assistant) in a **Matrix room the caller has joined too**: the Shell reads
     Synapse's admin `GET /_synapse/admin/v1/users/{user}/joined_rooms` for the caller and for the
     person, on the same verifier bearer `userDiscoveryEnabled` and `synapseRoomState` use, and
     intersects the two lists. Invites and knocks are not joined. The room IDs never leave the Shell.
2. **Not opted out.** For the room path only, the person's `io.atum.profile.discovery` account data
   must not say `{"enabled": false}` (the same preference that hides them from the directory search
   and the exact-email search). An opted-out person is withheld from everyone but themself, their
   owner (for an assistant) and their company.
3. **A live holder with an assigned handle** (0154): a handle that is free, held, reserved,
   quarantined, or whose holder is suspended, a retired assistant or has no handle reveals nothing.

Everything else answers `handle: null`, and the answer never says which: an unknown ID, a stranger,
an opted-out person, a suspended person and a person with no handle look identical. That is the
anti-enumeration property: a caller cannot learn whether an ID they were not already tied to even
exists, and cannot walk the directory, because it only answers for IDs the caller already holds
and is tied to. Residual limit: someone who shares any joined room with the caller, a large
public room included, is answerable. Private rooms are the norm in Atum (group chats, channels);
a public-room restriction is a follow-up if public rooms with strangers become a product surface.

## Why this is the native path

Room membership lives in Synapse, which is the authority for it; the platform already runs
Synapse admin reads with a dedicated bearer (`synapseRoomState`, `userDiscoveryEnabled`) and keeps no
copy of room membership in SQL. The company relation lives in SQL. So each authority answers its own
relationship, and the handle is read only from the alias directory (0154), never copied. Synapse's
own `user_directory/search` was not used: it needs the caller's Matrix access token, which the
native domain client does not hold, and it searches names, not IDs.

## Budgets and errors

Counted per signed-in owner on `atum.check_rate_limit`, like `check` and `lookup` (0177), but a
batch is one request: **30 requests in ten minutes and 300 a day**. A spent budget is `429` with
`Retry-After` (seconds, at most a day). Errors are `{"error": "matrix_<status>"}`:

| Status | When |
|---|---|
| `400` | malformed body, a non-JSON content type, an ID outside the grammar, a duplicate, 0 or more than 50 IDs, an extra field |
| `401` | no bearer, or a token MAS does not vouch for |
| `403` | cookie/`Origin`/`x-atum-principal` sent, or the caller is not an active person |
| `429` | the budget is spent |
| `503` | the directory, Synapse or MAS is unavailable, or answered outside this contract; also when this route is not configured |

A client never treats an error as "no handles": a failed batch is retried later, not cached as
null. (A `404`/`307` from a Shell that predates this route means the same: show names only.)

## Caching

The Shell reuses a joined-rooms or discovery read for 60 seconds per process, no longer: rooms and
the preference change. The client may remember a returned handle for as long as it already
remembers a directory-confirmed handle (the desktop uses 7 days, under the 30-day reservation of a
renamed handle) and should not remember a `null`: it asks again the next time the person appears in
a list it has not asked about.

## What a client sends

Ask once for the IDs a screen is about to show a second line for, those whose handle it does not
already know, batched in lists of at most 50. Ask for people found by name or via a room; do **not**
ask inside a conversation (title bar, senders, bubbles), where the display name alone is enough. A
person found by exact handle (`/aliases/lookup`) already carries their handle.

## Order and rollback

Platform first: migration 0405, then the Shell with the route, then clients. Rollback:
`supabase/rollbacks/0405_alias_directory_contacts.down.sql` drops the two functions and changes no
data; a client that calls the route afterwards gets `503` and shows names without handles.

## Visibility amendment, owner 2026-11-09

The wire shape above remains contacts/1. The visibility restriction to known
relationships is superseded by v1.2 round 4: allocated discoverable name-search
results may be enriched without a shared room/company; opted-out unlinked users
remain withheld. Exact public @handle lookup remains available independently.
