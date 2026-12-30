"""Slice-1 shadow money model. Pure transitions; no ledger or provider writes.

Money conversion is owned by pricing.py. Wallets/holds are micro-Protons;
provider watermarks/limits are integer micro-USD. See Hermes cloud r4 §3.1.
"""
from __future__ import annotations

from dataclasses import dataclass, replace
from decimal import Decimal, ROUND_FLOOR, ROUND_CEILING

from .pricing import MICRO, Rates, usd_to_micro_protons

RATES = Rates()
WINDOW = 30 * 86400
GATEWAY_TARGET = 2000 * MICRO
GATEWAY_REFILL_BELOW = 500 * MICRO


def money(micro_usd: int) -> int:
    if type(micro_usd) is not int or micro_usd < 0:
        raise ValueError("micro-USD must be a nonnegative integer")
    return usd_to_micro_protons(Decimal(micro_usd) / MICRO, RATES)


def units(usd: str | Decimal, *, final: bool = False) -> int:
    value = Decimal(usd)
    if not value.is_finite() or value < 0:
        raise ValueError("usage must be finite and nonnegative")
    return int((value * MICRO).to_integral_value(rounding=ROUND_CEILING if final else ROUND_FLOOR))


@dataclass(frozen=True)
class Loss:
    at: int
    micro_protons: int

    def __post_init__(self) -> None:
        if any(type(x) is not int or x < 0 for x in (self.at, self.micro_protons)):
            raise ValueError("loss values must be nonnegative integers")


@dataclass(frozen=True)
class Hold:
    id: str
    amount: int
    at: int
    revision: int
    kind: str = "debit"


@dataclass(frozen=True)
class State:
    payer: str
    audience_type: str
    audience_scope_id: str
    key_hash: str
    wallet: int  # spendable after holds; simulated only
    allowance_micro_usd: int = 2 * MICRO
    gateway: int = 0
    settled: int = 0
    absorbed: int = 0  # lifetime micro-Protons; shared across rotations
    losses: tuple[Loss, ...] = ()  # owner-wide, shared across rotations
    desired_rev: int = 0
    applied_limit: int = 0
    applied_rev: int = -1
    write_state: str = "idle"
    sent_limit: int | None = None
    sent_rev: int | None = None
    sent_disabled: bool = False
    last_write_at: int = -10
    clock: int = 0
    disable_reason: str | None = None
    provider_disabled: bool = False
    hold: Hold | None = None
    final: bool = False
    raw_highwater: str = "0"
    completed_debits: tuple[tuple[str, str], ...] = ()
    gateway_holds: tuple[tuple[str, int], ...] = ()
    completed_gateway: tuple[str, ...] = ()
    purpose: str = "chat"
    policy_violated: bool = False

    def __post_init__(self) -> None:
        if not all((self.payer, self.audience_type, self.audience_scope_id, self.key_hash)):
            raise ValueError("payer, scoped audience and key hash required")
        if any(type(x) is not int for x in (self.wallet, self.gateway, self.settled,
                                           self.absorbed, self.clock, self.applied_limit, self.desired_rev)):
            raise ValueError("money, revisions and clocks must be integers")
        if min(self.wallet, self.gateway, self.settled, self.absorbed, self.clock, self.applied_limit) < 0 or self.gateway > self.wallet:
            raise ValueError("invalid money state")
        if type(self.allowance_micro_usd) is not int or self.allowance_micro_usd < 0:
            raise ValueError("allowance must be nonnegative integer micro-USD")
        if self.write_state not in {"idle", "in_flight", "unknown"}:
            raise ValueError("invalid write state")


def now(state: State, at: int) -> int:
    # The caller supplies database time; a persisted process-clock jump is not authority.
    return at


def reserve(state: State, at: int) -> int:
    total = sum(x.micro_protons for x in state.losses if x.at >= now(state, at) - WINDOW)
    return money(MICRO) if total > money(MICRO) else 0


def limit(state: State, at: int) -> int:
    if state.policy_violated or state.disable_reason == 'stranger_pool_disabled':
        return state.settled
    headroom = max(0, state.wallet - reserve(state, at) - state.gateway)
    return state.settled + min(state.allowance_micro_usd, int((Decimal(headroom) / RATES.protons_per_usd).to_integral_value(rounding=ROUND_FLOOR)))


