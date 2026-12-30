import { arr, pages, part } from './http.mjs';
import { Pending, requireFact, uuid } from './operator.mjs';

async function list(storage, bucket, prefix, versionAware) {
  return pages('', async cursor => {
    const { data } = await storage(`/storage/v1/object/list-v2/${part(bucket)}`, { method: 'POST', body: {
      prefix, limit: 100, with_delimiter: false, ...(cursor && { cursor }),
      ...(versionAware ? { noncurrentVersions: 'include', deleteMarkers: 'include' } : {}),
    } });
    requireFact(arr(data.folders).length === 0 && typeof data.hasNext === 'boolean' &&
      (!data.hasNext || typeof data.nextCursor === 'string'), 'storage_listing_unverified');
    return { items: data.objects, next: data.hasNext ? data.nextCursor : null };
  });
}

export function storageEffect(storage) {
  return async ({ principal, scope }) => {
    const prefixes = arr(scope.prefixes);
    const legacy = scope.legacyAuthId;
    requireFact(scope.writesFenced === true && (legacy === null || uuid.test(legacy)), 'storage_scope_unverified');
    if (scope.uploadsSettled !== true) throw new Pending('storage_uploads_unsettled');
    const expected = new Map([
      ['assistant-skills', new Set([`p/${principal}/`, `${principal}/`])],
      ['account-pets', new Set([`p/${principal}/`, `${principal}/`])],
      ['atum-avatars-v1', new Set([`assistants/principals/${principal}/`])],
    ]);
    if (legacy) {
      for (const paths of expected.values()) paths.add(`${legacy}/`);
      expected.get('atum-avatars-v1').add(`assistants/${legacy}/`);
    }
    for (const [bucket, paths] of expected) {
      requireFact([...paths].every(prefix => prefixes.some(entry => entry.bucket === bucket && entry.prefix === prefix)),
        'storage_scope_unverified');
    }
    for (const { bucket, prefix, versioning } of prefixes) {
      requireFact(expected.get(bucket)?.has(prefix) &&
        /^[a-z0-9][a-z0-9_-]{0,62}$/u.test(bucket) && ['versioned', 'disabled', 'legacy_unversioned'].includes(versioning),
        'storage_prefix_unverified');
      const versionAware = versioning !== 'legacy_unversioned';
      const listing = () => list(storage, bucket, prefix, versionAware);
      const objects = await listing();
      const paths = objects.map(({ name, version, is_delete_marker: marker }) => {
        requireFact(typeof name === 'string' && name.startsWith(prefix) && name !== prefix &&
          !name.split('/').some(segment => !segment || segment === '.' || segment === '..'), 'storage_object_scope_mismatch');
        if (versioning === 'versioned' || marker === true || (versionAware && typeof version === 'string')) {
          requireFact(typeof version === 'string' && version.length > 0, 'storage_version_unverified');
          return { path: name, versionId: version };
        }
        return name;
      });
      for (let first = 0; first < paths.length; first += 100) {
        await storage(`/storage/v1/object/${part(bucket)}`, { method: 'DELETE', body: { prefixes: paths.slice(first, first + 100) } });
      }
      if ((await listing()).length !== 0) throw new Pending('storage_prefix_not_empty');
    }
    return true;
  };
}
