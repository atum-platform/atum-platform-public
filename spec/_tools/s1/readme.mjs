// Render a pack's README.md from its builder output. The prose is fixed per contract_id; the
// message/fixture tables are generated so they never drift from contract.json.

const INTROS = {
  "atum.cloud-answering": {
    title: "`atum.cloud-answering/1`: per-agent answering mode, local fences, origin assertion and request digest v2",
    summary: [
      "This pack freezes the wire shapes for **where an agent answers** and for **proving which Mac a message was typed at**. It is part of C0 of the \"one agent everywhere\" plan (S1 build plan \u00a73.1, \u00a73.2): the shapes six workstreams build against, with no route, migration or service of its own.",
      "An agent answers either `local` (today's behaviour: a Mac holds the lease) or `cloud` (the hosted brain). Switching to `cloud` fences the five local-only entry points so a Mac can no longer lease, claim or begin for that agent; the shared `_selected` functions are never touched, so the six live agents and the default assistant keep working. A turn also carries a signed **origin assertion** inside the owner's encrypted message, binding it to the device service's identity key and to the Matrix device fingerprint, and a **request digest v2** over the whole canonical content.",
    ],
    sections: [
      ["Answering mode and the local fences (\u00a73.1)", [
        "`answering_mode` is `local` or `cloud` per agent. The owner sets it at `POST /api/matrix/v1/agents/{agentPrincipal}/answering` with `{mode, expectedMode}`; `cloud` needs an active trusted cloud enrollment, and `local` is allowed only when no queue item is `taken`.",
        "Guards are added to exactly the five local-only public entry points (`local_entry_points`). In `cloud` mode a lease returns the unchanged `{held:false, reason:'not_eligible'}`, and a claim or begin raises `matrix_denied` with detail `cloud_answering`. The cloud path and the shared `_selected` functions are byte-identical to 0168. `local_fence.facts` fixtures pin exactly these outcomes.",
      ]],
      ["Origin assertion and request digest v2 (\u00a73.2)", [
        "The assertion travels inline in the owner's Megolm-encrypted `m.room.message` content under `io.atum.origin`. It is signed with the device service's identity key (ES256) over `atum.origin.v1\\u0000` plus the canonical assertion without `sig`. `assertionHash` is the unpadded base64url SHA-256 of those signed bytes.",
        "Request digest v2 covers the whole content minus its top-level `io.atum.origin` key, canonicalized with the one platform `canonicalJson`. `dg` is its base64url SHA-256; the DA `requestHash` is the same bytes as 64 lowercase hex characters, so the 0168 regex still holds. The `digest.vectors` file carries worked v2 and v1 examples; `origin.case` fixtures pin the controller's seven-step verification order and every refusal.",
      ]],
    ],
  },
  "atum.device-service": {
    title: "`atum.device-service/1`: enrollment, controller keys, envelopes, messages, timings and ledger states",
    summary: [
      "This pack freezes the protocol between a Mac's **device service** and the cloud controller's **device hub** (S1 build plan \u00a73.3), plus the DA enrollment registry and controller signing keys. It is C0 data only: shapes, signing rules, timings, the admission order, and the ledger and connection state machines.",
      "A Mac dials out over `wss://devices.atumplatform.com/v1` (dev builds may use an SSM port-forward to `ws://127.0.0.1:<port>`). Device keys are **P-256 in the Secure Enclave** (a deliberate departure from the plan's Ed25519, which the Secure Enclave does not support); the controller key is **Ed25519**. Every frame is a signed envelope, and every `Execute` passes a ten-step admission order on the device before anything runs.",
    ],
    sections: [
      ["Envelopes and signing", [
        "An envelope is `{v:1, type, body, kid, sig}`. The signed bytes are `utf8(\"atum.device-service.v1\\u0000\" + type + \"\\u0000\") || utf8(canonicalJson(body))`. Devices sign ES256 (P-256, SHA-256) as IEEE P1363 `r||s`, 64 bytes, unpadded base64url; the controller signs Ed25519. A key ID is the unpadded base64url SHA-256 of the SPKI DER. The `signing.signers` map says which key signs each type.",
        "`helloHash`, `commandHash` and `approvalHash` are the base64url SHA-256 of those same signed bytes. `vectors.hashes`, `vectors.signatures` and `vectors.canonical` are worked examples; `public-keys.json` holds the public halves of the throwaway test keys that sign every fixture (the private halves are never published).",
      ]],
      ["Keys, enrollment and rotation", [
        "The `identity` key (`.privateKeyUsage`) signs Hello, receipts and origin assertions; the `approval` key (`.privateKeyUsage + .userPresence`) signs enrollment, rotation, approvals and standing grants. `EnrollDevice` is double-signed (identity and approval); a rotation is triple-signed and must carry a `previousApproval` signature by the stored approval key. DA verifies the chain in route code with `crypto.verify('sha256', \u2026, {dsaEncoding:'ieee-p1363'})`. The `case.enroll` fixtures pin first enrollment, rotation and every refusal (wrong owner, unauthorized rotation, epoch skip, conflict).",
      ]],
      ["Admission order and timings", [
        "On every `Execute` the device runs the ten-step order (controller key pinned and signature valid; connection current; epochs current; grant live; strictly increasing `seq`; unseen `commandId`; `argsHash` matches; within `admitBy` on a monotonic clock with \u00b130 s skew; `origin_not_mine` bound to the local origin log; effect classified and approved if protected). Any failure yields a `refused` Receipt with the ledger at `not_started`. The `case.execute`, `case.grant`, `case.renew`, `case.revoke` and `case.approval` fixtures assert the accepted paths as invariants and carry a refusal for every `Refusal` reason. Timings (admission 15 s, approval 60 s one-use, heartbeat 5 s, authority window 15 s, dedupe 7 days) are in `parameters`.",
      ]],
    ],
  },
  "atum.agent-home": {
    title: "`atum.agent-home/1`: the agent queue, home pointer, status outbox, S3 layout and hydration allowlist",
    summary: [
      "This pack freezes the controller `agent` resource (S1 build plan \u00a73.5): the per-agent FIFO queue, the durable home generation pointer, the status outbox, the S3 object layout, the home manifest and the hydration allowlist. DA (WS-1) provides it; the cloud brain (WS-2) consumes it. C0 data only.",
      "One writer, one queue per agent. `commit` runs the pointer update, its history, the outbox row and the invocation `complete` **in one transaction**, fenced by the lease term and the expected home generation; a stale controller is refused with `stale_term` or `stale_generation`. Every outcome publishes something, so a turn never ends in silence.",
    ],
    sections: [
      ["The queue and the home", [
        "`enqueue` is idempotent on the queue's unique keys (`(agent, room, event)`, `(agent, occurrence)`, `(agent, parent, waitDevice)`). `take` returns the oldest queued item and the `stale` seqs of items a prior generation took; `dispatched`, `release`, `commit`, `learn` and `abandon` move it through the `queue_item` machine. `commit` and `learn` advance the pointer by exactly one generation (`expectedGeneration + 1`), the pack's two arithmetic invariants.",
        "Queue limits are 100 live items per agent and 200 per owner (`queue_full`). `abandon` of a dispatched item completes as `uncertain` (a reservation exists); a pre-dispatch item is dropped. Both write a status outbox row.",
      ]],
      ["S3 layout and sealing", [
        "Home bytes, manifests and sealed outbox bodies live in `atum-agent-homes-<account>`, versioned, no delete. Blobs are content-addressed so unchanged files deduplicate. Each object is AES-256-GCM-sealed under a per-agent HKDF subkey of the workload key, with the object kind and plaintext SHA-256 as associated data (see `s3.sealing`). Prompt content never lands in DA.",
      ]],
      ["The home manifest and hydration", [
        "The manifest separates `hermes/` (written by the sandbox, untrusted) from `controller/` (written only by the controller, never hydrated). On hydrate the allowlist admits only `state.db`, the other Hermes `*.db` stores, `SOUL.md`, `memories/**`, the agent's own `skills/**` and `cron/jobs.json`; everything else \u2014 `config.yaml`, `.env`, `auth.json`, `plugins/`, sidecars, non-regular files, anything outside the list \u2014 is denied. The `hydration.vectors` file is the worked decision table, caps 512 MiB / 20,000 files / 512-byte paths.",
      ]],
    ],
  },
  "atum.workspace-transactions": {
    title: "`atum.workspace-transactions/1`: the workspace grant, broker operations and transaction manifest",
    summary: [
      "This pack freezes how a cloud turn publishes files to Atum Drive (S1 build plan \u00a73.6): the owner's workspace grant, the controller's `ws_*` broker operations, and the transaction manifest. DA SQL and the Drive broker (WS-5p) provide it; the controller and the device (WS-5a) consume it. C0 data only.",
      "A task is a transaction, not a blind write. Every hydrated input is a read dependency; outputs are staged, dependencies re-checked, then placed conditionally. If any input changed, outputs are written as **siblings**, never overwrites. There is never a retry \u2014 `unknown` is terminal \u2014 and deletions and renames are proposed and reported, not applied.",
    ],
    sections: [
      ["The grant and the broker operations", [
        "The owner creates a grant at `POST /api/matrix/v1/cloud/workspaces {agentPrincipal}`; the broker runs CS3 `CreateContainer` in the owner's personal space under a label such as `/Agents/T`. Each use binds to the agent's live cloud lease, not a time window. `ws_manifest` is a bounded recursive list (5,000 entries, depth 16) that applies the engine exclusion list; `ws_read` is ETag-pinned; `ws_stage` is `if_not_exist`; `ws_commit` re-Stats every dependency and then places files or siblings. Writes to an excluded name are refused.",
      ]],
      ["Placement and the transaction manifest", [
        "The `placement.vectors` file is the worked decision table: `create` with no server file places; a server conflict or any changed input becomes a sibling named `\"<name> (T <yyyy-mm-dd> <task8>)<.ext>\"`; `replace` needs a matching base ETag. The `transaction.manifest` records the inputs (with their local dirty state and device revision), `inputManifestHash`, the outputs and their placement, proposed deletions, the dependency check and the result. The engine excludes `.atum/` from sync, so the manifest can be kept at `<ws>/.atum/tasks/<taskId>.json` as well as a controller artifact.",
      ]],
    ],
  },
};

