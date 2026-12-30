/** Free native notice request, never an invocation or wallet operation. */
export function matrixGroupNoticeInput(value: unknown): value is Record<string, unknown> & { executorId: string } {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return false;
  const input = value as Record<string, unknown>;
  const uuid = (value: unknown) => typeof value === 'string' && /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(value);
  if (!uuid(input.executorId) || !uuid(input.leaseToken) || typeof input.roomId !== 'string' ||
    !/^![!-~]+$/.test(input.roomId) || input.roomId.length > 1024 || typeof input.day !== 'string' ||
    !/^\d{4}-\d{2}-\d{2}$/.test(input.day)) return false;
  const keys = ['operation', 'executorId', 'leaseToken', 'roomId', 'day'];
  if (input.operation === 'claim') {
    keys.push('dailyTurns');
    if (!Number.isInteger(input.dailyTurns) || Number(input.dailyTurns) < 1 || Number(input.dailyTurns) > 200) return false;
  } else if (input.operation === 'published') {
    keys.push('publishedEvent');
    if (typeof input.publishedEvent !== 'string' || !/^\$[!-~]+$/.test(input.publishedEvent) || input.publishedEvent.length > 1024) return false;
  } else return false;
  return Object.keys(input).every(key => keys.includes(key));
}
