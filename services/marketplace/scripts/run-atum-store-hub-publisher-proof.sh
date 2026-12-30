#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../../.." && pwd)"
# Commerce CI installs Marketplace only. The proof exercises the real Shell
# handler too; give its runtime imports the same disposable package boundary as
# prove-store-cloud-guard.sh, without changing workspace manifests or installs.
hub_proof_deps="$(mktemp -d "${TMPDIR:-/tmp}/atum-store-hub-deps.XXXXXX")"
trap 'rm -rf -- "$hub_proof_deps"' EXIT
node - "$hub_proof_deps" <<'JS'
const { writeFileSync } = require('node:fs');
const { join } = require('node:path');
const [directory] = process.argv.slice(2);
writeFileSync(join(directory, 'package.json'), JSON.stringify({ private: true, dependencies: {
  'openid-client': '6.8.8',
} }));
// Bind this real revision even if a developer's Marketplace node_modules links
// an older protocol package from another checkout.
writeFileSync(join(directory, 'tsconfig.json'), JSON.stringify({ compilerOptions: {
  paths: { '@atum/protocol': [join(directory, 'node_modules/@atum/protocol')] },
} }));
JS
bun install --cwd "$hub_proof_deps" --ignore-scripts --no-progress >/dev/null
mkdir -p "$hub_proof_deps/node_modules/@atum"
ln -s "$root/packages/protocol" "$hub_proof_deps/node_modules/@atum/protocol"
cd "$root"
NODE_PATH="$hub_proof_deps/node_modules${NODE_PATH:+:$NODE_PATH}" \
  bun --tsconfig-override "$hub_proof_deps/tsconfig.json" \
    services/marketplace/packages/api/src/scripts/__tests__/publish-atum-store-hub.postgres.integration.ts
