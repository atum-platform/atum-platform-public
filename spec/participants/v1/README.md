# atum.participant-ref/1

Frozen participant fixtures consumed by the protocol and mirrored desktop tests.
IDs reference existing users, assistants, apps and app installations; no registry
or entity is created by parsing/resolution. Types use existing `user`, `assistant`
and `app` wire vocabulary. The app ref's `app_installation_id` stays in trusted
main/server code; flat snapshots omit all relationship authority fields.

The existing desktop manifest route accepts `x-atum-participant-refs: 1`. A
capable response includes optional `participant_ref` and `participant` beside the
unchanged manifest. A missing relationship returns both as null; an unavailable
authority read is an error. Legacy requests keep their original response shape.
No-link-mode apps remain catalog entities without a fabricated linked participant.

The flat `participant` message metadata group wins over legacy identity groups
only when its required kind, ID, display name and (for owned entities) owner ID
are valid together. No fields are merged across groups. Server reply acceptance
captures labels; old messages are not backfilled from current relationships.

Mirror: `atum-app/spec/participants/v1/fixtures.json`. Changes to this version
require matching fixture tests in both repositories.
