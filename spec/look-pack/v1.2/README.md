# Look-pack v1.2 additive panel chrome

Wire profile stays `atum.look-pack/1`. All v1/v1.1 files remain frozen. Optional `panel.chrome` uses the existing light/dark ground and asset pipeline with at most one art layer. Publishing clamps layer opacity to 0.35 before contrast rendering and derives `panel.chrome_derived.{light,dark}` from those exact sampled pixels. Tone, asset size, sanitization, variant, contrast and publication limits remain enforced. Dark null falls back to light.

Optional `panel.page_base` is strict `{light: Hex6, dark: Hex6|null}`. Colours are opaque. The consumer falls back dark → light → light-tone chrome base → Kit card. Host owns geometry, navigation, states and typography.

Absent new fields are never materialized as null or empty objects, preserving v1.1 canonical digest bytes. Present chrome uses the same canonical-source-asset digest normalization as background. Present page_base and chrome_derived participate in canonicalization. Existing desktop readers strip unknown fields.

The Moon fixture references operator-supplied artwork and performs no fetch. Refusal fixtures cover multiple layers, invalid opaque colour, contradictory tone, out-of-range opacity, and unknown producer fields. Opacity in the valid input range above 0.35 is clamped, rather than refused. Tests use generated local image bytes.
