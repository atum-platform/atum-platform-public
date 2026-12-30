import { requireFact, Unverified } from './operator.mjs';

export const part = value => {
  requireFact(typeof value === 'string' && value.length > 0 && value !== '.' && value !== '..', 'invalid_api_identifier');
  return encodeURIComponent(value);
};
export const arr = value => {
  requireFact(Array.isArray(value), 'api_response_unverified');
  return value;
};
export const obj = value => {
  requireFact(value && typeof value === 'object' && !Array.isArray(value), 'api_response_unverified');
  return value;
};
export const containsKeys = (value, keys) => Object.keys(obj(value)).some(key => !keys.includes(key));

// Pin the origin and disallow redirect following so a vendor response cannot
// send privileged credentials to a second origin or fake deletion by redirect.
export function api({ origin, token, headers = {}, fetcher = fetch, code, check }) {
  const base = new URL(origin);
  requireFact(!base.username && !base.password && !base.search && !base.hash && base.pathname === '/' &&
    (base.protocol === 'https:' || (base.protocol === 'http:' && ['127.0.0.1', '[::1]', 'localhost'].includes(base.hostname))),
  'invalid_api_origin');
  const scoped = path => {
    const url = new URL(path, base);
    requireFact(url.origin === base.origin && !url.username && !url.password && !url.hash, 'api_origin_mismatch');
    return url;
  };
  return async (path, { method = 'GET', body, accept = [200], extra = {}, json = true, anonymous = false } = {}) => {
    await check?.();
    let reply;
    try {
      reply = await fetcher(scoped(path), { method, redirect: 'manual', signal: AbortSignal.timeout(20_000),
        headers: { ...(anonymous ? {} : { ...headers, ...(token ? { authorization: `Bearer ${token}` } : {}) }),
          ...extra, ...(body === undefined ? {} : { 'content-type': 'application/json' }) },
        body: body === undefined ? undefined : JSON.stringify(body) });
    } catch { throw new Unverified(`${code}_unreachable`); }
    if (!accept.includes(reply.status)) {
      await reply.body?.cancel().catch(() => {});
      throw new Unverified(`${code}_http_${reply.status}`);
    }
    if (!json || reply.status === 204) {
      await reply.body?.cancel().catch(() => {});
      return { status: reply.status, headers: reply.headers };
    }
    try { return { status: reply.status, data: await reply.json(), headers: reply.headers }; }
    catch { throw new Unverified(`${code}_response_unverified`); }
  };
}

export async function pages(initial, getPage) {
  let cursor = initial;
  const seen = new Set();
  const results = [];
  while (cursor != null) {
    requireFact(typeof cursor === 'string' && !seen.has(cursor) && seen.size < 10_000, 'pagination_unverified');
    seen.add(cursor);
    const page = await getPage(cursor);
    results.push(...arr(page.items));
    cursor = page.next;
  }
  return results;
}
