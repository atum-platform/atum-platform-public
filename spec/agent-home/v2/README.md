# `atum.agent-home/2`

This major replaces archive-as-home semantics with one encrypted working home mounted read/write on
the agent's stable cloud computer. The binding includes owner, agent, computer, home and disk; a
mismatch never mounts. Sealed generations are immutable recovery checkpoints, not another writable
home. The one platform placement record carries `selectedGeneration` and is CAS-versioned by
`placementRevision`; there is no separate pointer or pointer revision. Rollback is a placement update
to an older sealed generation at or above the floor.

Each checkpoint declares its parent and manifest. Home compatibility and the placement record declare
the format, minimum executor and monotonic rollback floor. The floor prevents selecting a generation
whose format or runtime can no longer be safely served. No
process-memory checkpoint is valid home state.

Migration is import-once. The v1.x `agent.commit` generations and v2 sealed checkpoints are the same
generation lineage. The import key is derived from source home identity plus source generation and can
create exactly one generation and placement result;
a replay returns `already_imported` with the same generation. A mismatched replay is refused, and
an ambiguous effect stays `uncertain`. Controllers below device protocol 3 cannot claim a migrated
agent. Old desktop and phone clients receive `update_required` instead of an empty or fabricated
home.
