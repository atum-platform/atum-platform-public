# Local executor preference extension

Candidate additive contract for frozen `atum.cloud-execution/1` §5. The frozen
cloud-execution, cloud-first-use and Drive identity packs are unchanged.

`GET /api/matrix/v1/local-hermes/capabilities` uses the same exact native MAS
bearer as local enrollment. Empty body and no query. It returns exactly:

```json
{"protocol":2,"hostDevice":true}
```

The response means the installed provider accepts the existing v1 optional
`hostDevice` field at local enrollment. It grants no answering or agent
authority. It exposes no policy, executor, lease or credential. The provider
checks the current human principal and its installed migration before replying.
No browser, proxy or controller path gains this capability endpoint.

Native main probes before selecting its enrollment body. A missing/unavailable
read falls back to the existing local enrollment body. A supported response
allows native main to send its own canonical human Matrix device ID, retained
with that executor's durable creation intent and repeated unchanged on rotation.
An unknown POST outcome never retries with a changed body or new executor UUID.
The renderer cannot supply a host device. The field never appears on app proxies
or DELETE. Provider rotation ignores changed/absent hostDevice and preserves
creation binding, as frozen v1 requires. Printable ASCII validation is exactly
`^[!-~]{1,255}$`; it ranks only that owner's own executors and authorizes nothing.

Arbitration uses the existing protocol-2 local and protocol-3 cloud wire shapes.
The provider policy starts disabled. An accepted local lease attempt is the only
source of its recent-attempt timestamp; a heartbeat never makes a local executor
preferred. One agent lock serializes selection, claims and holder changes.
The cloud's verified owner-event claim records the surface fact even when it
returns the frozen `403 not_preferred` error; that denial must commit its ranking
fact without creating an invocation, grant or funding reservation. The HTTP
composition translates the provider's private typed denial after its transaction.
Existing healthy protocol-2 holders retain their lease. A healthy running cloud
task retains its term; yield prohibits new work and releases at the idle boundary.

The stored generation selection reason describes the last term change. A renewal
response describes the current read and may return `holder_retained` without
rewriting that stored reason. Policy changes require a coordinated rollout
window; do not toggle selection under load.

No identity reset, occurrence operation, owner-reader authority or production
activation is added by this extension.
