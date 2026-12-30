import { fields, machineUserToken, nested, OpenCloudPrivateError, rpc, stringField, text, type OpenCloudPrivateConfig } from './opencloud-private.ts';
import { reference } from './opencloud-workspace.ts';

export const PERSONAL_DIRECTORIES = ['Brain', 'Projects', 'Inbox'] as const;

export type PersonalLayoutStatus = 'ok' | 'legacy_layout' | 'invalid';

export interface PersonalLayoutInspection {
  status: PersonalLayoutStatus;
  rootListing: string;
  rootEntries?: number;
}

const LIST_MAX_BYTES = 16 * 1024 * 1024;

function parseSpaceId(spaceId: string): [string, string] | null {
  const parts = spaceId.split('$');
  if (parts.length !== 2 || parts.some(part => !part || /[\x00-\x20/\\]/u.test(part))) return null;
  return parts as [string, string];
}

function expectedChildren(parent: string): string[] {
  const prefix = parent ? `${parent}/` : '';
  return PERSONAL_DIRECTORIES.filter(path => path.startsWith(prefix))
    .map(path => path.slice(prefix.length)).filter(path => path && !path.includes('/')).sort();
}

/** Native CS3 mkdir, reconciled by Stat; never writes starter files or moves legacy data.
 * Called before publishing a new mapping, and on replay of an existing provisioning event.
 * Empty categories have no placeholder files and contribute no document results.
 */
export async function provisionPersonalLayout(config: OpenCloudPrivateConfig,
  owner: { userId: string; spaceId: string }, guard: () => Promise<void>) {
  const parts = parseSpaceId(owner.spaceId);
  if (!parts) throw Error('personal_space_invalid');
  const [storage, space] = parts;
  const root = { storage, space, opaque: space };
  await guard();
  const token = await machineUserToken(config, owner.userId);
  for (const path of PERSONAL_DIRECTORIES) {
    const ref = reference(root, path);
    const inspect = async () => {
      const result = await rpc(config, 'Stat', stringField(2, ref), token);
      const code = Number(nested(result, 1).get(1));
      if (code === 6) return false;
      if (code !== 1) throw Error('personal_layout_stat_failed');
      const info = nested(result, 3), id = nested(info, 3);
      if (info.get(2) !== 2 || text(id, 1) !== storage || !['', space].includes(id.has(3) ? text(id, 3) : '') ||
          text(nested(info, 11), 2) !== owner.userId) throw Error('personal_layout_folder_invalid');
      return true;
    };
    if (await inspect()) continue;
    await guard();
    await rpc(config, 'CreateContainer', stringField(2, ref), token);
    if (!await inspect()) throw Error('personal_layout_create_failed');
  }
}

/** Fresh enrollment contains only the declared empty containers, never starter files. */
export function isInitialPersonalListing(parent: string, entries: readonly { name: string; type: number }[]): boolean {
  const expected = expectedChildren(parent);
  return entries.every(entry => entry.type === 2) &&
    JSON.stringify(entries.map(entry => entry.name).sort()) === JSON.stringify(expected);
}

/** Existing-account superset check: every declared child container exists once as a directory. */
export function hasRequiredPersonalDirectories(parent: string, entries: readonly { name: string; type: number }[]): boolean {
  return expectedChildren(parent).every(name => {
    const matches = entries.filter(entry => entry.name === name);
    return matches.length === 1 && matches[0]!.type === 2;
  });
}

/** Fresh enrollment requires 'ok'; existing accounts pass 'legacy_layout' only when explicitly opted in. */
export function isPersonalLayoutAllowed(status: PersonalLayoutStatus, allowLegacy = false): boolean {
  return status === 'ok' || (allowLegacy && status === 'legacy_layout');
}

/** Read-only layout inspector through native CS3:
 * - 'ok': exact fresh 3-folder empty layout (Brain, Projects, Inbox, all empty);
 * - 'legacy_layout': superset containing all declared directories as containers plus extra legacy/user entries;
 * - 'invalid': missing required directory, file collision, invalid space ID, or CS3 error.
 */
export async function inspectPersonalLayout(config: OpenCloudPrivateConfig, spaceId: string, token: string): Promise<PersonalLayoutInspection> {
  const parts = parseSpaceId(spaceId);
  if (!parts) return { status: 'invalid', rootListing: 'invalid_space_id' };
  const [storage, space] = parts;
  const root = { storage, space, opaque: space };
  let exact = true;
  let rootListing = 'ok';
  let rootEntries: number | undefined;
  for (const parent of ['', ...PERSONAL_DIRECTORIES]) {
    let entries: { name: string; type: number }[];
    try {
      const response = await rpc(config, 'ListContainer', stringField(2, reference(root, parent || undefined)), token, LIST_MAX_BYTES);
      const code = Number(nested(response, 1).get(1));
      if (code !== 1) {
        if (parent === '') return { status: 'invalid', rootListing: `status ${code}` };
        return { status: 'invalid', rootListing, rootEntries };
      }
      const infos = response.get(-3) as Buffer[] | undefined ?? [];
      if (parent === '') rootEntries = infos.length;
      entries = infos.map(bytes => {
        const info = fields(bytes);
        const name = info.has(16) ? text(info, 16) : text(info, 8).split('/').filter(Boolean).pop() ?? '';
        return { name, type: Number(info.get(2)) };
      });
    } catch (error) {
      if (error instanceof OpenCloudPrivateError) {
        if (parent === '') return { status: 'invalid', rootListing: error.message };
        return { status: 'invalid', rootListing, rootEntries };
      }
      throw error;
    }
    if (!hasRequiredPersonalDirectories(parent, entries)) return { status: 'invalid', rootListing, rootEntries };
    if (!isInitialPersonalListing(parent, entries)) exact = false;
  }
  return { status: exact ? 'ok' : 'legacy_layout', rootListing, rootEntries };
}

export async function classifyPersonalLayout(config: OpenCloudPrivateConfig, spaceId: string, token: string): Promise<PersonalLayoutStatus> {
  return (await inspectPersonalLayout(config, spaceId, token)).status;
}

/** Read-only enrollment proof of all categories and empty leaves through native CS3. */
export async function verifyInitialPersonalLayout(config: OpenCloudPrivateConfig, spaceId: string, token: string): Promise<boolean> {
  return (await classifyPersonalLayout(config, spaceId, token)) === 'ok';
}
