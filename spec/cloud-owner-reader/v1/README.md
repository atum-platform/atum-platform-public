# Owner reader authorization extension

Additive `atum.cloud-owner-reader/1` contract. Frozen cloud-execution and awareness
v1 request/response bytes are unchanged. The existing owner-reader session and
enrollment disclosure remain prerequisites; this read grants no new credential.

`GET /api/matrix/v1/cloud/controller/executors/{executorId}/reader` takes the
existing raw controller bearer and controller UUID, no body/query/browser
authority. Provider composition checks the live MAS human participant and the
current controller credential, exact enrollment kind/owner/device, consent,
session expiry and effective cloud access in the current transaction. Success
returns exactly:

```json
{"executorId":"<uuid>","deviceId":"ATUM_COMPANION_<uuid>","readAllowed":true,"validUntil":<epoch_ms>}
```

`validUntil` is at most five seconds after the provider's current time and never
later than the session/access expiry. An active reader returns
`readAllowed:true`. Trust only adds keys for encrypted rooms: it is not a read
gate (0.20, migration `0212`). The reader's first session makes it active;
provisioning and awaiting-trust (a reader that reported `recovery_needed`)
return false while the enrollment/access/session are otherwise current. An
untrusted reader reads unencrypted rooms; encrypted rooms stay unreadable to it
until real cross-signing and a readable key backup are reported. Revoked,
suspended, expired or unavailable authority refuses with the existing closed
cloud error response. A false result never admits ingestion.

The child stops reads and managed dispatch at this deadline. No successful
refresh means offline/device_offline with durable source receipts retained.
This read is not session rotation and consumes no new MAS session or rotation
bound. It does not authorize room sends, leases, invocations, tasks or models.
