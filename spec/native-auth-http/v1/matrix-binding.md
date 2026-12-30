# Native Matrix grant binding

`POST /api/matrix/v1/auth/matrix-binding` is a read-only proof for fresh iPhone
SDK sign-in. Enable it with `ATUM_MATRIX_IOS_BINDING_ENABLED=true` on a
configured Matrix domain. It is off by default.

Send an empty body and no query parameters. The two credentials go in these
headers.

```http
Authorization: Bearer <iPhone account access token>
X-Atum-Matrix-Authorization: Bearer <iPhone Matrix access token>
```

The existing confidential reader introspects both tokens with the configured
MAS issuer. The first must be an active access token from the configured iPhone
domain client with exactly `openid`. The second must be an active access token
from the configured static iPhone Matrix client with the same nonempty subject.
If introspection includes an issuer, it must match the configured issuer.

The Matrix grant must have finite integer expiry and not-before times. Expiry
must be in the future and after not-before. Not-before can be up to five seconds
ahead of the server clock. The scope must grant full Matrix client API access
and bind exactly one logical device. MAS can return both stable and MSC2967
aliases for those scopes. They must agree on the device ID. The scope may also
include `openid`. Other scopes cause refusal.

HTTP 200 returns exactly the following fields. Times are Unix seconds. The
scope family is the normalized literal `"matrix"`.

```json
{"issuer":"https://mas.example/","subject":"fixture-person-one","clientId":"fixture-ios-matrix","deviceId":"FIXTUREDEVICE","expiresAt":1900000120,"notBefore":1899999990,"scopeFamily":"matrix"}
```

| HTTP | Exact body | Meaning |
| --- | --- | --- |
| 400 | `{"error":"matrix_400"}` | Unexpected body or query parameters |
| 401 | `{"error":"matrix_401"}` | Missing, invalid or unbound credentials, including issuer, subject, client, time, scopes and device refusals |
| 403 | `{"error":"matrix_403"}` | Origin, cookie or caller-supplied principal header |
| 404 | `{"error":"matrix_404"}` | Binding flag is off (answered only after a well-formed account bearer) |
| 503 | `{"error":"matrix_503"}` | Unavailable MAS or incomplete domain or binding configuration |

**Evaluation order.** Shell checks run in this order, and the first failure
answers: incomplete shared Matrix domain configuration (503); origin, cookie or
caller-supplied principal header (403); missing or malformed account bearer
(401); binding flag off (404); missing iPhone client registration (503); then
introspection and the remaining checks. Authentication deliberately comes before
the flag, as on every Matrix route, so an unauthenticated probe can't learn which
features are on (`middleware.matrix-routes.test.ts` enforces this for the whole
route table). The phone always sends a well-formed account bearer, so a disabled
pilot reaches it as 404. A 401 means the account credential was refused. A 503
is an outage or misconfiguration, never a disabled pilot.

Shell responses use `Content-Type: application/json`, `Cache-Control: no-store`,
`X-Content-Type-Options: nosniff` and `Referrer-Policy: no-referrer`.

The proof is an issuer/subject/device binding for the presented access token.
The phone compares the proven device to the SDK attempt and the server-returned
device from Matrix `whoami` with that same token, and checks the Matrix user ID
against the SDK session. The phone stages the issued pair in protected pending
custody before using the token for proof. MAS introspection can mark the token
used. The Atum account continues through its own domain grant and `/me`.

[matrix-binding-responses.json](matrix-binding-responses.json) contains the
synthetic HTTP fixtures. The Shell route test compares exact response bytes and
headers while running the real confidential reader against an in-process MAS
double.