def row(state: State, event: str, **fields: object) -> dict:
    return dict(mode="shadow", event=event, payer=state.payer,
                audience_type=state.audience_type, audience_scope_id=state.audience_scope_id,
                key_hash=state.key_hash, **fields)


LOSS_STOPS = {'chat_key_policy_violated', 'tick_loss_over_2_usd', 'owner_loss_over_10_usd_30d', 'counter_decreased'}


def loss_reason(state: State, usage: int, shortfall: int, at: int) -> str | None:
    if state.disable_reason in LOSS_STOPS:
        return state.disable_reason
    if max(0, usage-state.applied_limit) >= 2*MICRO or shortfall >= money(2*MICRO):
        return 'tick_loss_over_2_usd'
    if shortfall + sum(x.micro_protons for x in state.losses if x.at >= at-WINDOW) >= money(10*MICRO):
        return 'owner_loss_over_10_usd_30d'
    return None if state.disable_reason == 'wallet_empty' else state.disable_reason


def _regressed(state: State, raw: Decimal, u: int) -> bool:
    return raw < Decimal(state.raw_highwater) or (not state.final and u < state.settled)


def counter_regressed(state: State, usage: str | Decimal, *, final: bool = False) -> bool:
    """The exact check `settle` applies before any money moves.

    True when this reading is below the raw high-water mark, or (non-final keys)
    its floored micro-USD is below the settled watermark. Pure; the poll uses it
    to record per-observation counter evidence without running a settlement.
    """
    raw = Decimal(usage)
    return _regressed(state, raw, units(raw, final=final or state.final))


def settle(state: State, usage: str | Decimal, at: int, *, final: bool = False) -> tuple[State, dict]:
    at = now(state, at)
    raw = Decimal(usage)
    u = units(raw, final=final or state.final)
    if _regressed(state, raw, u):
        # Neither resetting S nor treating the decrease as a refund is safe.
        return replace(state, clock=at, disable_reason="counter_decreased"), row(
            state, "counter_decreased", observed=str(raw), watermark=state.settled, at=at)
    if state.final:
        if u > state.settled:
            due = money(u - state.settled)
            return replace(state, settled=u, raw_highwater=str(raw), clock=at,
                           absorbed=state.absorbed + due, losses=state.losses + (Loss(at, due),),
                           disable_reason=loss_reason(state, u, due, at)), row(
                state, "settlement", at=at, usage_micro_usd=u, due_micro_protons=due,
                debit_micro_protons=0, absorbed_micro_protons=due, post_final=True)
        return state, row(state, "replay", watermark=state.settled, at=at)
    if final and not state.provider_disabled:
        raise ValueError("final settlement requires confirmed disabled key")
    due = money(max(0, u - state.settled))
    if state.hold and due > state.wallet - state.gateway:
        # Model usage has first claim; refuse the purchase rather than absorb
        # usage while preserving spendable funds in a purchase hold.
        state = replace(state, wallet=state.wallet + state.hold.amount,
                        completed_debits=state.completed_debits + ((state.hold.id, "refused_usage_priority"),),
                        hold=None, desired_rev=state.desired_rev + 1)
    charge = min(due, state.wallet - state.gateway)
    shortfall = due - charge
    losses = state.losses + ((Loss(at, shortfall),) if shortfall else ())
    rolling = sum(x.micro_protons for x in losses if x.at >= at - WINDOW)
    reason = loss_reason(state, u, shortfall, at)
    changed = u != state.settled or final != state.final
    result = replace(state, wallet=state.wallet - charge, settled=u,
                     absorbed=state.absorbed + shortfall, losses=losses,
                     desired_rev=state.desired_rev + int(changed), clock=at,
                     disable_reason=reason, final=final, raw_highwater=str(raw))
    return result, row(state, "settlement" if changed else "replay", at=at,
                       replay_identity=[state.key_hash, u], usage_micro_usd=u,
                       due_micro_protons=due, debit_micro_protons=charge,
                       absorbed_micro_protons=shortfall, would_disable=reason,
                       computed_limit_micro_usd=limit(result, at))


