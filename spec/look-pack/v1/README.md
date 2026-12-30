# Atum Look Pack v1

This directory freezes `atum.look-pack/1`. The executable schemas, producer
validator, consumer decoder, SVG allowlist, digest function and contrast math
live in `packages/protocol/src/look-pack.ts` and ship in `@atum/protocol` 0.7.49.

The digest preimage is the published object without `digest`, NFC-normalised,
recursively key-sorted and UTF-8 encoded, with generated variant integrity
fields projected to their declared MIME/width/height/use recipe. Pack identity
therefore binds the sanitised canonical asset SHA-256 and derivative shapes,
not platform-native encoder bytes. Every published variant still records its
exact SHA-256 and byte count, and asset URLs remain content-addressed by that
SHA-256. The pack never carries CSS, JavaScript, HTML, remote fonts or an
arbitrary URL after publication.

`catalog-v2-amendment.md` is the additive amendment for
`atum.app-catalog/2`. It deliberately deprecates the open catalog-v2 branch's
`presentation.background_pattern` field: clients must never implement the
app-named `gravity-well` literal.

`author-pack.mjs` authors Moon's published fixture and WebP variants from the
real, sanitised Moon artwork. Check mode validates the exact recorded variant
bytes instead of re-encoding them with the verifier's platform-native libvips.
Run it with `node --experimental-strip-types spec/look-pack/v1/author-pack.mjs --check`.
`fixtures/svg-unsafe-cases.json` pins the negative active-content and external
reference corpus; the protocol tests also pin a positive local
`clip-path="url(#id)"` reference.

The original Moon SVG is retained only as source provenance. Published Moon
uses `moon-gravity-well-atum.svg`, whose SHA-256 is
`7b6e946ecb9cbbe0dd1fe6ea799150b2394694f608f5350223265509d34c62dc`.

