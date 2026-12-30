# Account connections v1

`atum.account-connections/1` is an account-scoped capability inventory. An owner
can read it with `POST /api/matrix/v1/device-services` and
`{"operation":"account_connections_read"}`. Shell derives the owner from the
authenticated Matrix session and calls the service-only
`atum.account_connections(p_owner)` RPC. The result is
`{profile:"atum.account-connections/1", connections:[...]}`, validated by
`AccountConnectionsSchema` in `@atum/protocol`.

Each connection has a stable `id` equal to its `provider`, a `kind`, a `custody`,
a `status`, and `reach: {chat, work, agents}`. The provider identifiers are
`codex`, `claude`, `antigravity`, `opencode_go`, `google`, `owner_chats`,
`drive`, `home_hub:<name>` and `app:<slug>`. Status is `connected`,
`needs_attention` or `not_connected`. Reach describes the connection's surface
when usable. Every row has `agents: "all"`. Work consent and live route checks
remain in force.

A plan has device custody and includes `devices` and `models` arrays. Each Mac
in the list has `deviceServiceId`, `displayName`, `status` and `observedAt`
(Mac observation in epoch milliseconds). Active enrollments with a last-known
connection become `stale` 24 hours after the platform received the last report.
A plan with stale device facts retains its last-known models and relay reach.
An explicitly disconnected Mac is omitted, and the plan becomes
`not_connected` when no connected or stale Mac remains. Each model has only
`id` and `displayName`. When several Macs advertise a model, the registry
prefers a fresh report, then the most recently received one.

Cloud rows reflect the existing Google, OpenCode Go, Drive and app installation
records. Owner chats are always connected. Home hub reach follows its
account-owned configuration record. The registry omits hub URLs, service keys,
provider credentials and login metadata.

The existing `work_subscription_report` accepts the three plan identifiers and
an optional `models` array of at most 16 unique model IDs. A disconnect clears
the list. Omitting models from a connected report preserves the last catalog for
compatibility. The report acknowledgement and legacy Codex-only Work read keep
their existing fields.
