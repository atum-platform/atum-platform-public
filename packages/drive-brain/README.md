# Account cloud Drive Brain — built, not activated

One service instance and private datastore per personal account, beside
its existing owner-local Drive copy. Cloud Drive Brain pins GBrain **`v0.60.843.0`**
in `packages/drive-brain/pin.json` (verified by size and SHA-256), unified with
`packages/local-brain/pin.json` and `deploy/executor/host-ops.sh`.
This package reuses `local-brain`'s environment and ownership-lock code, not its
awareness API or receipt ledger. Drive documents never enter awareness receipts.

Native folder **import**, not Git sync, parses/chunks/indexes Markdown. The thin
adapter selects Markdown (`.md`, `.mdx`, normalized to lowercase staged `.md`/`.mdx`
while keeping the exact original filename in citations) and plain text (`.txt`,
projected to collision-safe `<name>.txt.md` while keeping the original `.txt` Drive citation)
across either the legacy single `brain` directory or an optional multi-root
`roots` array (for example `Brain`, `Projects`, `Inbox`, `Agents`, `Workspaces`).
Built-in exclusions skip drafts, conflict copies, temp files, hidden dot-folders
(`.atum/`, `.git/`, `.obsidian/`), the `Atum/` system folder, `node_modules`,
credential/secret filenames, symlinks, NUL-containing binaries, and unsupported
attachments. Staging preserves real nested relative paths and supported YAML
frontmatter (including quoted keys) at the top of Markdown files (unlocking
native GBrain wikilinks, backlinks, titles, and tags) while stripping reserved
top-level `id`/`slug` keys so user frontmatter cannot trigger slug-mismatch
import aborts or alias another page, and inserting the canonical percent-encoded
HTTPS Drive citation immediately after frontmatter. Read- and write-time
containment checks reject symlink escapes, symlinked staging roots, `..`, NUL,
and control characters, and normalized slug or frontmatter `id`/`slug`
collisions are recorded as structured warnings without aborting the run.

Drive Brain promotes only a conservative mapping subset within a 64 KiB
frontmatter prefix and a nesting limit of 32. It supports block and flow
collections, multiline scalars, a leading BOM, CRLF and source fences ending
in `---` or `...`. Staged fences always close with `---`. Ambiguous keys
(including implicit numbers, booleans and merge keys), aliases, invalid
indentation and oversized blocks leave the original Markdown below the
citation. Such notes remain searchable as body text but lose structured
metadata. No YAML package is needed on the executor.

Native digest version 5 restarts an older partial scan once so its cursor
cannot skip stale projections. Google sync checks the saved stage even on
an empty changes feed. Incomplete listings defer import. Once enumeration
finishes, a capped pass removes unsafe bytes before import and retains
page ownership for deletion reconciliation. A subsequent pass with capacity
downloads the file again. Verify with `node --test packages/drive-brain/test/*.test.mjs`
from the repository root.

If a lock disappears while macOS is reading its directory entry, a regular
file with zero links counts as contention. The reader leaves that path alone
and the waiting caller can retry. Symlinks and multiply linked locks still fail
the containment check.

Files exceeding `maxFileBytes` (default 2 MiB) are skipped and counted
(`metrics.skippedOversize`) instead of aborting the batch. Scanning and staging
use streaming bounded batches (`maxFiles`, `maxTotalBytes`, `maxFileBytes`,
`batchSize`, `maxElapsedMs`) imported via ephemeral batch directories and an
incremental SHA-256 manifest digest without buffering the whole corpus in
memory. Any partial, cap-truncated, missing non-optional root, or unreadable
directory scan sets `complete: false`, never prunes staged files or marks
unvisited manifest entries as `retained`, and never advances the completed
receipt digest so the next poll immediately resumes. Each run writes a
deterministic `reconciliation-manifest.json` mapping legacy `sha256(sourcePath)`
slugs to real staged paths/slugs while preserving policy **1C** retained pages
whose source files were later removed. Archive notes (`Archive/` or `9. Archive/`)
are marked historical. No embedding/model provider is configured: retrieval is
keyword-based. No claim of cross-language semantic answers.

