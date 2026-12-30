// @vitest-environment node
import { expect, it, vi } from 'vitest';
vi.mock('server-only', () => ({}));
vi.mock('@supabase/ssr', () => ({ createServerClient: vi.fn() }));
vi.mock('@/lib/supabase/config', () => ({ getSupabaseConfig: () => null }));
import { bypassesBrowserSession } from './middleware';
it('admits the native Apple Matrix routes and only the exact signed V2 notifications endpoint', () => {
  for (const path of ['/api/matrix/v1/store/apple/products','/api/matrix/v1/store/apple/account-token',
    '/api/matrix/v1/store/apple/transactions']) {
    expect(bypassesBrowserSession(path), path).toBe(true);
  }
  expect(bypassesBrowserSession('/api/payments/apple/notifications')).toBe(true);
  for (const suffix of ['/','/other','-other']) expect(bypassesBrowserSession('/api/payments/apple/notifications'+suffix),suffix).toBe(false);
  expect(bypassesBrowserSession('/api/payments/apple')).toBe(false);
  expect(bypassesBrowserSession('/api/matrix')).toBe(false);
});
