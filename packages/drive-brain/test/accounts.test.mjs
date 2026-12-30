import test from 'node:test';
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { mkdtemp, readFile, rm, realpath, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { BrainAccounts } from '../src/accounts.mjs';

const run = promisify(execFile);
const accountCli = join(dirname(fileURLToPath(import.meta.url)), '../src/account-cli.mjs');

test('account allocation is stable, isolated, bounded and lookup never allocates', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'brain-accounts-')));
  try {
    const registry = new BrainAccounts({directory: root, domain:'brain.example', firstPort:32000,lastPort:32001});
    const a='00000000-0000-4000-8000-000000000001', b='00000000-0000-4000-8000-000000000002';
    assert.equal(await registry.lookup(a), null);
    const row = await registry.allocate(a);
    assert.deepEqual(Object.keys(row).sort(), ['endpoint', 'owner', 'port', 'publicUrl']);
    assert.deepEqual(await registry.allocate(a), row);
    assert.deepEqual(await registry.lookup(a), row);
    const other = await registry.allocate(b);
    assert.notEqual(row.port, other.port); assert.notEqual(row.endpoint, other.endpoint);
    await assert.rejects(registry.allocate('00000000-0000-4000-8000-000000000003'), /capacity/);
    await assert.rejects(registry.lookup('../foreign'), /uuid/);
    const changed = new BrainAccounts({directory:root,domain:'other.example'});
    await assert.rejects(changed.lookup(a), /conflict/);
  } finally { await rm(root,{recursive:true,force:true}); }
});

