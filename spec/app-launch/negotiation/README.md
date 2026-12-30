# App launch presentation negotiation (2026-11-05)

The native header negotiation pattern used by `Atum-Company-Wire` and
`Atum-Look-Pack` applies to launch presentation with a separate capability:

`Atum-App-Launch-Profile: atum.app-launch/2`

Only that exact value opts in. Missing, unknown, comma-separated or v1 values
receive the legacy `atum.remote-app-manifest/1` body: launch is exactly
`{profile:"atum.app-launch/1",path:<approved active endpoint path>}` (two keys),
and the top-level `embed` member is absent. A capable reader receives the
active declaration's actual profile and optional top-level embed. A v1
endpoint stays v1 even when the client supports v2. No default flips with
app activation or desktop version strings. Responses remain no-store and
manifest responses vary on `Atum-App-Launch-Profile`.

Desktop #829 must send this header from trusted main on GET
`/api/matrix/v1/apps/:slug/manifest` (also supported on the legacy authenticated
`/api/desktop/v1/apps/:slug/manifest`). Send it on POST
`/api/matrix/v1/apps/:slug/launch` too for consistent projection. The catalogue
has no launch declaration and needs no new field/header. Keep the existing
version-pinned launch request body and opaque launch URL handling.

This negotiates **client presentation**, not the server-to-app signed envelope.
The desktop never verifies or redeems that envelope. Every client launches
through the exact active version's approved path, which may change from
`/atum/launch` to `/atum/launch/panel` on promotion. All receive an opaque code;
Moon's server redeems/verifies the v2 wire using Bot API credentials and the
same linked chat identity. Never select an old historical endpoint or mint a
legacy/shadow identity based on this untrusted capability header. Session,
route, audience, active-version and binding authorization are unchanged.
Byte identity means identical projection for identical version/path and other
inputs; it does not promise an old path or version ID after repinning.

`fixtures.json` pins exact opt-in and fallback cases. Protocol tests validate
both shapes; Shell route tests compare complete serialized legacy response
bytes before/after v2 metadata and exercise opaque launch for both readers.
The frozen v1/v2 signed-envelope packs remain unchanged.
