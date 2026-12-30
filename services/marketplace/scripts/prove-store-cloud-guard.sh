#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../../.." && pwd)"
# Resolve the Shell's runtime imports using the protocol already built by Commerce CI.
controller_proof_deps="$(mktemp -d "${TMPDIR:-/tmp}/atum-store-controller-deps.XXXXXX")"
trap 'rm -rf -- "$controller_proof_deps"' EXIT
node - "$controller_proof_deps" <<'JS'
const { writeFileSync } = require('node:fs');
const { join } = require('node:path');
const [directory] = process.argv.slice(2);
writeFileSync(join(directory, 'package.json'), JSON.stringify({ private: true, dependencies: {
  'openid-client': '6.8.8',
} }));
JS
bun install --cwd "$controller_proof_deps" --ignore-scripts --no-progress >/dev/null
mkdir -p "$controller_proof_deps/node_modules/@atum"
ln -s "$root/packages/protocol" "$controller_proof_deps/node_modules/@atum/protocol"
NODE_PATH="$controller_proof_deps/node_modules${NODE_PATH:+:$NODE_PATH}" bun "$root/services/marketplace/scripts/prove-store-cloud-guard.ts"
