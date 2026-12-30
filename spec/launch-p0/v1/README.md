# `atum.launch-p0/1`: the artifact manifest, the pins, the Matrix reconciliation and the P0 capability ledger

- **Rows:** G8-01 (the artifact manifest, pinning released dependencies, reconciling with
  the active Matrix work) and G2-00j (the P0 capability ledger and the Q1 and Q4 probes), in
  the public launch plan (atum-app `docs/plans/2026-09-29-public-launch.md`), written by CO on
  2026-09-29.
- **Baseline:** atum-platform `main@b74a1216`; atum-app `feat/matrix-parity@64d4840438` and
  `feat/launch-ui@7376eea3c8`; upstream releases checked on 2026-09-29 through the GitHub and
  npm registries. **Refreshed on 2026-09-30,** when the providers' answers were folded in:
  the ledger's baseline is atum-platform `main@2a24c98e` (0149 to 0153 merged), atum-app
  `feat/matrix-parity@c1af13f638` and `feat/launch-ui@82a7471c5e`, and GBrain's pin was
  frozen by S3's local half.
- **Current response assembly (2026-09-30):** the ledger distinguishes the named
  provider-code baseline from later retained agreements: app UI/CX/DC responses
  at `b03dbd73917c2aa2ce70cbbc3201997a037eaeeb`, corrected contracts at
  `7454c549757e92fbeac8c8ff014bde15aa6a9a29`, and RT's renewal handoff at app
  `49c4a65ddf204e6699fe6fb4d439463e42081143`. All five packs are assembled for
  exact-head review/CI, not implemented or merged. `land_now` is a normative
  agreement disposition, never permission to bypass hosted checks, provider
  dependencies or launch gates. See `docs/reviews/2026-09-30-co-mini-provider-assembly.md`
  and `docs/reviews/2026-09-30-google-awareness-source-policy.md`. The Drive fork
  already exists; KS copies the exact canonical awareness pack after merge.
  Google connector activation still requires the explicit LG/RT release checks.
  No upstream pin or runtime proof changes.
- **Status:** frozen when merged. The documents are data: `artifacts.json`, `pins.json`,
  `ledger.json` and `probes.json`, each checked against a schema in `contract.json`. A later
  state of any of them is `atum.launch-p0/2`, and the release manifest (G3-09) records which
  version applies.

## 1. The artifact manifest (`artifacts.json`)

Every new artifact of G8 has exactly one integration owner, and every piece of it one
builder, in one home (plan §4.1). The release manifest (G3-09) records each one's exact
revision or digest under its key.

| Artifact | Builder → integration → distributor | Where it lives | Rows |
|---|---|---|---|
| Cloud controller | CX → CX → HO | atum-app `packages/cloud-controller/`, an image on HO's executor host | G8-21, G8-23, G8-24, G4-23·CX |
| Sandbox image | CX → CX → HO | atum-app `packages/cloud-sandbox/`, run only under gVisor | G8-02, G8-21 |
| Executor host | HO → HO → HO | atum-platform `infra/aws/**`, with its static network rules | G8-01·HO, G5-10, G5-13 |
| OpenCloud | HO with DA's identity values → DA → HO | atum-platform `deploy/drive/`, values from `spec/drive-identity/v1` | G8-03, G8-26 |
| Drive ingress | DA → DA → HO | atum-platform `services/drive-ingress/` | G8-03, G8-26 |
| Drive file adapter | DA → DA → HO | atum-platform `services/drive-files/`, trusted zone only | G8-26 |
| Drive companion (GPL) | DC → RT → RL | existing public `atum-platform/atum-drive-companion` fork of `opencloud-eu/desktop`; shipped inside `Atum.app` | G8-32, G8-39·RT, G8-39·RL, G6-12·LG |
| Local brain | KS → RT → RL | atum-platform `packages/local-brain/`, a tarball pinned by SHA-256, shipped inside `Atum.app` | G8-37·KS, ·RT, ·RL |
| Knowledge service | KS → KS → HO | atum-platform `services/knowledge/`, one process and database per account | G8-40, G8-16 |
| Awareness reader | AW → RT (desktop) and CX (cloud) → RL and HO | atum-app `packages/awareness-reader/`, wired on the desktop through `apps/desktop/electron/matrix/awareness/` | G8-30, G8-31 |
| Browser client | CX (runtime) and UI (screens) → CX → HO | atum-app `apps/atum-web/` | G8-22, G8-33, G8-38·HO |
| SDK host seam | RT → RT → in every build above | atum-app, extracted by G8-36 (proposed `packages/matrix-sdk-host/`) | G8-36 |
| Shelf content | SC → CM → CM | the item format decides (G2-00i) | G2-13·SC, G2-13·CM |
| Platform API, schema and MAS | DA, CM, ID → DA → HO | atum-platform migrations, `apps/shell/src/app/api/matrix/**`, `services/gateway/**`, `deploy/chat/templates.py` | G8-25 to G8-28, G4-18g |
| These contract packs | CO → CO → none | atum-platform `spec/*/v1` | G8-01, G8-15, G2-00j |

