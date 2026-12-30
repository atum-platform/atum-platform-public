from decimal import Decimal

import pytest

from atum_gateway.pricing import ModelPrice, Rates, hold_micro_protons, usd_to_micro_protons

RATES = Rates()
FLASH = ModelPrice(Decimal("0.30"), Decimal("2.50"), 4096)


def test_matches_existing_managed_inference_formula():
    assert RATES.protons_per_usd == Decimal(40_500)
    assert usd_to_micro_protons("0.001", RATES) == 40_500_000  # 0.001 USD is 40.5 Protons


def test_rounds_up_once_to_micro_usd():
    assert usd_to_micro_protons("0.0000001", RATES) == 40_500  # one micro-USD
    assert usd_to_micro_protons(0, RATES) == 0


def test_float_costs_use_their_decimal_text():
    assert usd_to_micro_protons(0.1, RATES) == usd_to_micro_protons("0.1", RATES)


def test_rejects_negative_costs_and_bad_rates():
    with pytest.raises(ValueError):
        usd_to_micro_protons("-0.01", RATES)
    with pytest.raises(ValueError):
        Rates(27_000, 9_000)


def test_hold_covers_the_worst_case_with_margin():
    hold = hold_micro_protons(FLASH, 1_000, 4_096, RATES)
    assert hold >= usd_to_micro_protons(FLASH.usd(1_000, 4_096), RATES)
    assert hold == usd_to_micro_protons(FLASH.usd(1_000, 4_096) * Decimal("1.2"), RATES)
