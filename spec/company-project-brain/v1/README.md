# `atum.company-project-brain/1`: Team Space project sources

Status: frozen T3b1 provider/consumer contract for project source enrollment.
It adds no reader, index, model call, generated brief, controller deployment,
hosted migration apply, feature activation or production state.

The platform owns the source set for one company project. Current platform
company membership and current `company_project_members` membership are the
only read authority. An active company admin who is also a project member may
include one linked ready company-wide channel and one published immutable
company Drive file. A project ID, channel link, room ID, file reference, source
ID or cached response grants nothing by itself.

The native route derives the human actor from the MAS bearer. A client cannot
name an actor, authority generation, source generation result, coverage state,
room, event, file metadata, reader, model, payer or credential. Mutations carry
one UUID request ID and the source generation the caller actually read. The
platform serializes per project, rejects a stale generation and gives an exact
request UUID one effect. A retry of the same request returns the current
authorized source document; it never replays a stale eligibility snapshot.

Withdrawal is append-only. It advances the project source generation, marks
the selected source withdrawn and preserves its identity, author and times. A
withdrawn identity cannot be re-included under v1, including after restore.
Another eligible source of the same kind may be selected after withdrawal.
There is at most one active channel source and one active company-file source.

Eligible channel rows are limited to active logical channels linked to the
project whose current room projection is ready. Eligible file rows are limited
to published immutable revision-1 company files in such channels. Matrix file
metadata is never file authority. The response is bounded to the existing 100
channel/project ceiling and 100 retained source tombstones; overflow refuses
instead of truncating.

T3b1 coverage is honest but deliberately small: `empty` when there is no active
source and `pending` after enrollment. A later additive contract must bind the
hosted reader receipt before it may report live coverage or publish a brief.
This pack creates no second transcript or file store and exposes no protected
message or file contents.

The routes are native-only and no-store:

- `GET /api/matrix/v1/companies/{companyId}/projects/{projectId}/sources`
- `POST /api/matrix/v1/companies/{companyId}/projects/{projectId}/sources`

Rollback disables the native flag and consumer first. SQL rollback is allowed
only while no source, withdrawal or accepted request exists. Source merge alone
authorizes no hosted apply, deployment, provider work or Company AI runtime.