test('account allocation stores only non-secret metadata and never persists or emits Postgres credentials', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'brain-accounts-pg-')));
  try {
    const registry = new BrainAccounts({ directory: root, domain: 'brain.example', firstPort: 32010, lastPort: 32015 });
    const owner = '00000000-0000-4000-8000-000000000010';
    const dsnSecret = 'super-secret-pg-password-999';
    const dsn = `postgresql://gb_acct_1:${dsnSecret}@127.0.0.1:5432/gbrain_acct_1?sslmode=disable`;
    const dsnFile = `/run/credentials/atum-drive-brain@${owner}.service/database-url`;

    // Direct API must reject credentials / databaseUrl outright.
    await assert.rejects(
      registry.allocate(owner, { mode: 'postgres', databaseUrl: dsn }),
      /brain_allocation_config_invalid/,
    );
    await assert.rejects(
      registry.allocate(owner, { mode: 'postgres', databaseUrlFile: dsn }),
      /brain_allocation_config_invalid/,
    );
    await assert.rejects(
      registry.allocate(owner, { mode: 'postgres', databaseUrlFile: 'relative/path/database-url' }),
      /brain_allocation_config_invalid/,
    );
    await assert.rejects(
      registry.allocate(owner, { mode: 'pglite', databaseUrlFile: dsnFile }),
      /brain_allocation_config_invalid/,
    );

    const row = await registry.allocate(owner, { mode: 'postgres', databaseUrlFile: dsnFile });
    assert.equal(row.mode, 'postgres');
    assert.equal(row.databaseUrlFile, dsnFile);
    assert.equal('databaseUrl' in row, false);
    assert.deepEqual(await registry.allocate(owner, { mode: 'postgres', databaseUrlFile: dsnFile }), row);
    assert.deepEqual(await registry.lookup(owner), row);
    await assert.rejects(registry.allocate(owner, { mode: 'pglite' }), /conflict/);
    await assert.rejects(
      registry.allocate(owner, { mode: 'postgres', databaseUrlFile: '/run/credentials/other/database-url' }),
      /conflict/,
    );

    const onDisk = await readFile(join(root, `${owner}.json`), 'utf8');
    assert.equal(onDisk.includes(dsnSecret), false);
    assert.equal(onDisk.includes('postgresql://'), false);
    assert.equal(onDisk.includes('databaseUrl":'), false);

    // CLI accepts only non-secret --mode and --database-url-file metadata.
    const cliOwner = '00000000-0000-4000-8000-000000000013';
    const cliDsnFile = `/run/credentials/atum-drive-brain@${cliOwner}.service/database-url`;
    const { stdout: allocOut } = await run(process.execPath, [
      accountCli, 'allocate', root, 'brain.example', cliOwner,
      '--mode', 'postgres', '--database-url-file', cliDsnFile,
    ], { env: { ...process.env, GBRAIN_DATABASE_URL: dsn } });
    const parsed = JSON.parse(allocOut);
    assert.equal(parsed.owner, cliOwner);
    assert.equal(parsed.mode, 'postgres');
    assert.equal(parsed.databaseUrlFile, cliDsnFile);
    assert.equal('databaseUrl' in parsed, false);
    assert.equal(allocOut.includes(dsnSecret), false);
    assert.equal(allocOut.includes('postgresql://'), false);

    const { stdout: lookupOut } = await run(process.execPath, [
      accountCli, 'lookup', root, 'brain.example', cliOwner,
    ], { env: { ...process.env, GBRAIN_DATABASE_URL: dsn } });
    assert.deepEqual(JSON.parse(lookupOut), parsed);
    assert.equal(lookupOut.includes(dsnSecret), false);
    assert.equal(lookupOut.includes('postgresql://'), false);

    const cliOnDisk = await readFile(join(root, `${cliOwner}.json`), 'utf8');
    assert.equal(cliOnDisk.includes(dsnSecret), false);
    assert.equal(cliOnDisk.includes('postgresql://'), false);

    // CLI must reject removed credential-bearing flags (--database-url and --database-url-from-env).
    for (const badArgs of [
      ['--mode', 'postgres', '--database-url', dsn],
      ['--mode', 'postgres', '--database-url-from-env'],
    ]) {
      await assert.rejects(
        run(process.execPath, [
          accountCli, 'allocate', root, 'brain.example', '00000000-0000-4000-8000-000000000014', ...badArgs,
        ], { env: { ...process.env, GBRAIN_DATABASE_URL: dsn } }),
        err => err.code === 1
          && err.stderr.trim() === 'brain_account_allocation_failed'
          && !String(err.stdout ?? '').includes(dsnSecret)
          && !String(err.stderr ?? '').includes(dsnSecret),
      );
    }

    // Tampered legacy registry row embedding databaseUrl must be refused on lookup.
    const taintedOwner = '00000000-0000-4000-8000-000000000015';
    await writeFile(join(root, `${taintedOwner}.json`), JSON.stringify({
      owner: taintedOwner,
      publicUrl: `https://${taintedOwner}.brain.example`,
      endpoint: `https://${taintedOwner}.brain.example/mcp`,
      port: 32014,
      mode: 'postgres',
      databaseUrl: dsn,
    }));
    await assert.rejects(registry.lookup(taintedOwner), /brain_binding_conflict/);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('company entries survive personal allocation and are checked before skipping', async t => {
  const directory = await realpath(await mkdtemp(join(tmpdir(), 'company-accounts-')));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const id = n => '00000000-0000-4000-8000-00000000000' + n;
  const config = { directory, domain: 'brain.example' };
  const registry = new BrainAccounts(config);
  const file = n => join(directory, 'company-' + id(n) + '.json');
  const write = (n, port, patch = {}) => {
    const hostname = 'company-' + id(n) + '.' + config.domain;
    return writeFile(file(n), JSON.stringify({ company: id(n), port, hostname, publicUrl: 'https://' + hostname, ...patch }));
  };
  await write(1, 33000);
  await write(2, 33999);
  assert.equal((await registry.allocate(id(3))).port, 32000);
  await rm(file(1));
  assert.equal((await registry.allocate(id(4))).port, 32001);
  await assert.rejects(new BrainAccounts({...config, lastPort: 34000}).allocate(id(5)), /brain_binding_conflict/);
  for (const patch of [{ port: 32999 }, { port: 34000 }, { company: id(1) }, { hostname: 'other' }, { publicUrl: 'http://other' }]) {
    await write(2, 33001, patch);
    await assert.rejects(registry.allocate(id(5)), /brain_binding_conflict/);
  }
  await rm(file(2));
  await writeFile(join(directory, 'unknown.json'), '{}');
  await assert.rejects(registry.allocate(id(5)), /brain_owner_uuid_required/);
});
