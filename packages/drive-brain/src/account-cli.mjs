// Private provisioning seam: no token, user document or secret is accepted.
import { BrainAccounts } from './accounts.mjs';

const [operation, directory, domain, owner, ...rest] = process.argv.slice(2);
try {
  const options = {};
  for (let i = 0; i < rest.length; i += 1) {
    const flag = rest[i];
    if (flag === '--mode') {
      if (i + 1 >= rest.length) throw Error('mode_value_required');
      options.mode = rest[++i];
    } else if (flag === '--database-url-file') {
      if (i + 1 >= rest.length) throw Error('database_url_file_value_required');
      options.databaseUrlFile = rest[++i];
    } else {
      throw Error('unknown_flag');
    }
  }
  const registry = new BrainAccounts({ directory, domain });
  if (!['allocate', 'lookup'].includes(operation)) throw Error('operation_required');
  if (operation === 'lookup' && Object.keys(options).length > 0) throw Error('lookup_accepts_no_metadata');
  const result = operation === 'allocate'
    ? await registry.allocate(owner, options)
    : await registry.lookup(owner);
  if (!result) throw Error('brain_account_not_allocated');
  process.stdout.write(JSON.stringify(result) + '\n');
} catch { console.error('brain_account_allocation_failed'); process.exitCode = 1; }
