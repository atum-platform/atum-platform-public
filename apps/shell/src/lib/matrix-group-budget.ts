/** Closed native Group policy projection; identity/trust remain existing authority. */
export function matrixGroupBudgetInput(value: unknown): boolean {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return false;
  const group = value as Record<string, unknown>;
  if (!['meeting', 'shared'].includes(String(group.mode)) ||
      Object.keys(group).some(key => !['mode', 'dailyTurns', 'chain'].includes(key))) return false;
  if ('dailyTurns' in group && (!Number.isInteger(group.dailyTurns) ||
      Number(group.dailyTurns) < 1 || Number(group.dailyTurns) > 200)) return false;
  if (!('chain' in group)) return true;
  if (group.mode !== 'meeting' || !group.chain || typeof group.chain !== 'object' || Array.isArray(group.chain)) return false;
  const chain = group.chain as Record<string, unknown>;
  const event = (value: unknown) => typeof value === 'string' && /^\$.+/.test(value) && value.length <= 1024;
  return event(chain.origin) && event(chain.parent) && Number.isInteger(chain.depth) &&
    Number(chain.depth) >= 1 && Number(chain.depth) <= 3 &&
    Object.keys(chain).every(key => ['origin', 'depth', 'parent'].includes(key));
}
