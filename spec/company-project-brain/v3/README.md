# `atum.company-project-brain/3`: deterministic cited brief

Status: frozen T3b3 platform/provider contract. Versions 1 and 2 remain
byte-stable. Version 3 adds a bounded no-model brief commit from the existing
held project reader, a current human brief read and append-only corrections.

The project-reader child is the producer. It resolves selected-channel edits
and redactions inside its sealed store and may inspect one exact rev-1 company
file through the existing reader grant. Only bounded extractive excerpts and
exact citations cross the child/controller boundary. Raw message bodies, file
bytes, tokens, room IDs, cursors and policy witnesses never reach a native
client. PostgreSQL stores derived items and lineage, not another transcript or
file copy.

The controller reuses the v2 reader work item and its lease/session/custody.
There is no second work queue. A brief commit is accepted only at the exact
current company/project/source/assignment generations and exact current v2
channel/file observations. Same current base bytes replay one version; changed
current evidence creates one new immutable base version.

Human reads derive the actor from the MAS bearer and require current active
company and project membership. Only a current live version contains prose.
Drift or a gap returns a marker without stale excerpts. Any current project
member may append a bounded correction to one current item. The correction
creates one new immutable version and never changes Matrix, Drive, an older
brief, a model, a tool or a wallet.

Correction request replay is mutation-idempotent, not a stale response cache.
The same actor/request/body never appends twice and returns that actor's current
authorized brief document. A later replay therefore cannot resurrect prose
that current authority or source watermarks now withhold.

Routes:

- `GET /api/matrix/v1/companies/{companyId}/projects/{projectId}/brief`
- `POST /api/matrix/v1/companies/{companyId}/projects/{projectId}/brief/corrections`
- `POST /api/matrix/v1/cloud/controller/company-project-readers/{executorId}/brief`

A source merge applies no migration, deploys no controller/client, enables no
gate, reads no production source, calls no model and authorizes no spend.
