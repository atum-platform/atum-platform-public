# `atum.google-connection/2`: the turn-scoped Google access-token file

- **Row:** H-G / CP-P4 account-level Google custody: the Shell-held refresh token, the 13-scope owner grant and the turn-scoped access-token file. Authored on 2026-10-21.
- **Base:** `atum.google-connection/1` at `spec/google-connection/v1`, pinned `b67d404ef06dc49b4920c71be82923e433b629889db5944beb082729f730136d`. /1 is frozen and unchanged.
- **Wire profile:** `atum.google-connection/1`. The document is version 2; the messages the Shell, platform and controller exchange still identify as /1.
- **Providers:** Platform Shell callback and sealed custody; DA enrollment/turn authority; Cloud controller turn-sandbox hydrate header.
- **Consumers:** S-A controller Google broker; S-B desktop; mobile.
- **Boundary:** contract and synthetic fixtures only. No OAuth client, secret, migration, route, controller, sandbox or production data change is included.
- **Status:** unmerged 2 candidate; frozen when merged, and never edited after.
- **Checked by** `pnpm verify:s1-contracts`.

## Why 2

`atum.google-connection/1` says "the sandbox receives neither" the refresh nor the access
token (README, Authority and custody) and its `google.custody.vectors` accepts a `sandbox` row
with `accessCredential: absent`. That was true before full power. Since migration 0290 the
controller writes the turn's access token into the turn's ephemeral `HERMES_HOME` as
`google_token.json`; the file is real and the /1 statement is not.

2 is the truthful statement. It is a major version because the custody row is not a shape a
minor version can widen: /1's row is false, not narrow. Every /1 route, message name, direction
and state machine is kept. The scope set is corrected from 7 to the 13 that 0290 holds, and the
custody conformance set is replaced. /1 stays on disk byte-identical for consumers that validate
it; a consumer that validates /2 gets the current truth.

## The two classes

| Class | Value | Where it lives | Lifetime |
| --- | --- | --- | --- |
| Refresh credential | the owner's Google refresh token | sealed ciphertext in `atum_private.google_connections`; plaintext only in Shell memory during an exchange | until disconnect or revocation |
| Access capability | a one-hour Google access token | Shell memory, then controller memory, then the turn's `google_token.json` (0600) | at most one hour, and never past the turn |

The refresh credential never enters the controller, the database in clear, the sandbox, a home,
a log or a backup. The controller asks the Shell to mint; the Shell opens the sealed refresh
token, exchanges it, and returns only the access token. A provider response that contains a
refresh token is refused (`apps/shell/src/lib/google-connection-authority.ts`, the mint's
`body.refresh_token !== undefined` check).

## The turn credential

The hydrate archive has one JSON header line, the home's `files`, and, beside them, a
`credentials` map. The map's allowed names are exactly two:

| Name | Contents | Notes |
| --- | --- | --- |
| `google_token.json` | `token` (one-hour access token), `expiry`, `scopes`, and the literal placeholder `atum-cloud-managed` at `refresh_token`, `client_id` and `client_secret`; `type: authorized_user`, `token_uri` | written at the root of `HERMES_HOME`, mode 0600 (permission bits 384), at most 16384 bytes |
| `google_client_secret.json` | `installed` with the same placeholder and the localhost redirect | the reader the skill's scripts require; it holds no secret |

The placeholders are constants, not credentials: `atum-cloud-managed` grants nothing and is
recognised by the Hermes reader as "Atum renews this at the next turn". The real client secret
lives in the Shell's environment and never enters the sandbox.

A turn credential is **never** in a home's file list, never among the hydrate archive's
`files`, and never in a persisted archive, an export or a backup. It rides the archive's
separate `credentials` header; the home manifest denies both names (`hydrationDecision`),
the hydrate helper writes each once at the root with mode 0600 and returns a count, and an
export that carries either name is refused. A credential exists only in the turn's tmpfs and
dies with the sandbox.

The controller never places a credential in the system prompt, a tool schema, a model endpoint
configuration or any other model context; the endpoint gets the opaque model grant, which is a
different capability. The agent's own file tools refuse `google_token.json`, and a
credential-shaped value in tool output or the final answer is redacted. Those two guards are the
companion app lane of the same slice; until they land, the pack states the requirement the turn
must meet, not a claim that the current image already meets it.

## The grant and its scope

The connection is **owner-scoped**, per 0290: every active, non-app agent of the account may
mint. The account grant holds exactly these thirteen scopes, in this order:

1. `openid`
2. `https://www.googleapis.com/auth/userinfo.email`
3. `https://www.googleapis.com/auth/gmail.readonly`
4. `https://www.googleapis.com/auth/gmail.send`
5. `https://www.googleapis.com/auth/calendar.calendarlist.readonly`
6. `https://www.googleapis.com/auth/calendar.events`
7. `https://www.googleapis.com/auth/drive.readonly`
8. `https://www.googleapis.com/auth/gmail.modify`
9. `https://www.googleapis.com/auth/calendar`
10. `https://www.googleapis.com/auth/drive`
11. `https://www.googleapis.com/auth/contacts.readonly`
12. `https://www.googleapis.com/auth/spreadsheets`
13. `https://www.googleapis.com/auth/documents`

The first seven are 0241's set; the remaining six are what Hermes' `google-workspace` skill
asks for. `atum_private.google_scopes_valid` compares the array exactly, so a connection holding
any other set is refused. The token response carries the same ordered array. A `ready`
connection therefore always has thirteen scopes; `google.ready-scopes.vectors` pins that count.

`approvedAgents: ["main"]`, `latchState` and `modelPolicy: google_protected_only` remain in the
status and token messages because they belong to /1 and consumers validate them. Per 0290 they
are compatibility labels, not a route restriction or an eligibility rule.

## Negative space

`google.wire-negative.vectors` states, per channel, what a credential may be:

| Channel | Refresh token | Client secret | Access token |
| --- | --- | --- | --- |
| Shell token response | absent | absent | one-hour bearer |
| Controller hydrate header | absent | placeholder only | one-hour bearer |
| Home export | absent | absent | absent |
| Model context | absent | absent | absent |

A fixture that puts a refresh token on any wire, or an access token in an export or model
context, is rejected. The database row's sealed ciphertext is the only place a refresh credential
is durable, and `google.custody.vectors` says so row by row.

## Conformance

Every `accept` fixture is a valid message or vector and every `reject` fixture names the
violation category its `contract.json` entry records. The checkers prove the pack is
self-consistent; a provider or consumer proves the wire in its own tests. `packages/protocol`
mirrors the message and vector shapes.
