/**
 * In-flight subscription calls, keyed by owner and provider. A revoke aborts every call the same
 * Shell process has already admitted, so the owner's disconnect is immediate rather than waiting
 * for an upstream timeout. The registry holds only abort controllers, never a key or a body.
 */
const active = new Map<string, Set<AbortController>>();

function key(owner: string, provider: string) {
  return `${owner}\0${provider}`;
}

export function beginProviderCall(owner: string, provider: string): { signal: AbortSignal; release: () => void } {
  const controller = new AbortController();
  const registryKey = key(owner, provider);
  const set = active.get(registryKey) ?? new Set<AbortController>();
  set.add(controller);
  active.set(registryKey, set);
  let released = false;
  return {
    signal: controller.signal,
    release: () => {
      if (released) return;
      released = true;
      set.delete(controller);
      if (set.size === 0) active.delete(registryKey);
    },
  };
}

/** Abort every live call for one owner/provider. Returns how many were aborted. */
export function abortProviderCalls(owner: string, provider: string): number {
  const set = active.get(key(owner, provider));
  if (!set) return 0;
  let count = 0;
  for (const controller of set) {
    if (!controller.signal.aborted) { controller.abort(); count += 1; }
  }
  set.clear();
  active.delete(key(owner, provider));
  return count;
}

export function activeProviderCalls(owner: string, provider: string): number {
  return active.get(key(owner, provider))?.size ?? 0;
}
