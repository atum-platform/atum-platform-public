import { describe, expect, it } from 'vitest';

import { selectManagedModel, type ApprovedModelCandidate, type ModelPolicy } from '../managed-model-selection';

const candidates: [ApprovedModelCandidate, ApprovedModelCandidate, ApprovedModelCandidate] = [
  { alias: 'baseline', modelId: 'provider/fast', family: 'family-a', capabilities: ['text', 'tools'], routeVersion: 'alias-2026.02', provider: 'openrouter', providerRoute: 'approved', priceBookVersion: '2026.09', quotedMicrocredits: 100 },
  { alias: 'peer', modelId: 'provider/peer', family: 'family-b', capabilities: ['text', 'tools'], routeVersion: 'alias-2026.03', provider: 'openrouter', providerRoute: 'approved', priceBookVersion: '2026.09', quotedMicrocredits: 100 },
  { alias: 'premium', modelId: 'provider/premium', family: 'family-b', capabilities: ['text', 'tools', 'vision'], routeVersion: 'alias-2026.07', provider: 'openrouter', providerRoute: 'approved', priceBookVersion: '2026.09', quotedMicrocredits: 500 },
];
const policy = (overrides: Partial<ModelPolicy> = {}): ModelPolicy => ({ preferred: [], requiredCapabilities: [], ...overrides });

describe('shared managed model selection', () => {
  it('keeps the baseline without preferences and returns its complete route identity', () => {
    expect(selectManagedModel({ candidates, policies: [], baselineAlias: 'baseline' }))
      .toEqual({ state: 'selected', candidate: candidates[0] });
  });

  it('resolves family preferences only among supplied approved members within the cost ceiling', () => {
    expect(selectManagedModel({ candidates, policies: [policy({ preferred: [{ kind: 'family', id: 'family-b' }] })], baselineAlias: 'baseline' }))
      .toEqual({ state: 'selected', candidate: candidates[1] });
  });

  it('respects a compatible explicit choice instead of switching to a preferred family', () => {
    expect(selectManagedModel({ candidates, policies: [policy({ preferred: [{ kind: 'family', id: 'family-b' }] })], baselineAlias: 'baseline', explicitAlias: 'baseline' }))
      .toEqual({ state: 'selected', candidate: candidates[0] });
  });

  it('does not substitute another model when an explicit choice is unavailable', () => {
    expect(selectManagedModel({ candidates: candidates.slice(0, 1), policies: [], baselineAlias: 'baseline', explicitAlias: 'premium' }))
      .toEqual({ state: 'unavailable', reason: 'model_unavailable' });
  });

  it('ranks selected-task skill preferences before general employee preferences without a soft conflict failure', () => {
    const policies = [policy({ preferred: [{ kind: 'model', id: 'provider/peer' }] }), policy({ preferred: [{ kind: 'family', id: 'family-a' }] })];
    expect(selectManagedModel({ candidates: [...candidates].reverse(), policies, baselineAlias: 'baseline' }))
      .toEqual({ state: 'selected', candidate: candidates[1] });
  });

  it('intersects hard constraints even when the explicit choice matches one policy', () => {
    const policies = [policy({ compatibleWith: [{ kind: 'family', id: 'family-a' }] }), policy({ requiredCapabilities: ['vision'] })];
    expect(selectManagedModel({ candidates, policies, baselineAlias: 'baseline', explicitAlias: 'baseline' }))
      .toEqual({ state: 'unavailable', reason: 'model_requirements_conflict' });
    expect(selectManagedModel({ candidates, policies, baselineAlias: 'baseline' }))
      .toEqual({ state: 'unavailable', reason: 'model_requirements_conflict' });
  });

  it('requires a spending decision when hard requirements need a more costly approved route', () => {
    const policies = [policy({ requiredCapabilities: ['vision'] })];
    expect(selectManagedModel({ candidates, policies, baselineAlias: 'baseline' }))
      .toEqual({ state: 'spending_confirmation_required', aliases: ['premium'] });
    expect(selectManagedModel({ candidates, policies, baselineAlias: 'baseline', explicitAlias: 'premium' }))
      .toEqual({ state: 'selected', candidate: candidates[2] });
  });

  it('ignores an unknown soft reference but never turns an unknown hard family into permission', () => {
    const reference = { kind: 'family' as const, id: 'unapproved-future-family' };
    expect(selectManagedModel({ candidates, policies: [policy({ preferred: [reference] })], baselineAlias: 'baseline' }))
      .toEqual({ state: 'selected', candidate: candidates[0] });
    expect(selectManagedModel({ candidates, policies: [policy({ compatibleWith: [reference] })], baselineAlias: 'baseline' }))
      .toEqual({ state: 'unavailable', reason: 'model_requirements_conflict' });
  });

  it('treats compatibility alternatives within a policy as alternatives, not impossible simultaneous model identities', () => {
    const policies = [policy({ compatibleWith: [{ kind: 'model', id: 'provider/peer' }, { kind: 'family', id: 'family-a' }] })];
    expect(selectManagedModel({ candidates, policies, baselineAlias: 'baseline' }))
      .toEqual({ state: 'selected', candidate: candidates[0] });
  });

  it('does not accept broken price/version data or ambiguous aliases as automatic spend authority', () => {
    for (const broken of [
      [...candidates, candidates[0]],
      [{ ...candidates[0], quotedMicrocredits: NaN }],
      [{ ...candidates[0], quotedMicrocredits: -1 }],
      [{ ...candidates[0], routeVersion: '' }],
    ]) {
      expect(selectManagedModel({ candidates: broken, policies: [], baselineAlias: 'baseline' }))
        .toEqual({ state: 'unavailable', reason: 'model_unavailable' });
    }
  });
});
