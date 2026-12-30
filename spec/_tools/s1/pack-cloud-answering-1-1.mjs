// atum.cloud-answering/1.1 — a text amendment to the merged, frozen atum.cloud-answering/1 for the
// 0.20 shave-down (owner decision D1, 2026-10-09/10: agent chats are plain Matrix rooms). The base
// pack is never edited: this version pins it and records how §3.2's origin verification reads a
// message in an unencrypted agent room. The wire assertion is unchanged, so there is no shape here.

const BASE_DIR = "spec/cloud-answering/v1";

const AMENDMENTS = [
  { id: "A1", sections: ["§3.2"], change: "in an unencrypted agent room the sender-verified, device and fingerprint steps are skipped; the registry binding, signature, digest, window and nonce still apply, and the Mac's own log of what it sent binds the event" },
];

export function buildCloudAnswering11({ base }) {
  const b = base(BASE_DIR);
  const baseContract = b.contract ?? JSON.parse(b.files.get("contract.json").toString("utf8"));
  if (baseContract.contract_id !== "atum.cloud-answering" || baseContract.version !== 1) throw new Error(`${BASE_DIR} is not atum.cloud-answering/1`);
  const contract = {
    contract_id: "atum.cloud-answering", version: "1.1", status: "frozen",
    base: { contract: "atum.cloud-answering/1", path: BASE_DIR, sha256: b.digest,
      rule: "text amendment: the base's types, messages, invariants, state machines and fixtures are this version's wire, unchanged" },
    row: "0.20 shave-down §2d (owner decision D1, 2026-10-09; owner, 2026-10-10)",
    amendments: AMENDMENTS,
    types: {}, directions: {}, messages: {}, invariants: [], state_machines: {},
  };
  return { dir: "spec/cloud-answering/v1.1", contract, fixtures: {}, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.cloud-answering/1.1\`: text amendment to \`atum.cloud-answering/1\` (no wire change)

- **Row:** ${c.row}. Authored on 2026-10-10 on the platform's 0.20 branch.
- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. That pack is merged and frozen and is not edited; this directory records its amendment beside it.
- **Wire: unchanged.** The origin assertion, its signing input, \`assertionHash\`, request digest v2 and every fixture are the base's. Whatever conforms to \`/1\` conforms to \`/1.1\`; the vendored copy and its pin need no re-pin.
- **Status:** unmerged 1.1 candidate; frozen when merged, and never edited after.
- **Checked by** \`pnpm verify:s1-contracts\` (both \`spec/_tools/contract_pack.*\` checkers). Authored and re-checked by \`spec/_tools/s1/author-packs.mjs\`.

## A1. §3.2 in an unencrypted agent room

From 0.20 an agent's chat is a plain Matrix room: the homeserver authenticates the sender, and there is no Megolm session, sending device or device fingerprint to compare. When the controller's own Matrix client read the owner's message as a plain \`m.room.message\` (never a claim inside the message), origin verification skips exactly three steps: the sender-verified check, the device match and the fingerprint match. The reader reports such a message as verified, with the stand-in sending device \`unencrypted\`.

Everything else in §3.2 still applies: the registry binding of the assertion's device service to the owner, the ES256 signature over \`atum.origin.v1\\u0000\` and the canonical assertion, the request digest v2 over the whole content, the ±300 s window and the single-use nonce. The Mac also keeps its own log of the events it sent, so an assertion copied onto another event is refused \`origin_not_mine\` there.

No downgrade: a plaintext event inside an encrypted room is still refused, and an encrypted message is verified exactly as \`/1\` says.

## What does not change

Everything else in the base: §3.1 answering mode and fences, every route, shape, parameter, state machine, error and fixture, and the reserved migration numbers. The amendment is also listed in \`contract.json\` \`amendments\`.
`;
}
