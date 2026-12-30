# `atum.company-workspace/1.8`: bounded collections and channel-create recovery

Status: frozen additive Team Space reliability minor. Base:
`atum.company-workspace/1.7` at `6aef436b78d3fc13550f3f748e39c0526887124bcd47a516ae782225e9c6041d`. Select native collection pages
with `Atum-Company-Wire: 1.8`. Every 1.1–1.7 message remains unchanged; only
the page and recovery messages introduced here use `schemaVersion: 9`.

## Honest launch limits

- A company supports at most **100 current memberships** across active,
  invited, and revoking states. Removed membership history is retained and
  paged. A 200-member Team Space is not supported by this contract.
- A company supports at most **100 logical channels total**, including archived
  channels. Archive does not release capacity.
- A company supports at most **100 company conversations total**, including
  read-only conversations. Hiding a conversation does not release capacity.
- Every page contains 1–100 items. `nextCursor` is an opaque, route-bound
  base64url token or `null`. Callers must consume every page; they must not
  parse, modify, compare, or persist cursor internals as business data.
- Invitation-attempt, removed-member, channel-admission, and invite-link
  history is retained and paged. Predecessor responses remain parseable by
  returning at most 100 rows, with live/current rows before bounded history.
- Invite links retain the existing limits: at most 20 live links per company,
  at most 10 creations per administrator per hour, and at most 100 uses per
  link. Historical links do not disappear when they leave the predecessor page.

Creating channel or conversation 101 fails before insertion with the typed
`channel_limit_reached` or `conversation_limit_reached` conflict. Reusing an
existing exact conversation participant set remains idempotent at capacity.

## Collection routes

The existing routes accept the 1.8 header and optional `cursor` and `limit`
query parameters. Administration additionally requires
`collection=members|invitations`.

- `GET /api/matrix/v1/companies/{companyId}/administration`
- `GET /api/matrix/v1/companies/{companyId}/invite-links`
- `GET /api/matrix/v1/companies/{companyId}/channels`
- `GET /api/matrix/v1/companies/{companyId}/channels/browse`
- `GET /api/matrix/v1/companies/{companyId}/channels/{channelId}/members`
- `GET /api/matrix/v1/companies/{companyId}/conversations`

Every response is closed and contains exactly `schemaVersion`, `collection`,
`items`, and `nextCursor`. Authority filtering occurs before ordering and
pagination. A cursor grants no authority; every page rechecks the caller.

## Lost begin-create recovery

`POST /api/matrix/v1/cloud/controller/company-channel-rooms/recover-create`
is controller-only. It accepts the exact company, channel, abandoned attempt,
and `providerAbsent: true`. The platform re-arms only when that exact attempt is
still unknown, unbound, and quiet for at least ten minutes. The operator or
controller must first search immutable provider metadata and prove no room for
that attempt exists.

Recovery writes a fresh random attempt. Late results for the abandoned attempt
cannot begin or bind the replacement. This is not an automatic blind retry and
does not authorize recovery when Matrix creation may have happened.
