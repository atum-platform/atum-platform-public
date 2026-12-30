# Cloud task files / 1 — source checkpoint

This additive contract extends cloud-execution/1 without changing that frozen
pack. It is not activated in production. It carries no browser cookie, human MAS
bearer, private storage credential, ticket URL or filesystem path.

`POST /api/matrix/v1/cloud/file-grants` uses the native owner's freshly resolved
principal. Its exact body is `{requestId, agentPrincipal, roomId, eventId, mode,
resource, size, etag}` for read/replace, and `{requestId, agentPrincipal, roomId,
eventId, mode: "create", resource, size, leafName}` for create. UUIDs are canonical
lowercase. Resource is exactly `{storage, space, opaque}`, each a printable
nonempty string up to 255 characters; storage/space exclude `$`. IDs are opaque,
not path prefixes. Room/event are printable `!`/`$` identifiers up to 255 bytes.
ETags are printable strings up to 512 characters. Leaf names contain no slash,
backslash or control characters, exclude `.`/`..`, and have at most 128 Unicode
code points. Size is an integer from zero to 5 MiB. A read pins its exact length;
a write pins its maximum length. The response is `{grantId, mode, expiresAt}`,
where expiresAt is epoch milliseconds. Grants expire after fifteen minutes;
one owner/agent/room/event may receive at most four. A requestId is idempotent
only for identical owner-selected metadata.

`POST /api/matrix/v1/cloud/controller/executors/{executorId}/files` uses the
existing authenticated controller tuple. Bodies contain no executor identity;
the path supplies it. Every body has `operation`, `grantId`, `invocationId`.
Read has only those three fields. The dependent `list` operation instead has
exactly `{operation: "list", invocationId}`. It returns `{state: "active",
invocationId, grants}` for a live funded turn; grants contains at most four
owner-selected `{grantId, mode, size, label, expiresAt}` records. It performs no
resource discovery, accepts no selection from the controller, and binds matching
unbound grants to that invocation. A revoked term returns state revoked.
Admit adds `artifactId`, `sha256`, `size`.
Check adds `artifactId`, `admissionId`. Finish adds `artifactId`, `admissionId`,
`state`; only state `committed` adds `receipt`. SHA-256 is lowercase hex.
Receipt is exactly `{resource, etag, sha256, size}`. Finish states are committed,
conflict or unknown. The controller generates and durably records artifactId
and staged bytes before admission; DA generates admissionId. Each write grant
can be admitted only once. Lost admission responses never authorize a retry.

An active operation returns current private-service authorization derived from
0160's sole mapping and 0159's dispatched turn/model grant. It pins owner,
agent, executor, invocation, lease, consent, funding, room/event, current
controller credential and selected personal space. Create has explicit null
base ETag; replace has a selected resource/base ETag. The private storage service
rechecks authority before each authentication, CS3 or data transfer step and
checks current resource/version/length. It performs one conditional write and
reads back the exact resulting version to hash the transferred bytes.

Revoked access returns `{state: "revoked"}` without authorizing storage. A
revoked admitted effect is durably unknown. Terminal finish returns the stored
artifact state and receipt; it cannot reclassify unknown based on matching bytes.
An uncertain upload/finish response is never automatically repeated. The sandbox
receives bytes only; trusted code retains credentials and the operation journal.
HTTP responses use no-store. Validation/authentication failures use the existing
Matrix/cloud error boundary and never include provider text or credentials.

Read responses include null artifactId/admissionId; they admit no write effect.
Create lineage relies on the trusted private service proving the selected parent
and leaf resolve to the receipt's child ID. DA checks admitted bytes and owner
space, but cannot independently prove that derivation from the receipt tuple.
A privileged SQL caller can fabricate provenance; the controller/private service
is part of this trust boundary. Matching leaf metadata alone would not fix it.

The first verified source seam is SQL authority → private HTTP/2 CS3 → data HTTP
bytes → SQL effect evidence. The dependent source consumer adds Drive-host
`GET /atum/task-files/executors/{executor}/grants/{grant}/invocations/{invocation}/read`
and `PUT` on the same prefix ending `artifacts/{artifact}`. PUT carries bounded
octet-stream bytes; GET returns bytes plus a base64url JSON `X-Atum-File-Receipt`.
Both forward the existing controller credential to DA before every private step;
no CS3 credential or ticket crosses the endpoint. Writes return artifact ID,
committed/conflict/unknown and, only for committed, the exact receipt.

Controller source materializes inputs via a fixed sandbox stdin helper and seals
staged output bytes/artifact IDs before a single broker call. Attempting records
never reissue on restart. Receipts join the sealed turn result and bytes remain
until encrypted reply acknowledgement. The consumer requires explicit host
configuration; absence keeps the previous file-free path. Canonical owner
selection, installed acceptance and live image/realm verification remain open.
This source checkpoint does not claim that a user can run a file task yet.
