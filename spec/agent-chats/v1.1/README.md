# `atum.agent-chats/1.1`

Status: frozen additive Team Space awareness extension to
`atum.agent-chats/1`.

The list window is clamped to 365 days (`31,536,000,000` ms) instead of 60
days. Existing list/read/search limits, pagination cursors, response byte cap,
rate limit, encryption behavior, read-only Matrix allow-list, and personal-room
bytes are unchanged.

A current Team Space channel or company conversation includes:

```json
{"space":{"kind":"company","companyId":"…","name":"Anka Studio"}}
```

The platform derives this label from the room binding plus current company
membership and current channel admission or conversation participation. Matrix
membership alone is not authority. Personal rooms omit `space`, preserving the
v1 room shape. This pack is released by `@atum/protocol` 0.7.54 and migration
`0338_agent_team_awareness.sql`; the frozen v1 digest remains unchanged.
