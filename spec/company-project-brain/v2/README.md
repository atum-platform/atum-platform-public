# `atum.company-project-brain/2`: hosted project source reader

Status: frozen T3b2 provider/consumer contract. Version 1 remains byte-stable
and continues to own source enrollment and withdrawal. Version 2 adds a
separately custodied, power-0 reader for one `(company, project)` source set,
truthful receipt-bound coverage, and the room-manager membership seam needed to
invite or remove that reader without giving the manager timeline access.

The reader role is `shared_project_source_reader` with capability profile
`team_space_project_sources_only`. It has its own executor, lease, session,
custody, device store and assignment epoch. It never receives the shared
channel manager token/store, and neither identity is exposed to a renderer or
task sandbox. The manager remains power 100 and room-policy-only; the reader is
power 0 and cannot create rooms, invite, ban, redact, send, spend, call a model
or run tools.

The human reader-status route derives the actor from the current MAS bearer and
rechecks current company and project membership. `live` requires a receipt for
every active v1 source at the exact current authority generation, source
generation and reader assignment epoch. Drift is `pending`; operated failures
are `paused` or `attention`; an outage is never disguised as empty.

Controller work is service-only, no-store, deterministic, cursor-paginated and
bounded to 100 project readers. One work item contains at most one active
channel source and one active immutable company-file revision. A ready room is
returned only while the existing channel-room projection is ready and the
reader membership acknowledgement matches current generations.

Receipt commits recheck authority after source I/O. Channel receipts carry only
room/event cursor and policy witness; file receipts carry the exact immutable
v1 file reference. SQL stores no message body and no protected file bytes.
Source withdrawal, file unpublication, room drift, project removal and company
offboarding prevent another current receipt and invalidate coverage before the
next status read.

File observation uses one short-lived exact grant issued only to a held,
trusted reader at the current authority/source/assignment generations. The
existing Drive ingress rechecks that same reader term and source immediately
before the byte read. The controller verifies bounded bytes against the returned
immutable ref; work metadata alone cannot authorize a live file receipt.

Reader membership is a separate manager operation. Every ordinary human roster
reconcile must include the current desired reader users so it cannot ban a live
reader accidentally. Reader membership changes have their own bounded work
page and acknowledgement. They do not widen the frozen v1 room-manager success
documents.

Routes:

- `GET /api/matrix/v1/companies/{companyId}/projects/{projectId}/reader`
- `GET /api/matrix/v1/cloud/controller/company-project-readers/work`
- `POST /api/matrix/v1/cloud/controller/company-project-readers/{executorId}/lease`
- `POST /api/matrix/v1/cloud/controller/company-project-readers/{executorId}/session`
- `POST /api/matrix/v1/cloud/controller/company-project-readers/{executorId}/custody`
- `POST /api/matrix/v1/cloud/controller/company-project-readers/{executorId}/receipt`
- `POST /api/matrix/v1/cloud/controller/company-project-readers/{executorId}/file-grant`
- `GET /api/matrix/v1/cloud/controller/company-project-readers/membership-work`
- `GET /api/matrix/v1/cloud/controller/company-project-readers/channel-members`
- `POST /api/matrix/v1/cloud/controller/company-project-readers/membership`

A source merge applies no migration, provisions no Matrix account, deploys no
controller, enables no flag and authorizes no model/provider spend. Rollback
disables the routes and controller first and releases the reader lease. SQL may
be removed only before any assignment, custody, membership acknowledgement or
receipt exists; otherwise recovery is forward reconciliation.
