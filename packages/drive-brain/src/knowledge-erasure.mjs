// Account-deletion knowledge erasure runtime (relocated from retired managed-brain per Astra P0 Guard #11).
// Owns ONLY private config validation, durable 0259 control reads/forgets, legacy journal withdrawal,
// and verified per-account directory removal; never starts an inference/recall engine.
import { lstat, realpath, readFile, rm } from 'node:fs/promises';
import { isAbsolute, join, resolve } from 'node:path';
import { BrainState, decideWithdrawal } from '../../local-brain/src/state.mjs';
import { isPrivateStat, readPrivateFileAsync } from './_helpers.mjs';
import { PostgresKnowledgeJournalBase } from './_pg-journal.mjs';
import { PostgresMemoryControl, ProviderError, principalId } from './privacy.mjs';

const invalid = () => new ProviderError('memory_configuration');
const privateStat = (st) => {
  if (!isPrivateStat(st)) throw invalid();
};
const databaseKey = (value) => {
  const url = new URL(value);
  if (!['postgres:', 'postgresql:'].includes(url.protocol) || !url.hostname || !url.username || !url.pathname.slice(1)) throw invalid();
  return `${url.hostname}:${url.port || '5432'}${url.pathname}`;
};

export async function readRuntimeConfig(path) {
  try {
    const raw = await readPrivateFileAsync(path, { maxBytes: 64 * 1024, errorFactory: invalid });
    const config = JSON.parse(raw);
    if (config.version !== 1 || !isAbsolute(config.root)
      || (config.binary !== undefined && !isAbsolute(config.binary))
      || !config.accounts || Array.isArray(config.accounts) || typeof config.accounts !== 'object'
      || (config.maxAccounts !== undefined && (!Number.isInteger(config.maxAccounts) || config.maxAccounts < 1 || config.maxAccounts > 8))) {
      throw invalid();
    }
    const used = new Set([databaseKey(config.controlDatabaseUrl)]);
    for (const [owner, account] of Object.entries(config.accounts)) {
      principalId(owner);
      const key = databaseKey(account?.databaseUrl);
      if (used.has(key)) throw invalid(); // control store and A/B can never share a DB
      used.add(key);
    }
    // Operator supplies a dedicated existing directory, never a user home.
    const st = await lstat(config.root); privateStat(st);
    if (!st.isDirectory() || await realpath(config.root) !== resolve(config.root)) throw invalid();
    return config;
  } catch { throw invalid(); } // never expose JSON/URL/credential parsing errors
}

async function accountDirectory(root, owner) {
  const path = join(root, principalId(owner));
  const st = await lstat(path); privateStat(st);
  if (!st.isDirectory() || await realpath(path) !== path) throw invalid();
  const marker = join(path, 'account.json');
  try {
    if (JSON.parse(await readFile(marker, 'utf8')).principal !== owner) throw invalid();
  } catch { throw invalid(); }
  return path;
}

export class ErasureJournal extends PostgresKnowledgeJournalBase {
  constructor({ principal, databaseUrl, postgresImpl }) {
    super({ principal, databaseUrl, postgresImpl });
  }
}

/** Journal withdrawal without starting/recreating any search engine. */
export async function withdrawForgottenJournal(journal, state) {
  try {
    const records = await journal.open();
    const brainState = new BrainState();
    for (const record of records) brainState.apply(record);
    const decision = decideWithdrawal(brainState, { operationId: state.withdrawalId,
      withdrawalId: state.withdrawalId, scope: { kind: 'account' }, reason: 'account_deleted', requestedAt: state.forgottenAt });
    if (decision.kind === 'invalid') throw new ProviderError('withdrawal_failed');
    if (decision.kind !== 'replay') await journal.append([decision.record]);
  } finally { await journal.close(); }
}

/**
 * Erasure-only runtime matching the `scripts/account-deletion/brain.mjs` contract:
 * supports `control.read(principal)`, `pool.setMemory(principal, 'forget')`, and `close()`.
 */
export async function createConfiguredRuntime(path, { controlFactory, journalFactory } = {}) {
  const config = await readRuntimeConfig(path);
  const control = controlFactory
    ? controlFactory({ databaseUrl: config.controlDatabaseUrl })
    : new PostgresMemoryControl({ databaseUrl: config.controlDatabaseUrl });
  await control.open();
  const binding = (owner) => {
    const account = config.accounts[principalId(owner)];
    if (!account) throw new ProviderError('memory_not_bound');
    return account;
  };
  const pool = {
    async setMemory(owner, action) {
      principalId(owner);
      if (action !== 'forget') throw new ProviderError('invalid_state');
      const state = await control.set(owner, 'forget');
      if (state.state !== 'forgotten') return state;
      try {
        const account = binding(owner);
        const journal = journalFactory
          ? journalFactory({ principal: owner, databaseUrl: account.databaseUrl })
          : new ErasureJournal({ principal: owner, databaseUrl: account.databaseUrl });
        await withdrawForgottenJournal(journal, state);
        let files = 'absent';
        try {
          const root = await accountDirectory(config.root, owner);
          await rm(root, { recursive: true }); files = 'removed';
        } catch (error) { if (error.code !== 'ENOENT') throw error; }
        return { ...state, cleanup: { status: 'partial', journal: 'withdrawn', files, database: 'retained' }, physicalPurge: 'not_proven' };
      } catch {
        return { ...state, cleanup: { status: 'pending' }, physicalPurge: 'not_proven' };
      }
    },
    async close() {},
  };
  return { control, pool, close: async () => { await pool.close(); await control.close(); } };
}