def credit(state: State, amount: int) -> State:
    if amount <= 0:
        raise ValueError("credit must be positive")
    return replace(state, wallet=state.wallet + amount, desired_rev=state.desired_rev + 1,
                   disable_reason=None if state.disable_reason == 'wallet_empty' else state.disable_reason)


def begin_write(state: State, at: int, *, general_budget: bool = True) -> tuple[State, dict | None]:
    """Pure single-writer fixture. An outbox wakeup carries no historical value.

    Caller must hold the owner/key lock through send + result persistence. Recovery
    converts in_flight to unknown and reads back before any new send.
    """
    if state.write_state != "idle":
        raise ValueError("read back unknown/in-flight outcome before sending")
    at = now(state, at)
    target = limit(state, at)
    disabling = state.disable_reason is not None and not state.provider_disabled
    if not disabling and target == state.applied_limit and state.provider_disabled == bool(state.disable_reason):
        # A confirmed equal value satisfies even a zero-headroom hold without
        # wasting a PATCH. Unknown outcomes were rejected above.
        return replace(state, applied_rev=state.desired_rev), None
    if not disabling and at - state.last_write_at < 10:
        return state, None
    if target > state.applied_limit and not general_budget and not disabling:
        return state, None
    result = replace(state, write_state="in_flight", sent_limit=target,
                     sent_rev=state.desired_rev, sent_disabled=bool(state.disable_reason), last_write_at=at, clock=at)
    return result, row(state, "would_write", limit_micro_usd=target,
                       disabled=bool(state.disable_reason), revision=state.desired_rev)


def write_result(state: State, *, confirmed: bool) -> State:
    if state.write_state != "in_flight":
        raise ValueError("no write in flight")
    if not confirmed:
        return replace(state, write_state="unknown")
    return replace(state, write_state="idle", applied_limit=state.sent_limit,
                   applied_rev=state.sent_rev, provider_disabled=state.sent_disabled,
                   sent_limit=None, sent_rev=None)


def readback(state: State, observed_limit: int, disabled: bool) -> State:
    if observed_limit < 0:
        raise ValueError("missing/invalid finite limit")
    # A crash before recording the response is never treated as a successful PATCH.
    matches = state.sent_limit == observed_limit and disabled == state.sent_disabled
    return replace(state, applied_limit=observed_limit, provider_disabled=disabled,
                   applied_rev=(state.sent_rev if matches else state.applied_rev
                                if state.write_state == "idle" and observed_limit == state.applied_limit
                                and disabled == state.provider_disabled else -1), write_state="idle",
                   sent_limit=None, sent_rev=None)


def open_debit(state: State, hold_id: str, amount: int, at: int, *, refill: bool = False) -> State:
    if type(amount) is not int or amount <= 0:
        raise ValueError("hold amount must be positive integer micro-Protons")
    if any(key == hold_id for key, _ in state.completed_debits):
        return state
    if state.hold and state.hold.id == hold_id:
        if state.hold.amount != amount or (state.hold.kind == "gateway_refill") != refill:
            raise ValueError("hold replay conflict")
        return state
    if refill and (state.final or state.disable_reason or state.gateway >= GATEWAY_REFILL_BELOW
                   or amount != GATEWAY_TARGET - state.gateway):
        raise ValueError("refill must restore exhausted allocation to 2000 Protons")
    if state.hold or state.write_state != "idle" or amount <= 0 or amount > state.wallet - state.gateway:
        raise ValueError("hold unavailable or insufficient funds")
    rev = state.desired_rev + 1
    return replace(state, wallet=state.wallet - amount, desired_rev=rev, clock=now(state, at),
                   hold=Hold(hold_id, amount, now(state, at), rev, "gateway_refill" if refill else "debit"))


def cancel_debit(state: State, outcome: str, at: int) -> tuple[State, str]:
    hold = state.hold
    return replace(state, wallet=state.wallet + hold.amount, hold=None,
                   desired_rev=state.desired_rev + 1, clock=now(state, at),
                   completed_debits=state.completed_debits + ((hold.id, outcome),)), outcome


