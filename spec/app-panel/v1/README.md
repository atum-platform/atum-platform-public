# App panel v1

`atum.app-panel/1` is an optional sibling `app_panel` in desktop manifest and Matrix workspace manifest responses. The client must send `Atum-App-Panel-Profile: atum.app-panel/1`. No matching header means no extra RPC or response field. The manifest profile and strict schema stay unchanged. Both routes vary on the negotiation header.

The strict producer accepts 1–12 ordered pages. Each page names a unique manifest route with `menu` placement, a glyph from `glyphs.json`, and an optional strict `{vi,en}` tag. Tags contain 1–10 Unicode scalars and no emoji. Labels come from manifest routes. Optional `default_page` must name one page and differ from the room's `open_route_id`. Chat pages may be declared but the host hides them beside that chat. Omission falls back to manifest menu order and the host's glyph aliases. Badges are deferred.

Service operators validate with `appPanelSchemaForRoutes(routes, openRouteId)` before calling `atum.register_app_panel(app, version, panel)`. Routes live in digest-bound Shell registrations, not database JSON. SQL validates structure, curated glyphs, tags, duplicate IDs, default membership and the registered bot's open route. Shell validates menu membership again against the exact resolved manifest before emission. No invalid declaration is emitted.

Registration requires an approved, conformance-passed, never-activated version. One immutable block per version. An identical retry returns that version ID, including after activation. Changes require a new version. Row access is revoked from client and service roles. The service-only reader joins the active approved version, and Shell rejects any repin race. An absent declaration omits the sibling. RPC errors and version-pin races return unavailable. Malformed declarations, including invalid route membership, are omitted with the payload-free log outcome `app-manifest: app_panel invalid`; the manifest remains available.

Phosphor core 2.1.1 is pinned for glyph conformance, with Light and Fill required for every name. The list unions the current Kit list and the plan's page glyphs. Growing the list requires an additive spec/export change, a new migration redefining the SQL glyph allowlist, and matching Kit update in its owning repository.

Fixtures use `library` and `readings` menu routes plus composer-only `top-up`. Run `vitest run test/app-panel.test.ts` from `packages/protocol`. Native registration/activation tests use `bash scripts/test-app-panel-native.sh` from the root.