Rules:
1. The controller, the sandbox image, the reader, the browser client and the SDK seam are new
   atum-app packages under `packages/` and `apps/` (the workspace globs already include them);
   nothing of CX's lives under `apps/desktop/electron/` (plan §4.3). AW's reader core is
   Electron-free so the cloud controller can run it.
2. A GPL artifact never contains Atum proprietary code, and Atum never links GPL code into
   its own processes: the companion is a separate program talking over its own interface.
3. Images are pulled by digest; a tarball is consumed by SHA-256; nothing floats on a tag.

## 2. The pins (`pins.json`)

| Component | Pin | Status | Upstream on 2026-09-29 |
|---|---|---|---|
| OpenCloud server | `v7.2.4` (production release) | chosen for S2 and launch | `v8.0.1` is a rolling release |
| OpenCloud desktop | `v4.0.0` | chosen as the companion's base | `v4.0.0` |
| MAS | `1.24.0` (deployed, by digest) | deployed; G8 proves against it | `v1.25.1`; `v1.26.0-rc.0` |
| Synapse | `v1.161.0` (deployed, by digest) | deployed | `v1.161.0` |
| gVisor (`runsc`, systrap) | `release-20260921.0` | candidate until S1 passes on the exact host | the same |
| Docker Engine | `29.8.1` | candidate for the executor host | the same |
| GBrain | `v0.59.20.0`, commit `a9c46ffb`, by its release assets' digests (`darwin-arm64` `sha256:3d76f213…`, `linux-x64` `sha256:1db1da62…`) | **chosen** by S3's local half (KS, 2026-09-30); the local brain's tarball is pinned by SHA-256 at its merged head | `v0.60.10.0`, not adopted (four more tags followed on 2026-09-29) |
| PGLite | `0.4.3`, as GBrain `v0.59.20.0` pins it | follows GBrain | `0.5.8` |
| matrix-js-sdk | `42.4.0` (the app's pin) | reused by the controller and the browser client | `43.0.0`, a major release of 2026-09-29, not adopted by G8 |
| matrix-sdk-crypto-wasm | `18.8.0` (the app's pin) | reused | `18.9.0` |
| openid-client | `6.8.8` (the app's and the platform's pin) | reused | – |
| agent-browser | `0.26.0` (Hermes's pin in atum-app) | reused in the sandbox image | `0.38.1`, not adopted |
| OpenSandbox | revision `2bb5dde3` audited | evaluated, not adopted (the cloud plan §3) | – |

Hermes itself is pinned by the release manifest (the atum-app revision), not here. Changing a
pin is a new version of this pack, and S1, S2 or S3 reruns the proof the pin affects. A
component released per platform, as GBrain is, is pinned by its `assets`: each platform's
asset name, size and digest.

## 3. Reconciliation with the active Matrix work

G8 extends what already exists and duplicates none of it.

| What exists (atum-platform `main@b74a1216`, atum-app `feat/matrix-parity@64d4840438`) | G8 reuses it for | G8 must not |
|---|---|---|
| Principals and exact issuer/subject identities (0132) | Every cloud executor's owner and agent; the Drive username is the MAS subject | Add an account store or link accounts by email |
| Agents per person and the assistant registry (0141, 0146) | Cloud enrollment per active local agent | Add an agent registry |
| Executors, MAS personal sessions of at most an hour, and their fences (0132, 0146) | `cloud` and `owner_reader` as new kinds of the same rows | Keep a forever token in a worker, or a second device registry |
| The answering lease, protocol 2, term tokens and the activation boundary (0145, 0148) | Protocol 3 for cloud executors: protocol 2 plus eligibility and selection | Add a competing lease service; 0148 must be live before cloud executors are |
| The invocation ledger and recovery (0132, 0133, 0146, 0148) | Cloud turns (`cloud-hermes-turn`), stops, and the occurrence claim beside it | Add a task queue, or replay after dispatch |
| The agent identity initializer (0147) and the owner's secret-storage escrow slot `io.atum.agent-recovery.<b64url(userId)>` | The cloud executor restores, or initializes and escrows | Replace an identity, or let the platform hold a key |
| First sign-in: the default agent and the starter Protons (0144) | The phone and web first sign-in, through the browser adapter | Add a second bootstrap |
| Agent definitions and skill bundles (0141) | AW's cloud materialization | Add a second materializer |
| The Proton ledger (0142, 0143) | Trial and paid funding through CM's admission functions | Add a wallet; spend the trial grant on local work |
| The gateway: MAS bearer via `/me`, a hold per request, the operator token | Cloud model calls through the controller's credential and a per-invocation grant | Give any cloud component the operator path |
| App proxies (0139, 0140) | Unchanged | Add cloud app proxies in G8 |
| The desktop's Hermes environment builder (`electron/matrix/hermes-runtime.ts`) | Nothing: it deliberately passes the person's environment | Copy it into the sandbox |
| The desktop's managed-model loopback proxy (`electron/matrix/managed-model.ts`) | The pattern of the controller's broker | Put a human bearer in a sandbox |
| The bounded continuity seed (`continuity.ts`: 40 messages, 32,000 characters) | Seeding a cloud session | Claim unlimited memory |
| The `io.atum.turn` and `io.atum.cron` markers (`shared/matrix-turn.ts`) | Posting an occurrence's result once | Add a second marker for the same thing |
| Per-owner bounds (0150, `atum_private.matrix_owner_bound`) | Bounding cloud enrollments, controller session re-issues and owner-reader sessions | Add a second rate limiter |
| The new app's wallet (0151; `GET /wallet`, `/wallet/history`, wired in atum-platform#409) | The web's and phone's wallet, through the browser adapter, unchanged | Add a second wallet view |
| Withdrawn sessions (0153): suspending a principal withdraws every executor it owns or serves, in every state | Suspension of a cloud owner or agent, the owner reader and the Drive mapping | Revive an executor when a principal is restored |

## 4. The P0 capability ledger (`ledger.json`)

For each launch contract: its consumers, its owners, the proof that exists, the gap, and the
disposition. A failing contract blocks only its consumers.

| Contract | Owners | Retained proof (code baseline or named agreement) | Gap | Disposition |
|---|---|---|---|---|
| G1-18 Data for the old app's UI | RT | None | Not proposed | UI proposes |
| G2-00a Sign-in in the window | RT, ID | Agreed; landed in atum-app `docs/land-launch-ui-contracts` (`atum-sign-in-v1`) | The branch merges; ID's CAPTCHA origin and the signup value's route | Land now |
| G2-00b Recovery and devices | RT, ID, DA | Agreed; landed (`atum-recovery-v1`) | A private route to Synapse's admin API: no row (G4-07·HO) | Land now |
| G2-00c Protons | RT, CM | Agreed; landed (`atum-protons-v1`); CM's routes merged and wired | RT confirms the history bridge | Land now |
| G2-00d The store | RT, CM | None; customers are linked to principals by an operator script; no per-agent grant or hiring module | Proposal; Q1; Q4 | UI proposes |
| G2-00e Pets | RT, CM | RT agreed; landed with CM's parts pending (`atum-pets-v1`); 0149 on main | CM's answer | Agree, then land |
| G2-00f Connections | RT | None | Proposal, with the Google latch | UI proposes |
| G2-00g The Founder | RT, ID | Agreed; landed (`atum-founder-v1`) | RT confirms two additions | Land now |
| G2-00h First-use personalization | RT | None | Proposal | UI proposes |
| G2-00i The shelf's item format | CM, SC | None | Proposal; protection depends on Q4 | SC and CM propose |
| G2-18 Protected instructions (Q4) | CM | The gateway prepends one global file | The per-agent binding | Provider gap: blocks offering G2-04 and G2-05 |
| G4-23 The request identity behind five at a time | CM, with RT and CX | A random hold key per request, server-side | Not proposed | CM, RT and CX propose |
| G8-01 Cloud execution | DA, CM | DA/CM/CX/RT/AW/ID answers assembled; CX-A1 corrected | Exact-head checks/merge; actual DA/CM authority, escrow, reader and M7; both Macs on v2 before enrollment | Land after exact-green |
| G8-01 First use and the trial | DA, CM, ID | DA/ID/CM/UI/CX answers assembled; mini fixtures are not live providers | Exact-head checks/merge; funding, browser adapter/clients and authenticated UI journeys | Land after exact-green |
| G8-01 Drive identity | DA, ID | DA/ID/DC answers assembled; fork exists | Exact-head checks/merge; S2 binary proof and later release/lifecycle acceptance | Land after exact-green |
| G8-01 Artifacts and pins | CO | This pack; GBrain chosen | Digests recorded at first build or pull (G3-09) | Land with this slice |
| G8-15 Awareness W0 (and G2-19's policy) | CO, AW, KS | KS/RT/AW/UI answers assembled; UI-A1 corrected; conservative source-policy freeze disposition | Exact-head checks/merge; post-merge KS copy; real awareness acceptance; LG/RT Google release checks, not waived | Land after exact-green |
| The browser API adapter | DA, ID, HO | Specified (`cloud-first-use/v1` §5); DA and ID agreed | DA builds it (G8-42·DA) | Provider gap |
| The ledger's tagged trial grant | CM | Ledger v1 unchanged; CM C1–C6 confirmed by DA/CX | Implement the agreed additive ledger extension after contract merge | Provider gap in G8-27 |
| The gateway's cloud grant | CM, DA | The gateway accepts only a MAS human bearer or the operator path | The controller branch and the live check | Provider gap in G8-27 and G8-25; blocks S1's real model call |
| The desktop's side of cloud execution | RT | RT agreed to its sections (folded in) | RT builds it (G8-43·RT) | Provider gap |
| The companion's lifecycle on the Mac | RT, DC | None | Not proposed | RT proposes (G8-39·RT) |
| Automatic answering v2 in production | DA | 0148 merged, not live | The owner's go (G1-27·DA) | Provider gap: cloud executors wait for it in production |
| Apps in the shell (G2-10) | DA | `spec/app-catalog/v1`, `spec/app-launch/v1`, `spec/lifecycle/v2` | Real-provider acceptance | Exists |

## 5. The probes (`probes.json`)

Both are **defined, not run**. On the baseline their providers don't exist, so a run could
only confirm absence, which the source already shows; and the stack needed (MAS, the shell,
the ledger, the marketplace and a capturing upstream) is larger than a local disposable stack
on this Mac allows today (about 5 GiB free). Each runs on an isolated stack (AWS staging or a
local disposable one), never production and never the ASUS, as soon as its providers land.

**Q1: which credential and account ID do the catalog, grants, hiring and the wallet accept
for a MAS principal?** Two disposable people, A and B, each signed in through the real Matrix
app sign-in (not an admin-minted token), with their default agents. Each leg (wallet,
catalog, grants, hiring, purchase) is called with A's native bearer and must answer for
A's `atum.principals.id`, the ID in every response and ledger entry. The wrong-principal
negatives: B's bearer never sees A's data; a principal, customer or agent ID supplied by the
client is ignored or refused; an agent executor's Matrix token, an expired token, a browser
client's token on a native route and the operator token are refused; A's bearer naming B's
agent is `404`. Predicted on the baseline: **fail, provider absent**, for every leg.
It blocks only G2-01, G2-04, G2-05 and G2-13·CM.

**Q4: is protected training bound to the verified agent and task?** A disposable person with
two agents, X (trained with a protected skill whose body holds a canary) and Y (not), and a
second person B; a capturing upstream records the bytes the gateway sends. Positive: X's
request in its conversation, with that conversation's opaque task reference, reaches the
upstream with the canary exactly once, as a leading, byte-stable prefix counted in the hold.
Wrong-principal and wrong-binding negatives: Y presenting X's task reference; B presenting it;
a client header naming X from Y's runtime; the reference after the entitlement is revoked or
expired; a clone of X; the reference replayed in another conversation; no reference where one
is required: each fails closed, and the canary never reaches the upstream, the client, a
transcript, a log or a cache. Renaming X keeps its training. Predicted on the baseline:
**fail** (one global file, no per-agent grant). It blocks only offering G2-04 and G2-05.

## 6. Conformance

`contract.json` gives each document's schema; `pnpm verify:g8-p0-contracts` checks them,
with a few rejected examples in `fixtures/` to show the schemas bite.
