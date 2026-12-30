# Local macOS messaging v2 — artifact resolution amendment

This additive amendment carries the already-deployed specialist
`metadata.resource_refs` into the authenticated desktop message projection and
defines the one resolver used by the Action Panel. It does not modify the
frozen local-messaging v1 or `atum.artifact/1` bytes.

The message remains transcript-first. A resource reference is a bounded,
URL-free pointer: `kind`, opaque `resource_id`, generic `type`, user-visible
`title`, `generating|ready` status, and optional `{ "intent": "open" }`.
At most 16 references are projected. Unknown keys, duplicates, paths, URLs,
credentials, and malformed arrays fail closed and are not projected.

The desktop resolves a reference only through:

`GET /api/desktop/v1/conversations/{conversation_id}/artifacts/{resource_id}`

The verified bearer supplies the user authority. The server binds the opaque
resource to that exact conversation and derives the app from its specialist
participant. The request has no user-id or app-slug authority input. An
optional opaque `revision` query is fail-closed until a later resource-reference
version carries a matching revision.

Success is `200 { "artifact": ... }`, validated against the provider artifact
schema and returned with `Cache-Control: no-store`. A provider artifact may
carry its contract-defined display URL; an interactive embed is retained only
when it is unexpired and same-origin under the provider's `/atum/embed/` path.
Stored/projected references contain neither. Stable non-success states use the existing desktop error envelope and
`error.details.artifact_state`:

| State | HTTP | error.code |
| --- | ---: | --- |
| `missing` | 404 | `not_found` |
| `denied` | 403 | `forbidden` |
| `offline` | 503 | `temporarily_unavailable` |
| `unsupported` | 409 | `feature_unavailable` |

These states are not interchangeable with an empty artifact. A sibling
conversation, forged app authority, missing settled pairwise identity, stale
revision, provider failure, and unsupported app capability all remain distinct
fail-closed outcomes.
