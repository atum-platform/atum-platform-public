# Gateway effort caps

`atum-models.yaml` advertises only the ordinary efforts supported by the frozen
`model-choice/1` vocabulary. The gateway accepts `reasoning_effort` or the
`effort` member of `reasoning`; the explicit scalar takes precedence. An omitted
effort uses the alias's default. An explicit invalid/unsupported level, including
scalar null or `reasoning: {effort: null}`, returns 400 with `atum_invalid_effort` and the advertised `allowed` list,
before a ledger reservation or provider call. Aliases with no efforts reject an
explicit level. A bare null or non-object `reasoning` has no effort member: it
is dropped and uses the default cap, like omission.

The gateway drops the client's raw `reasoning`, `reasoning_effort` and
`extra_body`, then writes only its own `reasoning: {effort}` for an accepted
level. Client token budgets, `exclude` and arbitrary provider options do not
survive this normalization. Provider routing and zero-retention controls remain
owned by the existing route configuration.

Each advertised effort has a positive integer `effort_caps` ceiling at or below
the alias's `max_output_tokens`. The configured map must name precisely the
advertised levels. A legacy configuration without the map retains its previous
bounded ceiling for every advertised level. The pricing object copies and
freezes the map. The request's smaller output limit is respected; the resulting
wire cap is also the output term in its exact Decimal-based hold calculation.
Personal holds and cloud reservations use that same cap. Settlement remains
based on actual usage/cost and the existing reconciliation policy.

## Reproduced ceiling table, 2026-10-06

Ordinary production ceilings retain the already-pinned values; they are not new
live measurements of provider quality or token consumption. The following money
values were calculated by the real pricing functions for 1,000 estimated input
tokens, the full default/effort output cap and the existing 12,000-bps margin,
27,000 VND/USD and 15,000-bps markup. Holds are micro-Protons.

| Alias | Advertised levels | Default and each level's cap | Worst-case USD before margin | Hold |
| --- | --- | ---: | ---: | ---: |
| nguyet-thuc / default / binh-minh | low, medium, high | 16,384 | 0.012488 | 606,933,000 |
| nhat-thuc | low, medium, high | 16,384 | 0.16584 | 8,059,824,000 |
| gemini | low, medium, high | 16,384 | 0.06219 | 3,022,434,000 |
| glm | low, high | 16,384 | 0.0147717 | 717,943,500 |
| muse | low, medium, high | 16,384 | 0.070882 | 3,444,889,500 |
| sonnet | low, medium, high | 16,384 | 0.16584 | 8,059,824,000 |
| hatch | none | 8,192 | 0.113292 | 5,506,015,500 |
| google-protected | none | 16,384 | 0.04126 | 2,005,236,000 |

Migration 0436 supersedes the historical Nhật Thực row above: GPT-6.1 Terra
keeps low/medium/high at a 65,536-token cap and costs 0.32868 USD for this same
1,000-input/full-output example, producing a 15,973,848,000 micro-Proton hold.
The catalog's full 120,000-input/full-output ceiling is 21,757,248,000.

Tests configure distinct 64/128/256 ceilings for low/medium/high and exercise
both client fields through real LiteLLM 1.102.2 and a local HTTP provider. They
assert sanitized upstream bytes, the selected cap, the exact hold and settled
lifecycle. Invalid levels across thinking/default/protected aliases prove 400,
zero provider calls and zero ledger calls. Frozen-vocabulary conformance checks
every served alias against its actual configuration; the pack is not changed.

Max is absent from every advertisement/configuration. It remains withheld until
an alias has an approved cap, a real provider vocabulary/body verification and
the owner's capped spend authorization. No paid call was made for these tests.
Hermes/Shell behavior is not changed by this backend slice; the later choice
consumer must offer only the advertised levels and omit the field when empty.
