/** Shared by hired offerings and selected training. Callers supply only routes
 * already authorized for this account and its data. Catalog preferences rank
 * that set; they never introduce a provider, endpoint or spending permission.
 */
export interface ModelReference {
  kind: 'model' | 'family';
  id: string;
}

export interface ModelPolicy {
  preferred: readonly ModelReference[];
  requiredCapabilities: readonly string[];
  /** Alternatives within one policy; all selected policies must be satisfied. */
  compatibleWith?: readonly ModelReference[];
}

export interface ApprovedModelCandidate {
  alias: string;
  modelId: string;
  family: string;
  capabilities: readonly string[];
  routeVersion: string;
  provider: string;
  providerRoute: string | null;
  priceBookVersion: string;
  quotedMicrocredits: number;
}

export interface ModelSelectionInput {
  candidates: readonly ApprovedModelCandidate[];
  /** Task-specific skills first, then the employee's general preference. */
  policies: readonly ModelPolicy[];
  baselineAlias: string;
  explicitAlias?: string | null;
}

export type ModelSelection =
  | { state: 'selected'; candidate: ApprovedModelCandidate }
  | { state: 'unavailable'; reason: 'model_unavailable' | 'model_requirements_conflict' }
  | { state: 'spending_confirmation_required'; aliases: string[] };

function matches(reference: ModelReference, candidate: ApprovedModelCandidate): boolean {
  return reference.kind === 'model'
    ? reference.id === candidate.modelId
    : reference.id === candidate.family;
}

function compatible(candidate: ApprovedModelCandidate, policy: ModelPolicy): boolean {
  return policy.requiredCapabilities.every(capability => candidate.capabilities.includes(capability))
    && (policy.compatibleWith === undefined
      || policy.compatibleWith.some(reference => matches(reference, candidate)));
}

function preferenceRank(candidate: ApprovedModelCandidate, policy: ModelPolicy): number {
  const index = policy.preferred.findIndex(reference => matches(reference, candidate));
  return index < 0 ? policy.preferred.length : index;
}

/** Choose once at launch; persist the complete returned route identity. A later
 * catalog change must not run this selector again for an existing conversation.
 * Provider retries and equivalent-route fallback are separate contracts.
 */
export function selectManagedModel(input: ModelSelectionInput): ModelSelection {
  const { candidates, policies, explicitAlias, baselineAlias } = input;
  // These fields are server data, but refusing an invalid quote prevents a
  // malformed catalog row from bypassing the automatic cost ceiling.
  if (new Set(candidates.map(candidate => candidate.alias)).size !== candidates.length
    || candidates.some(candidate => !Number.isSafeInteger(candidate.quotedMicrocredits)
      || candidate.quotedMicrocredits < 0 || !candidate.routeVersion?.trim()
      || !candidate.provider?.trim() || !candidate.priceBookVersion?.trim())) {
    return { state: 'unavailable', reason: 'model_unavailable' };
  }
  const eligible = candidates.filter(candidate => policies.every(policy => compatible(candidate, policy)));
  if (explicitAlias) {
    const chosen = candidates.find(candidate => candidate.alias === explicitAlias);
    if (!chosen) return { state: 'unavailable', reason: 'model_unavailable' };
    return eligible.includes(chosen)
      ? { state: 'selected', candidate: chosen }
      : { state: 'unavailable', reason: 'model_requirements_conflict' };
  }
  const baseline = candidates.find(candidate => candidate.alias === baselineAlias);
  if (!baseline) return { state: 'unavailable', reason: 'model_unavailable' };
  if (!eligible.length) return { state: 'unavailable', reason: 'model_requirements_conflict' };
  const affordable = eligible.filter(candidate => candidate.quotedMicrocredits <= baseline.quotedMicrocredits);
  if (!affordable.length) {
    return { state: 'spending_confirmation_required', aliases: eligible.map(candidate => candidate.alias).sort() };
  }
  const ranked = [...affordable].sort((left, right) => {
    for (const policy of policies) {
      const difference = preferenceRank(left, policy) - preferenceRank(right, policy);
      if (difference) return difference;
    }
    const baselineDifference = Number(right.alias === baselineAlias) - Number(left.alias === baselineAlias);
    if (baselineDifference) return baselineDifference;
    return left.alias < right.alias ? -1 : left.alias > right.alias ? 1 : 0;
  });
  const selected = ranked[0];
  return selected ? { state: 'selected', candidate: selected }
    : { state: 'unavailable', reason: 'model_unavailable' };
}
