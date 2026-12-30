import assert from 'node:assert/strict';
import test from 'node:test';

import { storeItem } from './public-validators.ts';

// The Marketplace (atum-platform services/marketplace, deployed 2026-10-07) sends `install: null`
// on every item that has no Hub install. The Shell refused that null, so a capable (0.19) client's
// whole catalog answered 503 and the Store looked empty.
const pet = {
  itemId: 'pet/gigi', kind: 'pet', requires: [],
  title: { en: 'Gigi', vi: 'Gigi' }, summary: { en: 'A companion', vi: 'Một người bạn' },
  description: { en: 'A companion', vi: 'Một người bạn' }, tryPrompt: { en: 'Choose it', vi: 'Chọn nó' },
  needs: ['Atum Matrix'], glyph: '🐾', accent: '#f3c969', featured: true, sortOrder: 100,
  offer: { id: 'c5cc4a69-25b4-4455-bffd-ade500bfcc5d', version: 1, priceMicroProtons: 90000000000,
    scope: 'account', billingInterval: 'one_time', delivery: 'bundled' },
};

test('an item with install: null validates exactly like an item without install', () => {
  const { install: _ignored, ...withoutInstall } = { ...pet, install: null };
  assert.deepEqual(storeItem({ ...pet, install: null }), storeItem(withoutInstall));
  assert.equal('install' in storeItem({ ...pet, install: null }), false);
});

test('a malformed Hub install is still refused', () => {
  assert.throws(() => storeItem({ ...pet, install: { id: 42 } }));
  assert.throws(() => storeItem({ ...pet, install: 'skill' }));
});
