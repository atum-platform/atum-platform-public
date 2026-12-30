# atum.work-route/1.4 — account-wide owner consent

Additive over 1.3. `work.consent.set` and the owner consent record accept `agents: "all"` or the existing named UUID list. The server stores this intent without materializing a finite roster. Future active personal agents of this owner are covered before Mac discovery. Company agents, foreign agents, revoked devices and excluded agents are never covered. Device scopes and scheduling choice remain explicit. Revocation clears the mode and UUID scope. Existing snapshot readers still receive expanded UUID arrays, with the existing per-Mac switch checked at launch.

Connection-only 1.3 clients retain their automatic behavior until an explicit consent record exists. An explicit off record wins over connected facts. Desktop follow-up: allow `all` at IPC and send it from `grantAccountPlanUse`; remove finite roster extension logic. Do not alter the local switch.
