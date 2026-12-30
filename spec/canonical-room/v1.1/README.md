# `atum.canonical-room/1.1`: generic app Start chat

This frozen additive pack carries every `atum.canonical-room/1` fixture byte-for-byte. It adds one native owner route: `POST /api/matrix/v1/apps/{slug}/bot/start`. The server arbitrates the canonical room; the native client creates a room only when instructed.

## Wire

The strict JSON body is `{requestId, appVersion?, roomId?}`. `requestId` is a UUID idempotency key. `appVersion` is an optional bounded compatibility hint and grants no authority. `roomId` is the only candidate the client may name. The authenticated owner and native caller class come from the MAS bearer, while the path slug is resolved from the database catalog. The client never supplies an app id, bot, bot user, installation, subject, disclosure, link, or turn authority.

A successful response is exactly one of:

- `{state:"ready", roomId, botUserId}` — a canonical room is selected. On a call without a candidate this is an unproven lookup, not a fresh room proof.
- `{state:"create", botUserId}` — none exists. Create a plain, unencrypted 1:1 DM, set `is_direct`, invite `botUserId`, then repeat the same `requestId` with the resulting `roomId`.
- `{state:"unavailable", reason}` — `reason` is one of `app_unavailable`, `bot_unavailable`, or `not_published`.

Malformed input, changed idempotency input, and a failed room proof use the existing no-store Matrix HTTP error envelope; they are not `unavailable` success states.

## Verification and arbitration

A room proof is point-in-time current state from the GET-only Synapse admin state endpoint. The `m.room.create` sender is the MAS owner, who is joined; the join rule is `invite` or `knock`; the only joined or invited users are that owner and the resolved published bot; the bot is joined or invited; and the room is neither encrypted, tombstoned, nor a space. Existing verified plaintext-preferred DMs can therefore be adopted without creating a duplicate. The proof does not interpret room-v12 `additional_creators` or power levels, does not establish exclusive creation or current control, and does not guarantee that state remains valid after the GET.

The private database transition is insert-if-absent. Concurrent candidates converge on one winner. Every caller receives the winning room in `ready`; a losing client leaves its candidate and opens the winner. No candidate, or the same room as the winner, returns `ready` unproven without room verification. A client that determines its canonical room is dead must create or choose a new plain DM and propose it as `roomId`; a no-candidate call cannot repair the mapping. For a different candidate, the platform re-verifies the existing canonical room once. A valid canonical room wins without candidate I/O. If the canonical room is invalid and the candidate verifies, SQL compare-and-swaps the exact old mapping and records the old-to-new replacement; an invalid candidate is refused. The candidate commit rechecks app/version/bot availability. Private request and replacement replay evidence is retained for 30 days and pruned by authenticated maintenance. Opening a chat never accepts disclosure, links an account, creates identity authority, or authorizes a turn.

Run `pnpm verify:canonical-room-contract` for both independent pack validators, deterministic author checks, behavior tests, and the `@atum/protocol` mirror.