In **Postgres 17 mode** (`databaseUrlFile` in the `0600` credential plane or `GBRAIN_DATABASE_URL`
at runtime), `gbrain serve --http` stays running continuously while the 60s Drive digest watcher
runs `gbrain import --source drive-brain --no-embed --json` concurrently with zero stop/restart
downtime. In legacy PGLite fixture mode (no database URL), the runner serializes native import
into `--source drive-brain` and native `serve --http` around changed digests to avoid
`pglite_busy`. An optional loopback `healthPort` exposes `GET /healthz` (`200` only when GBrain's
native DB-aware `/health` returns `200` and `index-status.json` matches the current
`(storageMode, datastoreId, source)`, `503` otherwise), and failures emit secret-free structured
JSON error codes to stderr. An initial failed import refuses service; subsequent failures retain
the old index and its old timestamp. `index-status.json` advances only after a successful native
import, separately from Drive replication health.

For a disposable listener, set `healthPort` to zero. The optional
`onHealthListening` callback receives the bound loopback address and port.
Tests can then query the live socket without guessing which port is free.
The test child ends each event with a newline. While the child is writing,
polls ignore an unfinished line and reject malformed complete records.
The stalled-source test also rejects a truncated final line after shutdown.
Keep checking `/healthz` for readiness after the listener starts.

Owner policy **1C** deliberately retains deleted notes. Removing a projection
file does not purge its GBrain page. This also means renames or exclusions added
after ingestion may leave old pages. Do not claim withdrawal/revocation support;
stop the endpoint immediately when account authority is withdrawn. Individual
file ACLs and companies are outside this personal-account slice. Do not deploy
this service for a company or partially shared personal folder.

**Scheduled recall (2026-12-09, `REQ-GBRAIN-CRON-WORK-MAGIC-01`).** The owner's routines may
call the read client's three verbs (`search`, `query`, `get_page`) on the same `drive-brain` +
`default` grant. The scheduler admits this per run only on the owner's subscription or Work
route, with one verified owner-private or local delivery target, and only once generated Work
notes carry a settled clean-repair record (`client/cron/scheduler.py`
`_cron_brain_recall_allowed`); note writes and the Google brain stay interactive-only. Drive Brain
itself is the authority on what the index holds (below). No grant or source changed.

**Projector notes (`Brain/Work projects/`).** Provenance is positive: a file is projector-owned
only when its first line is the managed marker written by
`client/packages/cloud-computer/work_project_logs.py` (`<!-- atum-work-project:v…` or
`<!-- atum-work-overview:v…`); the manifest records `projectorOwned`. Projector-owned pages follow
deletion parity through the same ownership-checked `delete_page` path as `deleteMissing` sources
(failed deletes stay `delete_pending`). An entry recorded before provenance was tracked is deleted
only if its indexed page carries the marker; otherwise it is owner writing and keeps policy 1C, as
does every unmarked file (including an owner's own `Overview.md`). A projector-owned file that
still carries a Google Workspace pointer (checked after percent-decoding, NFKC and IDNA dot/label
normalisation) is never indexed; its existing page is deleted.

Deletion uses the indexed page's own provenance only (its recorded `projectorOwned`, or for a
pre-provenance entry the marker in its indexed text); an incoming file never vouches for the page it
would replace.

