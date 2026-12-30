// Release metadata authoring for the existing company Store pack. Shape/fixtures stay unchanged.
import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { execFileSync } from 'node:child_process';
const root = fileURLToPath(new URL('../../', import.meta.url));
const pack = new URL('./v1/', import.meta.url);
const contractPath = new URL('contract.json', pack);
const contract = JSON.parse(readFileSync(contractPath, 'utf8'));
const check = process.argv.includes('--check');
contract.protocol_release = '0.8.3';
const authored = JSON.stringify(contract, null, 2) + '\n';
if (check) {
  if (readFileSync(contractPath, 'utf8') !== authored) throw new Error('company Store release metadata drift');
} else writeFileSync(contractPath, authored);
// Reuse the canonical repo digest implementation and declared manifest order.
const digest = execFileSync(process.execPath, ['spec/_tools/contract_pack.mjs', '--print-digest', 'spec/company-store/v1'], { cwd: root, encoding: 'utf8' });
const pin = new URL('PINNED-SHA256', pack);
if (check) {
  if (readFileSync(pin, 'utf8') !== digest) throw new Error('company Store release pin drift');
} else writeFileSync(pin, digest);
console.log('COMPANY_STORE_RELEASE_OK 0.8.3');
