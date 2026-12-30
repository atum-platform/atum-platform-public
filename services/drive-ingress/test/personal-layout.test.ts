import assert from 'node:assert/strict';
import test from 'node:test';
import {
  PERSONAL_DIRECTORIES,
  classifyPersonalLayout,
  hasRequiredPersonalDirectories,
  inspectPersonalLayout,
  isInitialPersonalListing,
  isPersonalLayoutAllowed,
  provisionPersonalLayout,
  verifyInitialPersonalLayout,
} from '../src/personal-layout.ts';
import { machineUserToken } from '../src/opencloud-private.ts';
import { fakeOpenCloud } from './fake-opencloud.ts';

test('declared personal layout seeds only Brain, Projects, and Inbox', () => {
  assert.deepEqual([...PERSONAL_DIRECTORIES], ['Brain', 'Projects', 'Inbox']);
});

test('fresh personal provisioning creates exactly the 3 top-level containers and replay creates nothing', async () => {
  const cloud = await fakeOpenCloud();
  try {
    const owner = { userId: cloud.userId, spaceId: `${cloud.storage}$${cloud.space}` };
    let guards = 0;
    const guard = async () => { guards++; };
    await provisionPersonalLayout(cloud.config, owner, guard);
    assert.equal(cloud.state.mkdirs, 3);
    assert.equal(cloud.state.puts, 0);
    for (const path of PERSONAL_DIRECTORIES) assert.equal(cloud.at(path)?.type, 2, path);
    assert.equal(cloud.at('Workspaces'), undefined);
    assert.equal(cloud.at('Brain/0. Inbox'), undefined);
    await provisionPersonalLayout(cloud.config, owner, guard);
    assert.equal(cloud.state.mkdirs, 3);
    assert.equal(cloud.state.puts, 0);
    assert.ok(guards > 1);
  } finally { await cloud.close(); }
});

test('personal provisioning is strictly additive on legacy spaces and preserves existing files and &/space paths', async () => {
  const cloud = await fakeOpenCloud();
  try {
    cloud.put('Agents/Luna/report.md', 'legacy');
    cloud.put('Brain/0. Inbox/note.md', 'legacy-inbox');
    cloud.put('Brain/1. Overview & Current State/overview.md', 'overview');
    cloud.put('Workspaces/Shared/brief.md', 'workspace');
    const owner = { userId: cloud.userId, spaceId: `${cloud.storage}$${cloud.space}` };
    let guards = 0;
    const guard = async () => { guards++; };
    await provisionPersonalLayout(cloud.config, owner, guard);
    // Brain already existed; only Projects and Inbox were created.
    assert.equal(cloud.state.mkdirs, 2);
    for (const path of PERSONAL_DIRECTORIES) assert.equal(cloud.at(path)?.type, 2, path);
    assert.equal(cloud.at('Agents/Luna/report.md')?.content.toString(), 'legacy');
    assert.equal(cloud.at('Brain/0. Inbox/note.md')?.content.toString(), 'legacy-inbox');
    assert.equal(cloud.at('Brain/1. Overview & Current State/overview.md')?.content.toString(), 'overview');
    assert.equal(cloud.at('Workspaces/Shared/brief.md')?.content.toString(), 'workspace');
    const created = cloud.state.mkdirs;
    await provisionPersonalLayout(cloud.config, owner, guard);
    assert.equal(cloud.state.mkdirs, created);
    assert.equal(cloud.state.puts, 0);
    assert.equal(cloud.state.moves, 0);
    assert.equal(cloud.state.deletes, 0);
    assert.ok(guards > 1);
  } finally { await cloud.close(); }
});

test('a file occupying a category refuses without replacing it', async () => {
  const cloud = await fakeOpenCloud();
  try {
    cloud.put('Brain', 'keep');
    await assert.rejects(provisionPersonalLayout(cloud.config,
      { userId: cloud.userId, spaceId: `${cloud.storage}$${cloud.space}` }, async () => {}), /folder_invalid/);
    assert.equal(cloud.at('Brain')?.content.toString(), 'keep');
  } finally { await cloud.close(); }
});

test('lost authority stops before creating folders', async () => {
  const cloud = await fakeOpenCloud();
  try {
    await assert.rejects(provisionPersonalLayout(cloud.config,
      { userId: cloud.userId, spaceId: `${cloud.storage}$${cloud.space}` }, async () => { throw Error('revoked'); }), /revoked/);
    assert.equal(cloud.state.mkdirs, 0);
  } finally { await cloud.close(); }
});

test('fresh enrollment verifies exactly the declared empty tree at every depth', () => {
  for (const parent of ['', ...PERSONAL_DIRECTORIES]) {
    const prefix = parent ? `${parent}/` : '';
    const entries = PERSONAL_DIRECTORIES.filter(path => path.startsWith(prefix))
      .map(path => path.slice(prefix.length)).filter(path => path && !path.includes('/'))
      .map(name => ({ name, type: 2 }));
    assert.equal(isInitialPersonalListing(parent, entries), true, parent);
    assert.equal(isInitialPersonalListing(parent, [...entries, { name: 'unexpected.txt', type: 1 }]), false);
    assert.equal(isInitialPersonalListing(parent, [...entries, { name: 'unexpected', type: 2 }]), false);
    if (entries.length) {
      assert.equal(isInitialPersonalListing(parent, entries.slice(1)), false);
      assert.equal(isInitialPersonalListing(parent, entries.map((entry, i) => ({ ...entry, type: i ? 2 : 1 }))), false);
      assert.equal(isInitialPersonalListing(parent, [...entries, entries[0]!]), false);
    }
  }
});

