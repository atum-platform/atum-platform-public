# atum.work-route/1.5 — choose a Mac

Additive over 1.4 (owner 2026-12-03, "go with your judgement on all"; design `DESIGN.md` of the Mac-choice slice). The owner may name the one
Mac that serves a plan's Work turns. Absent means **Automatic**, which is the default. Nothing else in the Work route changes: the Mac gate, the
grant, consent, the relay tools and every 1.4 fixture are byte for byte as they were. Base pin: `60a953c73e3dd77ed3b6eaa544e625787ea7e6ce8a4327e1801b4db37a355e29`.

## The selection carries the Mac

`work.relay.selection` (the stored plan and model, per assistant) gains one optional key, `deviceServiceId: uuid`. The write
(`work.relay.selection_set`, operation `work_selection_set` with `expectedRevision`, the same Shell route as the model write) names it in
`selection.deviceServiceId` with three meanings that SQL tells apart:

| `selection.deviceServiceId` | Meaning |
| --- | --- |
| absent | Keep the stored Mac, if it can still serve the plan this write names. An older client never clears a choice. |
| `null` | Automatic: clear the stored Mac. |
| a UUID | That Mac. It must be the owner's own `active` device service and the plan's consent must cover it for this assistant (the device is in the consent's `devices` and the plan consent is `on`). Anything else is refused with HTTP 400 and no change. The Mac does **not** have to be online: an asleep Mac stays selectable. |

JSON `null` is never stored: the stored selection has the key or it does not.

**A choice never points at a Mac that cannot serve.** In the transaction that removes the Mac, revokes or narrows the plan's consent, or excludes the
assistant on it, SQL drops the key from every stored selection that named it and bumps that selection's `revision`.

## Opt-in header

Older desktop and phone builds parse the selection strictly, so the field follows the effort pattern. A request that carries
`x-atum-work-selection-device: 1` may send `selection.deviceServiceId` and receives it on `work_selection_set`, `work_selection_read` and the
1.3 sync page; the same request receives `machines` on the plan eligibility read (below). Without the header the Shell removes the key from every
reply and refuses a write that names it (HTTP 400, before SQL). The agent reads the stored selection through its own runtime credential
(`agent_runtime_work_selection`) and always sees the key, which is how `ATUM_WORK_SELECTION` already carries it to the agent's relay.

## One Automatic order, shared by the agent and the clients

The platform computes one ranking of the owner's active Macs. The agent sees it as the order of its MCP servers
(`agent_runtime_t3_mcp_servers`); clients see it as `machines`, the ordered Mac ids of each plan (`work_plan_eligibility_read` with the header,
beside the unchanged rows). Both come from the same SQL function, so the icon's prediction and the agent's first choice agree.

Ascending key, ties in the next element:

1. **Tier.** 0: a desktop-class Mac (any Mac not named like a laptop: Mac mini, Mac Studio, iMac, Mac Pro, unknown) whose keep-awake is not reported off.
   1: a desktop-class Mac with keep-awake off, or a laptop with keep-awake on. 2: a laptop with keep-awake off or not reported.
2. **Recently heard from**, newest first, bucketed to whole hours. The platform stores no heartbeat, so the later of the Mac's keep-awake report and
   its newest plan report stands for "recently online".
3. **Registration order**, oldest first.

Liveness is applied at turn time by the agent, never by the ranking: the effective Automatic choice is the best-ranked Mac that is connected right now.
`machines` lists every Mac that is signed in to the plan and covered by the consent for this assistant, asleep or not, at most 16, best first.

## The keep-awake fact

`device-service/1.8` adds optional `power: {keepAwake: boolean}` to the Mac's `Hello`. The platform stores it beside the Mac (operation
`work_power_report`, `{deviceServiceId, keepAwake}`, signed-in owner's own Mac only; it carries no secret and no content). Absent means "not
reported": a desktop-class Mac keeps tier 0 and a laptop sits in tier 2, so the ranking works before any Mac upgrades.

## Deferred

Company scope; a laptop on-AC signal; a per-room choice (an assistant has one conversation); a "wait for this Mac" mode (a named Mac that is asleep
is answered by the managed fallback with an honest line, never by another Mac).
