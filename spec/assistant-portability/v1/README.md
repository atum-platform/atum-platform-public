# Private assistant portability v1

Owner-authorized 2026-09-08 companion to
`atum-app:docs/plans/2026-09-08-account-portability-and-commercial.md`.
This is an owner-only extension of the existing assistant registry. Group and
public identity projections never include private definitions.

## Wire contract

`GET /api/desktop/v1/assistants/{assistantId}/definition` authenticates the
current bearer and looks up an existing assistant belonging to that account.
It returns `{assistant, definition, definition_revision, identity_revision}`.
The assistant uses the existing snake-case registry shape. Missing definitions
return `not_found`; retirement denies both read-for-setup and mutation.

`PUT` at the same URL accepts exactly `{expected_definition_revision,
expected_identity_revision, display_name, avatar, definition}`. A revision of
zero creates a first definition. Both preconditions are checked under the
assistant row lock. Conflict returns HTTP 409 `revision_conflict`; the client
keeps its local draft and explicitly chooses whether to download or retry its
draft against newly read revisions. A retry with identical content and the same
base must return the already accepted snapshot, without advancing revisions.

The definition is strictly allowlisted:

```json
{
  "schema_version": 1,
  "soul": "# Assistant\nAuthored instructions",
  "model_alias": "binh-minh",
  "reasoning": {"enabled": true, "effort": "medium"},
  "skills": [{"name": "writing/example", "sha256": "64 lowercase hex characters"}]
}
```

`soul` is at most 65536 UTF-8 bytes. Model aliases are `binh-minh`,
`nguyet-thuc`, or `nhat-thuc`; this field is a preference, never entitlement.
Reasoning is null, `{enabled: false, effort: null}`, or `{enabled: true,
effort: minimal | low | medium | high | xhigh | max}`. These are the canonical
forms Hermes can export and materialize without changing meaning. Skills are at most 512 unique relative
slash-separated names (no dot segments, absolute paths or backslashes), with
SHA-256 of their canonical content tree. Export hashes regular non-symlink
files in sorted relative path order as UTF-8 path, NUL, bytes, NUL; it rejects
symlinks. Only references/hashes are uploaded, never executable skill bytes.
Each name is at most 200 characters. No generic configuration, paths, environment,
provider keys, browser grants, memory, chats, or machine permissions are fields.

Directory responses add `identity_revision` (server-authored, starts at 1) and
`definition_revision` (0 means not uploaded). Existing `lifecycle_revision`
remains a legacy device metadata counter, not a synchronization clock. Once a
definition exists, legacy registration cannot change metadata. Legacy
registration cannot reactivate a retired identity, regardless of its counter.
New clients use CAS definition writes for name/avatar edits. Named retirement
uses the server identity revision; local files are retained. Default assistant
adoption and non-retirement remain unchanged.

## Local materialization boundary

Electron main fetches the owner-authorized definition itself from an assistant
ID. Renderer-supplied UUIDs or snapshots are never ownership proof. Main writes
a one-use, short-lived ticket under the active account's private Hermes home at
`.atum-portability/tickets/{random UUID}.json`. The ticket contains `account_id`,
`expires_at` (Unix seconds), `assistant` (identity_id/display_name/avatar),
`definition`, `definition_revision`, and `identity_revision`. Local backend
`POST /api/profiles/materialize` accepts only `{ticket_id}`; it consumes the
ticket from its own account home and validates expiry/schema. Main must fence
both fetch and ticket creation on the current account generation and never
expose a ticket to another account. Ordinary clone semantics still mint a new ID.

The local backend installs into deterministic `agent-{identity UUID}` using an
atomic staged directory rename. Existing matching managed identity is reused;
unrelated profiles are never rebound. Repeated setup and lost responses are
idempotent. It applies the source definition rather than cloning the destination
master. Required skills must be available locally at their exact content hash;
missing skills return an explicit `missing_skills` result. Ordinary setup never
overwrites an existing profile. The explicit **Apply cloud version** action adds
`apply_existing: true` to the main-owned ticket, validates all skills before
writing, retains an account-local recovery backup, and replaces only portable
settings on the same managed identity. It preserves credentials, history,
memory and unrelated configuration. It starts a fresh conversation; the active
Hermes agent object and its cached prompt remain intact.
`GET /api/profiles/{name}/portable-definition`
exports this exact allowlist, and exposes unsupported local settings as an error.

## State matrix and parallel MECE workstreams

Loading retains current local agents; empty is successful absence; cloud errors
retain known rows; metadata-only cloud agents show source upload required;
downloadable agents offer setup; missing skill versions prevent silent partial
setup; conflicts retain the local draft; retired rows hide after successful
refresh; account switches clear account caches and arrangement.

A (coordinator): canonical contract, SQL 0105, cloud handlers, account authority,
integration and verification. B: local Python portable export/materialization
module, API seams and real temp-home tests. C: Electron private transport and
account-fenced ticket custody. D: renderer roster, setup/sync and account-scoped
arrangement. B/C/D consume the frozen contract above; C and D assemble after
their interface is present. No nested review, PR, deployment or independent CI.
Commercial entitlement SQL 0107 is disjoint from assistant SQL 0105 and follows
this contract assembly. Remote execution and raw personal-data migration remain
later stages. One assembly review follows focused real-path verification.
