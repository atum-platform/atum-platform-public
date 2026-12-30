#!/usr/bin/env node
// Thin wrapper over packages/local-brain's canonical GBrain fetcher & verifier.
// Keeps packages/drive-brain/pin.json (fenced by host/CI pin checks) and the
// `packages/drive-brain/.cache/gbrain/` cache path compatible without duplicating
// HTTP streaming or SHA-256 verification logic.
//
//   node packages/drive-brain/scripts/fetch-gbrain.mjs [--platform darwin-arm64|linux-x64] [--print-path]

import { chmod, readFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  cachedBinaryPath,
  fetchGbrain,
  verifyBinary,
} from '../../local-brain/scripts/fetch-gbrain.mjs';
import { platformKey } from '../../local-brain/src/pin.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const packageRoot = join(here, '..');
export const DRIVE_BRAIN_PIN_PATH = join(packageRoot, 'pin.json');
export { platformKey, verifyBinary as verifyPinnedBinary };

export async function readDriveBrainPinFile(pinPath = DRIVE_BRAIN_PIN_PATH) {
  return JSON.parse(await readFile(pinPath, 'utf8'));
}

export function cachedDriveBrainBinaryPath(pin, platform, cacheRoot = join(packageRoot, '.cache', 'gbrain')) {
  const asset = pin?.gbrain?.assets?.[platform];
  if (!asset) throw new Error(`packages/drive-brain/pin.json has no GBrain asset for ${platform}`);
  return join(cacheRoot, pin.gbrain.tag, asset.name);
}

export async function fetchDriveBrainGbrain({
  platform = platformKey(),
  pinPath = DRIVE_BRAIN_PIN_PATH,
  cacheRoot = process.env.GBRAIN_CACHE_DIR || join(packageRoot, '.cache', 'gbrain'),
  log = console.error,
} = {}) {
  const pin = await readDriveBrainPinFile(pinPath);
  const asset = pin?.gbrain?.assets?.[platform];
  if (!asset) throw new Error(`packages/drive-brain/pin.json has no GBrain asset for ${platform}`);
  const target = cachedDriveBrainBinaryPath(pin, platform, cacheRoot);
  const existing = await verifyBinary(target, asset);
  if (existing.ok) {
    await chmod(target, 0o755);
    log(`gbrain ${pin.gbrain.tag} (${platform}) already cached and verified: ${target}`);
    return target;
  }
  const canonicalTarget = cachedBinaryPath(pin, platform);
  const canonicalExisting = await verifyBinary(canonicalTarget, asset);
  if (canonicalExisting.ok) {
    await chmod(canonicalTarget, 0o755);
    log(`gbrain ${pin.gbrain.tag} (${platform}) already cached and verified: ${canonicalTarget}`);
    return canonicalTarget;
  }
  return fetchGbrain({ platform, log });
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const args = process.argv.slice(2);
  const platformIndex = args.indexOf('--platform');
  const platform = platformIndex >= 0 ? args[platformIndex + 1] : undefined;
  const cacheIndex = args.indexOf('--cache-dir');
  const cacheRoot = cacheIndex >= 0 ? args[cacheIndex + 1] : undefined;
  fetchDriveBrainGbrain({ platform, ...(cacheRoot ? { cacheRoot } : {}) })
    .then((binPath) => {
      if (args.includes('--print-path')) process.stdout.write(`${binPath}\n`);
    })
    .catch((error) => {
      console.error(error.message);
      process.exit(1);
    });
}
