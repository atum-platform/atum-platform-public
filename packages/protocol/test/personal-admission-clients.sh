#!/bin/bash
# Optional local compatibility exercise. D and M are read-only Desktop and Mobile
# checkouts at the revisions documented for this fixture. Run from Platform root.
set -euo pipefail
: "${D:?Set D to the Desktop checkout}" "${M:?Set M to the Mobile checkout}"

git -C "$D" diff --exit-code main -- apps/desktop/electron/matrix/{agent-home-placement/contract-v25.ts,device/canonical.ts} packages/device-protocol/canonical.ts
D="$D" "$D/node_modules/.bin/tsx" -e '
const {AgentHomeOwnerPlacementSnapshotV25Schema: reader} = require(process.env.D + "/apps/desktop/electron/matrix/agent-home-placement/contract-v25.ts");
const read = path => JSON.parse(require("node:fs").readFileSync("spec/" + path + ".json", "utf8"));
for (const suffix of ["", ".v25"]) reader.parse(read("agent-home/v2.5/fixtures/owner.placement.snapshot" + suffix));
for (const name of ["host", "old-host", "unknown-host", "launch", "document", "publish", "admit"])
  require("node:assert").strictEqual(reader.safeParse(read("personal-admission/v1/fixtures/" + name)).success, false);
console.log("Desktop placement compatibility passed");'
git -C "$D" diff --exit-code main -- apps/desktop/electron/matrix/agent-home-placement/contract.ts
D="$D" "$D/node_modules/.bin/tsx" -e '
const { agentHomeSignedBytes } = require(process.env.D + "/apps/desktop/electron/matrix/agent-home-placement/contract.ts");
import("./packages/protocol/dist/esm/index.js").then(({PersonalEnvelopeSchema, canonicalJson}) => {
const read = path => JSON.parse(require("node:fs").readFileSync("spec/" + path + ".json", "utf8"));
const { presented, trusted } = read("agent-home/v2.5/fixtures/authority.work_admission.cloud-signer-on-mac");
const vector = name => read("personal-admission/v1/fixtures/" + name);
const meta = {...presented.meta, signer:"mac_executor", signerKeyId:trusted.pinnedSignerKeyId, deviceServiceId:trusted.placement.deviceServiceId};
for (const phase of ["launch", "document", "publish"]) {
  const body = PersonalEnvelopeSchema.parse({meta, fence:presented.fence, host:vector("host"), check:vector(phase)});
  const bytes = agentHomeSignedBytes("PersonalAdmissionV1", body);
  delete body.meta.signature;
  const canonical = Buffer.from("atum.agent-home/2.1\0PersonalAdmissionV1\0" + canonicalJson(body));
  require("node:assert").deepStrictEqual(bytes, canonical);
  console.log(JSON.stringify([body,bytes.toString("base64")]));
}})' | python3 -c '
import base64, json, sys
rows = list(map(json.loads, sys.stdin))
assert len(rows) == 3
for obj, encoded in rows:
    assert base64.b64decode(encoded) == b"atum.agent-home/2.1\0PersonalAdmissionV1\0" + json.dumps(obj, sort_keys=True, separators=(",",":")).encode()
print("Three signed inputs matched")
'

# Compile just the existing Foundation decoders without resolving app packages.
T=$(mktemp -d)
trap 'python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$T"' EXIT
git -C "$M" show main:ios/Sources/AtumExtensionCore/NativeAPI.swift | sed -n '1,182p' > "$T/Core.swift"
git -C "$M" show main:ios/Sources/AtumNativeAPI/AgentHome.swift | sed -n '1,333p;1225,$p' > "$T/Home.swift"
git -C "$M" show main:ios/Sources/AtumNativeAPI/MobileWorkContract.swift | sed -n '2,144p' > "$T/Work.swift"
swiftc -package-name Admission "$T"/*.swift packages/protocol/test/personal-admission.swift -o "$T/check"
"$T/check"
