// Case-preserving native Mac usernames. Author only this additive successor.
import assert from 'node:assert/strict';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { additiveProblems } from './additivity.mjs';
import { json, packDigest } from './lib.mjs';

const baseDir = 'spec/device-service/v1.5';
const dir = 'spec/device-service/v1.6';
const base = JSON.parse(readFileSync(`${baseDir}/contract.json`, 'utf8'));
const contract = structuredClone(base);
contract.version = '1.6';
contract.base = {
  contract: 'atum.device-service/1.5', path: baseDir,
  sha256: readFileSync(`${baseDir}/PINNED-SHA256`, 'utf8').trim(),
  rule: 'additive; inherited fixtures preserved byte for byte',
};
const files = new Map(base.pack_files.filter(file => file.startsWith('fixtures/'))
  .map(file => [file, readFileSync(`${baseDir}/${file}`)]));
const schemas = {
  'devices.ssh_enroll.request': contract.messages['devices.ssh_enroll.request'].schema.required.user,
  'devices.ssh_enroll.response': contract.messages['devices.ssh_enroll.response'].schema.required.nativeSsh.required.user,
  'devices.list_native.response': contract.messages['devices.list_native.response'].schema.required.deviceServices.items.optional.nativeSsh.required.user,
};
for (const schema of Object.values(schemas)) {
  const legacy = structuredClone(schema);
  for (const key of Object.keys(schema)) delete schema[key];
  schema.anyOf = [legacy, { type: 'string', min: 1, max: 32, pattern: '^[A-Za-z_][A-Za-z0-9_-]{0,31}$' }];
}
const sources = {
  'devices.ssh_enroll.request': 'fixtures/native-enroll-request.json',
  'devices.ssh_enroll.response': 'fixtures/native-enroll-response.json',
  'devices.list_native.response': 'fixtures/native-list-positive.json',
};
const cases = [
  ['uppercase', 'NM', true], ['mixed', 'Mac_User-9', true],
  ['lowercase', 'nm', true], ['underscore', '_NM', true],
  ['max-length', 'N' + 'm'.repeat(31), true],
  ['empty', '', false], ['too-long', 'N' + 'm'.repeat(32), false],
  ['leading-digit', '9NM', false], ['leading-option', '-NM', false],
  ['space', 'N M', false], ['slash', 'N/M', false], ['dot', 'N.M', false],
  ['unicode', 'NΜ', false], ['newline', 'NM\n', false],
  ['shell', 'NM;id', false],
];
for (const [message, source] of Object.entries(sources)) {
  for (const [name, user, accepted] of cases) {
    const value = JSON.parse(files.get(source));
    const target = message === 'devices.list_native.response' ? value.deviceServices[0].nativeSsh
      : message === 'devices.ssh_enroll.response' ? value.nativeSsh : value;
    assert.ok(target);
    target.user = user;
    const file = `fixtures/user-${message.split('.')[1]}-${message.endsWith('request') ? 'request' : 'response'}-${name}.json`;
    files.set(file, Buffer.from(json(value)));
    contract.fixtures.push({ file, message, expect: accepted ? 'accept' : 'reject',
      ...accepted ? {} : { violation: 'variant' } });
  }
}
assert.deepEqual(additiveProblems(base, contract), []);
files.set('README.md', Buffer.from('# Device service 1.6\n\nNative SSH usernames preserve exact case and accept ASCII [A-Za-z_][A-Za-z0-9_-]{0,31}, matching migration 0519. No case folding or whitespace trimming is permitted. Request enrollment, enrollment response and controller native-list response share this rule. Versions 1.3, 1.4 and 1.5 and every inherited fixture remain immutable. This additive successor retains the legacy schema branch and adds the case-preserving branch. The inherited frame profile stays 1.2.\n\nRelease validators consuming 1.6 before enabling uppercase enrollment in the authority. Validate positive and negative username fixtures in Python, Node and the consuming TypeScript interpreter.\n'));
contract.pack_files = [...files.keys(), 'contract.json'].sort();
files.set('contract.json', Buffer.from(json(contract)));
files.set('PINNED-SHA256', Buffer.from(packDigest([...files].sort(([a], [b]) => Buffer.compare(Buffer.from(a), Buffer.from(b)))) + '\n'));
mkdirSync(`${dir}/fixtures`, { recursive: true });
for (const [file, bytes] of files) {
  if (process.argv.includes('--check')) assert.deepEqual(readFileSync(`${dir}/${file}`), bytes, file);
  else writeFileSync(`${dir}/${file}`, bytes);
}
