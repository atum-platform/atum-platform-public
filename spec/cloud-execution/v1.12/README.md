# `atum.cloud-execution/1.12`: the turn sandbox's derived capabilities

- **Row:** Secrets custody item 20 (D2/D3): the turn-scoped Google access-token file and the closed sandbox capability list. Authored on 2026-10-21.
- **Base:** `atum.cloud-execution/1.11` at `spec/cloud-execution/v1.11`, pinned `4693d60e2016fef725994a8ecec7de9eeb7c36af606a3f4e1c578724d7d5b3a4`. Every 1.11 type, message, invariant and fixture is carried byte for byte.
- **Dependency:** `atum.google-connection/2`, pinned `2e1d775d1907a8b5df70c7997d95911999047d9fb0634318d95f2b82ed68b74b`.
- **Boundary:** contract and synthetic fixtures only. It changes no route, environment variable, sandbox template, controller, migration or flag.
- **Status:** unmerged 1.12 candidate; frozen when merged, and never edited after.
- **Checked by** `pnpm verify:s1-contracts`.

## Why 1.12

The frozen 1.8 pack says the Google access credential is "memory-only" with
`sandboxPersistence: none`, and 1.8 A8 lists four optional Google environment names. The
merged full-power path (0290) ships none of those names: the controller writes the turn's
access token as a 0600 file in the turn's `HERMES_HOME`, through the hydrate archive's
`credentials` header. 1.12 states that path without rewriting 1.11, which stays byte-identical.

This is not a new secret class. It is the second **derived capability** the sandbox may hold,
beside the model grant. A capability is minted for the turn, bound to it, and dies with it. A
durable secret is never a capability.

## The two capability channels

| Capability | Channel | Shape | Lifetime |
| --- | --- | --- | --- |
| Model grant | the closed environment: `ATUM_MODEL_BASE_URL`, `ATUM_MODEL_KEY`, `ATUM_MODEL_ALIAS` | opaque bearer, stored as a digest, aliased, ceilinged, lease-bound | the turn |
| Google access token | the hydrate archive's `credentials` header | `google_token.json` at the root of `HERMES_HOME`, mode 0600 (permission bits 384), at most 16384 bytes, and `google_client_secret.json` beside it | at most one hour, never past the turn |

The Google file holds the one-hour access token and the literal non-secret placeholder
`atum-cloud-managed` at `refresh_token`, `client_id` and `client_secret`. It carries the 13
scopes of 0290. It is not in a home's file list, not among the archive's `files`, and not in
an export or a backup; it is never in model context; and the agent's own file tools refuse it,
with credential-shaped values redacted from tool output and the final answer. The real refresh credential never leaves the Shell. The
companion app lane implements the two guards; this pack states the requirement.

## The closed environment (A16)

The environment list does not change. It still has exactly the required and optional names of
§6.4, and the only credential-shaped values are the model grant's three names. The four Google
names of 1.8 A8 are not emitted by the full-power controller. No credential name is added, and
a sandbox that sees any other name refuses it.

## Negative space

The conformance vectors pin that a capability is never durable, never in model context and
never survives the turn; that the credential pair is exactly the two allowed names; and that a
refresh token is on no wire at all. A file in a home, an extra name, a lifetime past one hour
and a credential-shaped sandbox environment value are all refusals.

## Relation to 1.11 and 1.8

1.11's daily-cap refusal is untouched. 1.8's `google.sandbox-env.vectors` is carried because
1.12 carries every 1.11 fixture; A16 records that those four names are superseded by the hydrate
header. The dependencies carry `atum.google-connection/1` from 1.8 and add
`atum.google-connection/2`; A15 is the operative one from 1.12 on. Consumers that validate
1.11 keep validating it; a consumer that validates 1.12 gets the current turn contract.

## Conformance

Every `accept` fixture is a valid message and every `reject` fixture names the violation
category its `contract.json` entry records. The two checkers prove the pack is
self-consistent; a controller or sandbox proves the wire in its own tests.
