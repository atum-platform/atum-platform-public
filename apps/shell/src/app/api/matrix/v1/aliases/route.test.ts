// @vitest-environment node
import { afterEach, expect, it, vi } from 'vitest';
const state = vi.hoisted(() => ({ handle: vi.fn() }));
vi.mock('@/lib/matrix-domain-server', () => ({ handleMatrixDomain: state.handle }));
import { matrixV1RouteModule } from '@/lib/matrix-v1-test-helper';
const check = matrixV1RouteModule('aliases/check');
const lookup = matrixV1RouteModule('aliases/lookup');
const claim = matrixV1RouteModule('aliases/claim');
const current = matrixV1RouteModule('aliases/current');
const rename = matrixV1RouteModule('aliases/rename');
const search = matrixV1RouteModule('aliases/search');
const contacts = matrixV1RouteModule('aliases/contacts');
afterEach(() => { vi.clearAllMocks(); });

it('delegates exact native aliases through bearer-domain authentication with no browser cookie path', async () => {
  state.handle.mockResolvedValue(new Response('{}', { status: 200 }));
  const request = new Request('https://api.example/api/matrix/v1/aliases/check?handle=alice');
  await check.GET(request);
  await lookup.GET(request);
  await claim.POST(request);
  await current.GET(request);
  await rename.POST(request);
  await search.POST(request);
  await contacts.POST(request);
  expect(state.handle.mock.calls).toEqual([
    [request, { kind: 'alias', action: 'check' }],
    [request, { kind: 'alias', action: 'lookup' }],
    [request, { kind: 'alias', action: 'claim' }],
    [request, { kind: 'alias', action: 'current' }],
    [request, { kind: 'alias', action: 'rename' }],
    [request, { kind: 'alias', action: 'search' }],
    [request, { kind: 'alias', action: 'contacts' }],
  ]);
  for (const [route, method] of [[check, 'GET'], [lookup, 'GET'], [claim, 'POST'], [current, 'GET'], [rename, 'POST'], [search, 'POST'], [contacts, 'POST']] as const) {
    expect(Object.keys(route).filter(name => /^[A-Z]+$/.test(name))).toEqual([method]);
    expect(route.runtime).toBe('nodejs');
    expect(route.dynamic).toBe('force-dynamic');
  }
});
