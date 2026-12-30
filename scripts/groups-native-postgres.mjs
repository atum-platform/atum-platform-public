/** Disposable real PG17 proof; defaults through 0200, no hosted service. */
import { execFileSync, spawn } from 'node:child_process';
import { existsSync, mkdtempSync, readdirSync, readFileSync, writeFileSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { createServer } from 'node:net';

export async function startGroupsPostgres({
  platform = process.cwd(),
  pgBin = '/opt/homebrew/opt/postgresql@17/bin',
  maximum = 200,
} = {}) {
  for (const executable of ['initdb', 'pg_ctl', 'psql']) {
    if (!existsSync(join(pgBin, executable))) throw new Error(`groups_pg17_missing:${executable}`);
  }
  if (!Number.isInteger(maximum) || maximum < 1 || maximum > 9999) throw new Error('groups_pg17_invalid_maximum');
  const server = createServer();
  await new Promise((resolve, reject) => server.once('error', reject).listen(0, '127.0.0.1', resolve));
  const port = server.address().port;
  await new Promise(resolve => server.close(resolve));
  const root = mkdtempSync(join(tmpdir(), 'atum-groups-pg-'));
  const data = join(root, 'data');
  const env = { ...process.env, LC_ALL: 'C' };
  const command = (bin, args, input) => execFileSync(join(pgBin, bin), args, {
    env, encoding: 'utf8', input, stdio: ['pipe', 'pipe', 'pipe'], maxBuffer: 8 * 1024 * 1024
  });
  const psql = ['-X', '-q', '-At', '-h', '127.0.0.1', '-p', String(port), '-U', 'postgres', '-d', 'postgres', '-v', 'ON_ERROR_STOP=1'];
  let started = false;
  const close = () => {
    if (started) { command('pg_ctl', ['-D', data, '-m', 'immediate', 'stop']); started = false; }
    rmSync(root, { recursive: true, force: true });
  };
  try {
    command('initdb', ['-D', data, '-A', 'trust', '--no-locale', '-E', 'UTF8', '-U', 'postgres']);
    command('pg_ctl', ['-D', data, '-l', join(root, 'postgres.log'), '-o', `-h 127.0.0.1 -p ${port} -c timezone=UTC`, '-w', 'start']);
    started = true;
    command('psql', [...psql, '-f', join(platform, 'scripts/cloud-native-bootstrap.sql')]);
    const migrations = readdirSync(join(platform, 'supabase/migrations'))
      .filter(name => /^\d{4}_.+\.sql$/.test(name) && Number(name.slice(0, 4)) <= maximum)
      .sort();
    for (const name of migrations) {
      let migration = join(platform, 'supabase/migrations', name);
      if (name.startsWith('0013_')) {
        const original = readFileSync(migration, 'utf8');
        migration = join(root, '0013.sql');
        writeFileSync(migration, original.replace(/^create extension if not exists pg_net .*\n/gm, '').replace(/^create extension if not exists pg_cron;\n/gm, ''));
      }
      try { command('psql', [...psql, '-1', '-f', migration]); }
      catch (error) { throw new Error(`groups_replay_failed:${name}\n${error.stderr?.toString() ?? ''}`); }
    }
    return {
      root, port, migrations: migrations.length, close,
      sql: source => command('psql', psql, source).trim(),
      file: file => command('psql', [...psql, '-f', join(platform, file)]),
      transactionFile: file => command('psql', [...psql, '-1', '-f', join(platform, file)]),
      asyncSql: source => new Promise((resolve, reject) => {
        const child = spawn(join(pgBin, 'psql'), psql, { env, stdio: ['pipe', 'pipe', 'pipe'] });
        let out = '', err = '';
        child.stdout.on('data', bytes => { out += bytes; });
        child.stderr.on('data', bytes => { err += bytes; });
        child.once('error', reject);
        child.once('exit', code => code === 0 ? resolve(out.trim()) : reject(new Error(err)));
        child.stdin.end(source);
      })
    };
  } catch (error) { close(); throw error; }
}