After each complete cycle a native source records `work-projects-confirmation.json`
(`confirmed`, `pendingDeletions`, the observed `.atum-work-repair.json` stamp or `absent`, and
`readySince`). Confirmation needs a complete cycle with zero projector pages awaiting deletion; a
fresh or upgraded service (no record, or a record from an older `WORK_PROJECTS_GUARD`) has
`changed()` schedule that cycle even with no file change. The first confirmation under the current
guard is latched in `readySince`. Native receipts carry `workProjectsGuard`; until a source is
latched, a partial receipt is resumed only if it was written under the current guard, so a
pre-guard cursor and its visited paths are discarded and the cycle starts over. PGLite waits for
every native source to latch. Postgres waits up to `workProjectsStartupWaitMs` (default 60 s),
then serves through the MCP gate while pending imports continue. Until confirmation, search,
exact search, query, page listing and page reads release only source-tagged rows outside the
pending set. Opaque reads return `work_projects_unconfirmed`. The gate stops screening Work
notes after recovery. Normal startup keeps the existing listener and Matrix 0259 policy.
On `/healthz`, `ready` tracks the listener. A pending primary keeps `ok` false (503), while
a confirmed healthy primary can serve with `workProjectsDegraded` and
`workProjectsPendingSources` identifying slower sources. All other native paths keep policy 1C.

Run with root-owned per-account JSON:

```json
{
  "root": "/var/lib/atum/brain/ACCOUNT",
  "brain": "/srv/atum/ACCOUNT/drive/Brain",
  "driveBase": "https://drive.example/remote.php/dav/spaces/SPACE-ID",
  "binary": "/opt/atum/bin/gbrain",
  "port": 3131,
  "publicUrl": "https://brain-account.example",
  "bootstrapTokenFile": "/etc/atum/brain/ACCOUNT.bootstrap"
}
```

`node packages/drive-brain/src/cli.mjs /etc/atum/brain/ACCOUNT.json`

The cloud-computer repo contains the systemd template. Assign a distinct service
UID to each account; provision exactly one root and listener port per account.
Use filesystem ACLs to grant that UID read access only to its account's Brain.
Keep the index outside agent `/computer` mounts, Drive, and all sync roots.
The deployment authority owns mapping account → UID/root/port/space/hostname.
A reused root is serialized by the existing ownership lock. There is no global
account registry or automated endpoint allocator in this package.

Terminate HTTPS in the existing reverse proxy to the native loopback listener;
proxy `/mcp` and OAuth routes with streaming and correct forwarded headers.
Restrict native `/admin` routes to the owner/operator, never public agents.
Dynamic client registration is disabled. Only native admin registration is enabled.
Use native admin registration with `source: 'drive-brain'`, `federatedRead: ['drive-brain', 'default']`,
`scope: 'read'`, `read_shared: false`, `surface: 'full'`, `allowedOperations: ['search', 'query', 'get_page']`,
`grantTypes: ['client_credentials']`, and `tokenEndpointAuthMethod: 'client_secret_post'` for agent
clients (exposed in Hermes as the canonical `gbrain` MCP server). Never distribute the bootstrap token. OAuth is enforced by GBrain;
Hermes client-side tool filtering is only curation, not the permission boundary.
For S2, rotate short-lived access tokens through its existing credential channel
before expiry. This package does not implement the host credential renewal job.
Macs use Hermes's native OAuth login and local protected token store.

Proof (no paid APIs, cloud services, Docker or user data):

```
node packages/local-brain/scripts/fetch-gbrain.mjs
LOCAL_BRAIN_REQUIRE_BINARY=1 node --test packages/drive-brain/test/*.test.mjs
npm --prefix packages/local-brain run test:unit
```

The disposable proof covers non-Git import, native MCP search/page reads with
original citations, update and re-import, intentional retained deletion,
owner-lock refusal, native HTTP/OAuth authentication and write denial. The answer
is retrieved evidence; no generative model is called or claimed tested.


## Multi-source provenance isolation, deletion parity, and qualification (G2-A)

`DriveBrain` and `cli.mjs` preserve full backwards compatibility with legacy single-source
configurations (`brain` or `roots` -> `drive-brain`, `<root>/import`, `<root>/index-status.json`,
`<root>/reconciliation-manifest.json`), and additionally support multi-source configurations via
`sources: [{ id, roots, provenanceClass: 'native' | 'google', cadenceMs?, deleteMissing? }]` in
the service JSON config or via `--sources-file <path>` / `--source-json <json>` CLI flags:

