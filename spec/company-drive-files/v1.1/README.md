# `atum.company-drive-files/1.1`: Team Space Drive attachments

Status: frozen provider/consumer contract for Team Space T2b. It leaves
`atum.company-drive-files/1` unchanged at pin
`ded4c4041c14a7b148eb9c642972b59968ecfdcbecded53521c2f5bf9df04756`, then
adds the deployment-owned HTTPS Drive origin required by native upload and
download grant responses. It adds no SQL,
route implementation, OpenCloud Space, migration apply, deployment, feature
activation, search, knowledge ingestion or Company AI capability.

The bytes belong to an organization-owned OpenCloud project Space managed by
the existing Atum Drive provisioner and ingress. They never enter a plain
Matrix media store, a personal Drive root or a second object-storage product.
Matrix remains the transcript and carries only the strict
`io.atum.company_file` reference. The marker is not a bearer grant.

Platform company/channel membership is authority. A room ID, Matrix history,
project association, cached roster, file ID, reference block or OpenCloud
membership alone grants nothing. The platform derives the human actor from the
current MAS credential, rechecks active company membership, the company-wide
channel and its immutable ready room binding, then issues one short-lived exact
ingress token. The renderer never receives that token, an upload/download URL,
an OpenCloud resource, a credential or a native path.

The first version supports one file per message, immutable revision 1 and the
existing 20 MiB Matrix file ceiling. Uploading changed bytes creates a new file
identity; an old message never begins serving newer bytes. Names are bounded
Unicode display metadata. Content type, size, SHA-256, Space resource and ETag
are observed and checked by trusted services rather than accepted from Matrix.

Upload is `reserve -> write/unknown -> ready -> publish`. The client request
UUID and `atum-cf-<uuid>` Matrix transaction ID are stable through retries. A
lost provider reply is reconciled by deterministic company Space alias and the
exact immutable file path/stat/hash. It is never retried as a blind second
create/write. Matrix publication and PostgreSQL cannot be atomic: a ready but
unpublished file is recoverable and may later be garbage-collected, while an
acknowledged Matrix event is bound idempotently to the exact current room.

Download is grant then native stream. The platform and Drive ingress both
recheck live membership before OpenCloud I/O. Responses are no-store and never
redirect to a signed URL. Removing a member therefore denies the next byte
fetch immediately after SQL authority changes, while room/Space reconciliation
continues visibly. Previously readable Matrix reference events remain under the
channel's disclosed shared-history rule; already delivered bytes and screenshots
cannot be recalled. Fresh readmission to a company-wide channel may make those
old references usable again only after current checks pass.

`m.file` fallback fields are name and size only. A protected event containing
`url` or encrypted `file` is invalid. A thread attachment carries the same
reference and T2a's flat standard `m.thread` relation to the root; nested roots
remain invalid at the SDK trust boundary.

The company Space is service-owned, fixed-quota and independent of any founder
account. T2b does not advertise direct Space browsing or thumbnails. Restricted
channels, project-specific Spaces, editable shared Drive trees, search,
previews, Google connectors and AI file use require later versioned contracts.

Rollback disables the routes, worker intake and client affordance first. It
retains Space/file bindings, uncertain effects, publication receipts and Matrix
references for forward reconciliation. Source merge alone authorizes no
production action.