const DIRECTION_LABELS = {
  owner_to_platform: "owner \u2192 DA", platform_to_owner: "DA \u2192 owner", platform_to_client: "DA \u2192 any caller",
  platform_to_local: "DA \u2192 local executor", controller_to_platform: "controller \u2192 DA", platform_to_controller: "DA \u2192 controller",
  local_to_platform: "local executor \u2192 DA",
  device_to_controller: "device \u2192 controller", controller_to_device: "controller \u2192 device", device_local: "device, local only",
  owner_device_to_controller: "owner device \u2192 controller (in the encrypted message)", controller_store: "controller \u2192 its own store",
  public: "public", conformance: "test vectors",
};

// The metadata bullets of a v1 pack (C0, 2026-10-04). A later version supplies its own `meta`.
const v1Meta = (c) => [
  `- **Row:** ${c.row}. Authored by the launch coordinator on 2026-10-04 as part of the one contracts PR (P-1).`,
  `- **Provider(s):** ${c.providers.join("; ")}.`,
  `- **Consumer(s):** ${c.consumers.join("; ")}.`,
  "- **Status:** unmerged v1 candidate; frozen only when merged. `contract.json` uses the checker's `frozen` enum for a pin-ready candidate, not evidence of merge or deployment. It defines wire shapes, states and rules; it builds no route, migration, service or host and changes nothing in production.",
  "- **Canonical JSON** is the one platform function, `packages/protocol/src/host-fs.ts` `canonicalJson` (NFC, sorted keys, no whitespace, safe integers). atum-app vendors this pack's fixtures with their pinned SHA under `packages/device-protocol/fixtures/<pack>/`.",
  "- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs`.",
];
const V1_MIGRATIONS_NOTE = "No SQL ships in C0; these numbers are reserved so the lanes do not collide. If another lane lands first, renumber at merge \u2014 the migrations are additive and independent.";