- **Per-source state & cadence:** Each source in multi-source mode owns an isolated private directory
  under `<root>/sources/<id>/` (`import/`, `index-status.json`, `reconciliation-manifest.json`),
  its own stat cache, and its own `cadenceMs` schedule in `runDriveBrainService` so secondary
  sources (such as `gdrive`) never clobber or stall `drive-brain`.
- **Fail-closed provenance boundary:** Any configuration where a `google`-class source shares a
  `source_id` with a `native`-class source, targets reserved `'default'`, or has any root/stage
  overlapping (equal, parent, child, sibling under native Drive, or symlinked to) a `native`-class
  root/stage is rejected with `provenance_boundary_violation`. Zero Google bytes are ever written
  under native Drive.
- **Deletion parity (`deleteMissing: true`):** Upstream-following sources (`deleteMissing: true`,
  e.g. `gdrive`) delete corresponding GBrain pages on complete sync passes when staged files
  disappear, retrying fail-closed (`delete_pending`) on transient delete errors and never deleting
  on partial/cap-truncated scans. Native `drive-brain` keeps Policy **1C** (`deleteMissing: false`).
- **Cold-pointer / catalogue pages:** For `google`-class sources, oversize (`> maxFileBytes`) and
  non-extractable binary files (or metadata-only `google-catalogue.json` sidecar entries such as
  500 MB videos) are projected into lightweight Markdown `_google-catalogue.md` pages (split at
  500 rows per folder) carrying `Provenance: google-derived.v1` and canonical Google deep links
  (`https://drive.google.com/file/d/<id>/view`), copying zero binary bytes.
- **Astra P0 Amendment #3 Qualification (S2 Linux `v0.60.843.0` + PG17):**

```sh
GBRAIN_QUAL_REQUIRE=1 \
GBRAIN_QUAL_BINARY=/opt/atum/bin/gbrain \
GBRAIN_QUAL_DATABASE_URL="postgresql://..." \
node --test packages/drive-brain/test/cross-source-isolation.test.mjs
```

## Concurrent Google Drive sync (`gdrive.lock` + systemd units)

In **Postgres 17 mode**, `cli.mjs gdrive-sync <config>` and `cli.mjs gdrive-purge <config>` run
concurrently alongside a live `atum-drive-brain@` service without contending on `owner.lock`:

- **Crash-released OS `flock` (`O_NOFOLLOW`):** `DriveBrain.open({ lockRole: 'gdrive' })` acquires an
  OS kernel `flock(2)` on `<root>/gdrive.lock` (refusing symlinks and non-regular files fail-closed;
  lock files are never unlinked/renamed on release, eliminating stale-lock rename displacement and
  releasing automatically on `SIGKILL`). Overlapping `gdrive-sync` / `gdrive-purge` invocations fail
  closed with `gdrive_lock_held`, and `lockRole: 'gdrive'` refuses owner-only operations (`start()`,
  `index()`, `purge()`, native/matrix mutations) with `brain_owner_required`.
- **Reserved native source IDs:** Google-class configuration, indexing, and purge always reject
  reserved native source IDs (`default`, `drive-brain`, `drive`, `notes`, `matrix`) fail-closed with
  `provenance_boundary_violation`, even on a fresh root.
- **Single-writer PGLite safety:** In legacy PGLite mode, `open({ lockRole: 'gdrive' })` still acquires
  both `gdrive.lock` and `owner.lock` (releasing `gdrive.lock` on failure), refusing concurrent PGLite
  writers with `owner_lock_held`.