def finish_debit(state: State, usage: str, at: int, *, hold_id: str | None = None) -> tuple[State, str]:
    if hold_id is not None:
        for key, outcome in state.completed_debits:
            if key == hold_id:
                return state, outcome
        if state.hold is None or state.hold.id != hold_id:
            raise ValueError("unknown hold")
    hold = state.hold
    if hold is None:
        raise ValueError("no hold; completed hold IDs must be deduplicated by caller")
    at = now(state, at)
    confirmed = state.write_state == "idle" and state.applied_rev >= hold.revision
    if hold.kind == 'gateway_refill' and (state.final or state.disable_reason):
        return cancel_debit(state, 'refused_stopped', at)
    if at - hold.at >= 600:
        return cancel_debit(state, 'refused_timeout', at)
    if not confirmed:
        return state, "waiting_readback_or_lower"
    if Decimal(usage) < Decimal(state.raw_highwater):
        return replace(state, disable_reason="counter_decreased"), "waiting_reconciliation"
    if units(usage) > state.applied_limit:
        # Usage has first claim on the held funds too. Release in the model,
        # settle, then charge only if the whole purchase remains affordable.
        released = replace(state, wallet=state.wallet + hold.amount, hold=None)
        settled, _ = settle(released, usage, at)
        if settled.wallet - settled.gateway < hold.amount:
            return replace(settled, desired_rev=settled.desired_rev + 1,
                           completed_debits=settled.completed_debits + ((hold.id, "refused_insufficient"),)), "refused_insufficient"
        state = replace(settled, wallet=settled.wallet - hold.amount, hold=hold)
    if hold.kind == 'gateway_refill' and state.disable_reason:
        return cancel_debit(state, 'refused_stopped', at)
    state = replace(state, hold=None, clock=at)
    if hold.kind == "gateway_refill":
        # This is an allocation, not spending: release W's temporary hold and
        # exclude the same amount in G. The confirmed model cap stays unchanged.
        state = replace(state, wallet=state.wallet + hold.amount,
                        gateway=state.gateway + hold.amount, desired_rev=state.desired_rev + 1)
    outcome = "refilled" if hold.kind == "gateway_refill" else "charged"
    return replace(state, completed_debits=state.completed_debits + ((hold.id, outcome),)), outcome


def gateway_hold(state: State, hold_id: str, amount: int) -> State:
    if hold_id in state.completed_gateway:
        return state
    for key, held in state.gateway_holds:
        if key == hold_id:
            if held != amount:
                raise ValueError("gateway replay conflict")
            return state
    if amount <= 0 or amount > state.gateway:
        raise ValueError("gateway allocation exhausted; lower-first refill required")
    return replace(state, wallet=state.wallet - amount, gateway=state.gateway - amount,
                   gateway_holds=state.gateway_holds + ((hold_id, amount),),
                   desired_rev=state.desired_rev + 1)


def gateway_finish(state: State, hold_id: str, *, release: bool) -> State:
    if hold_id in state.completed_gateway:
        return state
    holds = dict(state.gateway_holds)
    amount = holds.pop(hold_id)  # Unknown holds cannot mint a release.
    return replace(state, wallet=state.wallet + (amount if release else 0),
                   gateway=state.gateway + (amount if release else 0),
                   gateway_holds=tuple(holds.items()),
                   completed_gateway=state.completed_gateway + (hold_id,),
                   desired_rev=state.desired_rev + 1)


def rotate(state: State, new_hash: str) -> State:
    if not state.provider_disabled or not state.final or state.hold or state.gateway_holds or state.write_state != "idle":
        raise ValueError("disable old key, resolve writes/holds and final-settle before rotation")
    if not new_hash or new_hash == state.key_hash:
        raise ValueError("rotation needs a distinct key hash")
    return replace(state, key_hash=new_hash, settled=0, raw_highwater="0", final=False,
                   applied_limit=0, applied_rev=-1, desired_rev=state.desired_rev + 1,
                   provider_disabled=False, sent_limit=None, sent_rev=None,
                   disable_reason=None if state.disable_reason == "rotation" else state.disable_reason)