/** Register the README prose of a later version, keyed `<contract_id>/<version>`. */
export function registerIntro(key, intro) {
  if (INTROS[key]) throw new Error(`README prose for ${key} registered twice`);
  INTROS[key] = intro;
}

export function renderReadme(pack) {
  const c = pack.contract;
  const intro = INTROS[`${c.contract_id}/${c.version}`] ?? (c.version === 1 ? INTROS[c.contract_id] : undefined);
  if (!intro) throw new Error(`no README prose for ${c.contract_id}/${c.version}`);
  const lines = [];
  lines.push(`# ${intro.title}`, "");
  for (const line of (intro.meta ?? v1Meta)(c)) lines.push(line);
  lines.push("");
  for (const paragraph of intro.summary) lines.push(paragraph, "");

  for (const [heading, paragraphs] of intro.sections) {
    lines.push(`## ${heading}`, "");
    for (const paragraph of paragraphs) lines.push(paragraph, "");
  }

  if (c.routes) {
    lines.push("## Routes", "");
    lines.push("```", JSON.stringify(c.routes, null, 2), "```", "");
  }

  lines.push("## Messages", "");
  lines.push("| Message | Direction | Fixtures |", "|---|---|---|");
  const fixturesByMessage = new Map();
  for (const [file, entry] of Object.entries(pack.fixtures)) {
    const key = entry.message ?? `machine:${entry.machine}`;
    if (!fixturesByMessage.has(key)) fixturesByMessage.set(key, { accept: 0, reject: 0 });
    fixturesByMessage.get(key)[entry.expect] += 1;
  }
  for (const [name, message] of Object.entries(c.messages)) {
    const counts = fixturesByMessage.get(name) ?? { accept: 0, reject: 0 };
    const label = DIRECTION_LABELS[message.direction] ?? message.direction;
    lines.push(`| \`${name}\` | ${label} | ${counts.accept} accept, ${counts.reject} reject |`);
  }
  lines.push("");

  if (Object.keys(c.state_machines).length) {
    lines.push("## State machines", "");
    for (const [name, machine] of Object.entries(c.state_machines)) {
      lines.push(`- **\`${name}\`**: states ${machine.states.map((s) => `\`${s}\``).join(", ")}; terminal ${machine.terminal.map((s) => `\`${s}\``).join(", ") || "(none)"}.`);
    }
    lines.push("");
  }

  lines.push("## Parameters (frozen)", "");
  lines.push("```", JSON.stringify(c.parameters, null, 2), "```", "");

  if (c.migrations) {
    lines.push("## Reserved migration numbers", "");
    for (const [number, what] of Object.entries(c.migrations.reserved)) lines.push(`- **${number}** \u2014 ${what}.`);
    lines.push("", intro.migrationsNote ?? V1_MIGRATIONS_NOTE, "");
  }

  lines.push("## Conformance", "");
  lines.push("A provider or consumer proves conformance in its own tests by loading this pack's fixtures: every `accept` fixture is produced or accepted, and every `reject` fixture is refused with the violation category its `contract.json` entry names. The two checkers here prove only that the pack is self-consistent; they are not a harness for any service. The `*.case.json`, `*.facts.json` and `*.vectors.json` fixtures are typed conformance evidence, not wire payloads.");
  lines.push("");
  return lines.join("\n");
}