- **Disconnect & purge fail-closed guarantees:** `gdrive-sync` checks broker authorization (and purges
  disconnected/opted-out or superseded revisions) *before* the 1 GiB / 10% disk-space preflight so low
  disk never blocks revoking and deleting Google data. Manual `cli.mjs gdrive-purge` purges local/PG17
  Google state without reading or requiring deleted broker credential files. Any `purgeFailed: true`
  outcome logs structured JSON and exits non-zero so systemd marks the run failed.
- **Zero shared-file races & externally managed primary/secondary sources:** Cross-process updates to
  `source-provenance.json` and PG17 provisioning use OS `flock` (`source-provenance.lock`,
  `provision.lock`) + atomic durable renames; `lockRole: 'gdrive'` skips redundant re-init when
  `provisioned.json` already matches the pinned tag; and `runDriveBrainService` never polls a
  `config.gdrive`-backed Google source (including when it is the primary source), reading committed
  `gdrive-checkpoint.json` status (`complete`/`partial`/`denied`) for `/healthz` while keeping `/healthz`
  at `200` across clean purges.
- **Systemd units & provisioning contract:** `deploy/drive-brain/atum-gdrive-index@.service` and
  `deploy/drive-brain/atum-gdrive-index@.timer` run hourly `cli.mjs gdrive-sync /etc/atum/brain/%i.json`
  (`OnBootSec=5m`, `OnUnitActiveSec=1h`, `RandomizedDelaySec=5m`, `TimeoutStartSec=50m`, no
  `Persistent=true`) with `AssertPathExists=/etc/systemd/system/atum-gdrive-index@%i.service.d/10-owner.conf`,
  `NoNewPrivileges=true`, `ProtectSystem=strict`, `ProtectHome=true`, `PrivateTmp=true`,
  `ReadOnlyPaths=/etc/atum/brain`, `ReadWritePaths=/var/lib/atum/brain/%i` (zero write access to
  `/srv/atum`), and outbound HTTPS allowed for the Shell broker and Google Drive v3 API. Before
  enabling the timer, provision and validate the drop-in and config with:

```sh
node deploy/drive-brain/provision-gdrive-index.mjs --owner <OWNER_UUID> --write-dropin
node deploy/drive-brain/provision-gdrive-index.mjs --owner <OWNER_UUID> --check
```

- **S10 account erasure:** `scripts/account-deletion/brain.mjs` fences
  `atum-gdrive-index@<owner>.timer` and `atum-gdrive-index@<owner>.service` alongside
  `atum-drive-brain@` and `atum-drive-sync@`, and refuses file removal / `DROP DATABASE` while
  `gdrive.lock` or `owner.lock` is actively held.

## Operator purge and registration refusal

Owner policy 1C remains retain-on-deletion. An operator may explicitly purge a
source by its exact original path (`Brain/...` or any configured root path,
`.md`, `.mdx`, or `.txt`), after removing/excluding that source from Drive so
the next import cannot restore it. Stop the account's systemd service first in
PGLite mode; the native owner lock enforces this:

```sh
node packages/drive-brain/src/purge.mjs /etc/atum/brain/ACCOUNT.json 'Brain/2. Projects/obsolete.md'
```

This resolves both the real slug (plus any manifest-recorded slug) and the legacy
`sha256(source)` fallback, calls GBrain `delete_page` with force, removes any
private staged copy, updates `reconciliation-manifest.json`, and leaves Drive
files unchanged. Restart the service and prove a search/get_page no longer
returns the content. Purge is an explicit operator action, never an automatic
change to policy 1C.

Before live activation, test through the public proxy with no cookie or bearer:
POST `/register` with a client_credentials registration must return 4xx. No
credentials may be issued. Then POST `/token` with client_credentials and
invented credentials must return 4xx; POST `/mcp` with a search and no bearer
must return 401. If registration unexpectedly succeeds, attempt `/token` with
those credentials and `/mcp` search, record the failure, stop the endpoint and
revoke that test client through the native admin. Never accept a successful
anonymous registration/token/search chain. Repeat this after proxy changes.
