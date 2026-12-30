// Frozen pack promotion gate. Uses the existing independent reference checkers;
// never regenerates signed fixtures or rewrites a published contract.
import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
const root = fileURLToPath(new URL('../../../', import.meta.url));
const dir = 'spec/device-service/v1.2';
const pack = JSON.parse(readFileSync(new URL('../../../spec/device-service/v1.2/contract.json', import.meta.url)));
const base = JSON.parse(readFileSync(new URL('../../../spec/device-service/v1.1/contract.json', import.meta.url)));
for (const file of base.pack_files.filter(f => f.startsWith('fixtures/'))) {
  const old = readFileSync(`${root}spec/device-service/v1.1/${file}`);
  if (!old.equals(readFileSync(`${root}${dir}/${file}`))) throw Error(`changed base fixture: ${file}`);
}
if (pack.status !== 'frozen') throw Error('pack must be frozen');
for (const [command, args] of [[process.execPath, ['spec/_tools/contract_pack.mjs', dir]], ['python3', ['spec/_tools/contract_pack.py', dir]]]) {
  const result = spawnSync(command, args, { cwd: root, stdio: 'inherit' });
  if (result.status !== 0) process.exit(result.status ?? 1);
}
