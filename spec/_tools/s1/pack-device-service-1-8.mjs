// Device service 1.8: the optional `power` block of the Mac's Hello (Mac choice, owner 2026-12-03). Author only this additive
// successor; 1.7 and every inherited fixture stay immutable. `power.keepAwake` says whether the Mac keeps itself awake (its own
// keep-awake setting). Absent means "not reported". The platform stores the fact (atum.work-route/1.5 `work_power_report`) and
// ranks Automatic with it; a Mac that never reports it keeps working (a desktop-class Mac stays tier 0, a laptop tier 2).
import assert from 'node:assert/strict';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { additiveProblems } from './additivity.mjs';
import { json, packDigest } from './lib.mjs';

const baseDir = 'spec/device-service/v1.7';
const dir = 'spec/device-service/v1.8';
const base = JSON.parse(readFileSync(`${baseDir}/contract.json`, 'utf8'));
const contract = structuredClone(base);
contract.version = '1.8';
contract.base = {
  contract: 'atum.device-service/1.7', path: baseDir,
  sha256: readFileSync(`${baseDir}/PINNED-SHA256`, 'utf8').trim(),
  rule: 'additive; inherited fixtures preserved byte for byte',
};
const files = new Map(base.pack_files.filter(file => file.startsWith('fixtures/'))
  .map(file => [file, readFileSync(`${baseDir}/${file}`)]));

contract.types.hello_power = { type: 'object', required: { keepAwake: { type: 'boolean' } } };
contract.types.hello.optional = { ...(contract.types.hello.optional ?? {}), power: { ref: 'hello_power' } };

const hello = JSON.parse(files.get('fixtures/hello.frame.json'));
const add = (file, message, value, expect, violation) => {
  files.set(file, Buffer.from(json(value)));
  contract.fixtures.push({ file, message, expect, ...expect === 'reject' ? { violation } : {} });
};
const withPower = power => ({ ...hello, body: { ...hello.body, power } });
add('fixtures/hello-power-on.frame.json', 'frame.Hello', withPower({ keepAwake: true }), 'accept');
add('fixtures/hello-power-off.frame.json', 'frame.Hello', withPower({ keepAwake: false }), 'accept');
add('fixtures/hello-power-empty.frame.json', 'frame.Hello', withPower({}), 'reject', 'missing');
add('fixtures/hello-power-string.frame.json', 'frame.Hello', withPower({ keepAwake: 'yes' }), 'reject', 'type');
add('fixtures/hello-power-extra.frame.json', 'frame.Hello', withPower({ keepAwake: true, onBattery: false }), 'reject', 'unknown_field');

assert.deepEqual(additiveProblems(base, contract), []);
files.set('README.md', Buffer.from(`# Device service 1.8

Adds the optional \`power\` block to the Mac's \`Hello\` (\`frame.Hello\`, \`body.power\`): \`{keepAwake: boolean}\`, closed. It says whether the Mac keeps itself
awake (the Mac's own keep-awake setting; on by default there). The Mac re-sends Hello on every reconnect and a change of the setting forces a reconnect, so the
fact stays fresh without a new message type. Absent means "not reported": a 1.7 Mac keeps working and the platform treats it as a desktop-class Mac with keep-awake
not reported off, or a laptop with it off (spec/work-route/v1.5, the Automatic ranking). The block carries no identity, no secret and no content. The platform
stores the fact through the signed-in owner's own Work operation \`work_power_report\`. Versions 1.3 to 1.7 and every inherited fixture remain immutable.
The inherited frame profile stays 1.2.
`));
contract.pack_files = [...files.keys(), 'contract.json'].sort();
files.set('contract.json', Buffer.from(json(contract)));
files.set('PINNED-SHA256', Buffer.from(packDigest([...files].sort(([a], [b]) => Buffer.compare(Buffer.from(a), Buffer.from(b)))) + '\n'));
mkdirSync(`${dir}/fixtures`, { recursive: true });
for (const [file, bytes] of files) {
  if (process.argv.includes('--check')) assert.deepEqual(readFileSync(`${dir}/${file}`), bytes, file);
  else writeFileSync(`${dir}/${file}`, bytes);
}