test('superset helper accepts all declared directories plus legacy entries and rejects missing, file, or duplicate entries', () => {
  const fresh = PERSONAL_DIRECTORIES.map(name => ({ name, type: 2 }));
  assert.equal(hasRequiredPersonalDirectories('', fresh), true);
  assert.equal(hasRequiredPersonalDirectories('', [
    ...fresh,
    { name: 'Workspaces', type: 2 },
    { name: 'Agents', type: 2 },
    { name: 'README.md', type: 1 },
  ]), true);
  assert.equal(hasRequiredPersonalDirectories('', fresh.slice(1)), false);
  assert.equal(hasRequiredPersonalDirectories('', fresh.map((entry, i) => ({ ...entry, type: i ? 2 : 1 }))), false);
  assert.equal(hasRequiredPersonalDirectories('', [...fresh, fresh[0]!]), false);
  assert.equal(hasRequiredPersonalDirectories('Brain', [{ name: '1. Overview & Current State', type: 2 }]), true);
});

test('native CS3 layout classifier distinguishes ok, legacy_layout, and invalid', async () => {
  const cloud = await fakeOpenCloud();
  try {
    const owner = { userId: cloud.userId, spaceId: `${cloud.storage}$${cloud.space}` };
    const token = await machineUserToken(cloud.config, owner.userId);
    // Unprovisioned root is invalid.
    assert.equal(await classifyPersonalLayout(cloud.config, owner.spaceId, token), 'invalid');
    assert.equal(await verifyInitialPersonalLayout(cloud.config, owner.spaceId, token), false);

    // Fresh 3-folder empty layout is ok.
    await provisionPersonalLayout(cloud.config, owner, async () => {});
    assert.equal(await classifyPersonalLayout(cloud.config, owner.spaceId, token), 'ok');
    assert.equal(await verifyInitialPersonalLayout(cloud.config, owner.spaceId, token), true);

    // Populated Brain/ is a valid superset (legacy_layout), not fresh enrollment.
    cloud.put('Brain/0. Inbox/note.md', 'existing');
    assert.equal(await classifyPersonalLayout(cloud.config, owner.spaceId, token), 'legacy_layout');
    assert.equal(await verifyInitialPersonalLayout(cloud.config, owner.spaceId, token), false);

    // Additional legacy root folders (Workspaces, Agents) remain legacy_layout.
    cloud.put('Agents/Luna/report.md', 'legacy');
    cloud.put('Workspaces/Shared/doc.md', 'legacy');
    assert.equal(await classifyPersonalLayout(cloud.config, owner.spaceId, token), 'legacy_layout');
    assert.equal(await verifyInitialPersonalLayout(cloud.config, owner.spaceId, token), false);

    // Missing a required directory becomes invalid.
    cloud.remove('Inbox');
    assert.equal(await classifyPersonalLayout(cloud.config, owner.spaceId, token), 'invalid');
    assert.equal(await verifyInitialPersonalLayout(cloud.config, owner.spaceId, token), false);

    // A file or symlink occupying a required directory is invalid.
    cloud.put('Inbox', 'file-not-folder');
    assert.equal(await classifyPersonalLayout(cloud.config, owner.spaceId, token), 'invalid');
    assert.equal(await verifyInitialPersonalLayout(cloud.config, owner.spaceId, token), false);
    cloud.remove('Inbox');
    cloud.put('Inbox', undefined, 4);
    assert.equal(await classifyPersonalLayout(cloud.config, owner.spaceId, token), 'invalid');
    assert.equal(await verifyInitialPersonalLayout(cloud.config, owner.spaceId, token), false);

    // Invalid spaceId or CS3 auth error is invalid.
    assert.deepEqual(await inspectPersonalLayout(cloud.config, 'malformed-space-id', token), {
      status: 'invalid',
      rootListing: 'invalid_space_id',
    });
    assert.equal(await classifyPersonalLayout(cloud.config, 'malformed-space-id', token), 'invalid');
    const authFail = await inspectPersonalLayout(cloud.config, owner.spaceId, 'wrong-token');
    assert.equal(authFail.status, 'invalid');
    assert.match(authFail.rootListing, /^(?:status \d+|cs3_\w+)$/);
    assert.equal(await classifyPersonalLayout(cloud.config, owner.spaceId, 'wrong-token'), 'invalid');
  } finally { await cloud.close(); }

  // CS3 transport error after gateway closes returns invalid rather than throwing.
  const closedCloud = await fakeOpenCloud();
  const closedOwner = { userId: closedCloud.userId, spaceId: `${closedCloud.storage}$${closedCloud.space}` };
  const closedToken = await machineUserToken(closedCloud.config, closedOwner.userId);
  await closedCloud.close();
  assert.deepEqual(await inspectPersonalLayout(closedCloud.config, closedOwner.spaceId, closedToken), {
    status: 'invalid',
    rootListing: 'cs3_transport',
  });
  assert.equal(await classifyPersonalLayout(closedCloud.config, closedOwner.spaceId, closedToken), 'invalid');
  assert.equal(await verifyInitialPersonalLayout(closedCloud.config, closedOwner.spaceId, closedToken), false);
});

test('layout acceptance gate keeps fresh enrollment strict and allows legacy_layout only when opted in', () => {
  assert.equal(isPersonalLayoutAllowed('ok'), true);
  assert.equal(isPersonalLayoutAllowed('ok', true), true);
  assert.equal(isPersonalLayoutAllowed('legacy_layout'), false);
  assert.equal(isPersonalLayoutAllowed('legacy_layout', false), false);
  assert.equal(isPersonalLayoutAllowed('legacy_layout', true), true);
  assert.equal(isPersonalLayoutAllowed('invalid'), false);
  assert.equal(isPersonalLayoutAllowed('invalid', true), false);
});
