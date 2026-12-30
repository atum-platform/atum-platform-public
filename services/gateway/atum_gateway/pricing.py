"""Proton pricing for managed AI calls (spec/proton-ledger/v1 units: micro-Protons).

Same economics as the existing managed inference: USD cost rounds up once per call
to micro-USD, then Protons = USD x usd_vnd_rate x markup_bps / 10000 (27,000 x
15,000 bps = 40,500 Protons per USD). No float arithmetic touches money.
"""

from __future__ import annotations

from collections.abc import Mapping
from dataclasses import dataclass, field
from decimal import ROUND_CEILING, Decimal
from types import MappingProxyType

MICRO = 1_000_000


@dataclass(frozen=True)
class Rates:
    usd_vnd_rate: int = 27_000
    markup_bps: int = 15_000

    def __post_init__(self) -> None:
        if self.usd_vnd_rate <= 0 or not 10_000 <= self.markup_bps <= 100_000:
            raise ValueError("invalid rates")

    @property
    def protons_per_usd(self) -> Decimal:
        return Decimal(self.usd_vnd_rate) * Decimal(self.markup_bps) / Decimal(10_000)


@dataclass(frozen=True)
class ModelPrice:
    """Pinned USD caps per million tokens, like the platform's token-price caps, and the
    reasoning efforts the alias's upstream accepts (atum-models.yaml `efforts:`; empty: the
    alias takes none). Each advertised effort has its own bounded output ceiling."""

    input_usd_per_mtok: Decimal
    output_usd_per_mtok: Decimal
    max_output_tokens: int
    efforts: tuple[str, ...] = ()
    effort_caps: Mapping[str, int] = field(default_factory=dict)
    context_tokens: int = 2_000_000
    default_effort: str | None = None
    reservation_input_usd_per_mtok: Decimal | None = None

    def __post_init__(self) -> None:
        # Existing configurations retain their bounded default ceiling. New YAML
        # can lower each effort's ceiling, never raise it past the alias's limit.
        caps = dict(self.effort_caps) if self.effort_caps else dict.fromkeys(self.efforts, self.max_output_tokens)
        if set(caps) != set(self.efforts) or any(
            isinstance(cap, bool) or not isinstance(cap, int) or not 0 < cap <= self.max_output_tokens
            for cap in caps.values()
        ):
            raise ValueError("effort_caps must bound every advertised effort within max_output_tokens")
        if isinstance(self.context_tokens, bool) or not isinstance(self.context_tokens, int) or self.context_tokens <= 0:
            raise ValueError("context_tokens must be a positive integer")
        if self.default_effort is not None and self.default_effort not in self.efforts:
            raise ValueError("default_effort must be one of the advertised efforts")
        if self.reservation_input_usd_per_mtok is not None and (
                not self.reservation_input_usd_per_mtok.is_finite()
                or self.reservation_input_usd_per_mtok < self.input_usd_per_mtok):
            raise ValueError("reservation input price must cover the normal input price")
        object.__setattr__(self, "effort_caps", MappingProxyType(caps))

    def output_cap(self, effort: str | None) -> int:
        return self.effort_caps[effort] if effort is not None else self.max_output_tokens

    def usd(self, input_tokens: int, output_tokens: int) -> Decimal:
        return (
            Decimal(input_tokens) * self.input_usd_per_mtok
            + Decimal(output_tokens) * self.output_usd_per_mtok
        ) / Decimal(MICRO)

    def reservation_usd(self, input_tokens: int, output_tokens: int) -> Decimal:
        rate = self.reservation_input_usd_per_mtok or self.input_usd_per_mtok
        return (Decimal(input_tokens) * rate + Decimal(output_tokens) * self.output_usd_per_mtok) / Decimal(MICRO)


def _ceil(value: Decimal) -> int:
    return int(value.to_integral_value(rounding=ROUND_CEILING))


def usd_to_micro_protons(cost_usd: Decimal | str | float, rates: Rates) -> int:
    """Rounds up once to micro-USD, then converts; micro-USD x Protons/USD = micro-Protons."""
    usd = Decimal(str(cost_usd))
    if usd < 0:
        raise ValueError("negative cost")
    micro_usd = _ceil(usd * MICRO)
    return _ceil(Decimal(micro_usd) * rates.protons_per_usd)


def hold_micro_protons(price: ModelPrice, prompt_tokens: int, max_output_tokens: int, rates: Rates,
                       safety_bps: int = 12_000) -> int:
    """Worst-case reservation: estimated prompt plus the full output cap, with a margin."""
    worst = price.reservation_usd(prompt_tokens, max_output_tokens) * Decimal(safety_bps) / Decimal(10_000)
    return max(usd_to_micro_protons(worst, rates), 1)
