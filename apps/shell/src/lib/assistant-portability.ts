/** Owner-private allowlist; canonical contract: spec/assistant-portability/v1. */
export interface PortableAssistantDefinition {
  schema_version: 1;
  soul: string;
  model_alias: 'binh-minh' | 'nguyet-thuc' | 'nhat-thuc';
  reasoning: null | { enabled: boolean; effort: null | 'minimal' | 'low' | 'medium' | 'high' | 'xhigh' | 'max' };
  skills: Array<{ name: string; sha256: string }>;
}
const efforts = new Set(['minimal', 'low', 'medium', 'high', 'xhigh', 'max']);
const aliases = new Set(['binh-minh', 'nguyet-thuc', 'nhat-thuc']);
function object(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}
function exact(value: Record<string, unknown>, keys: string[]): boolean {
  return Object.keys(value).length === keys.length && keys.every(key => Object.hasOwn(value, key));
}
export function validPortableAssistantDefinition(value: unknown): value is PortableAssistantDefinition {
  if (!object(value) || !exact(value, ['schema_version', 'soul', 'model_alias', 'reasoning', 'skills'])) return false;
  if (value.schema_version !== 1 || typeof value.soul !== 'string' || Buffer.byteLength(value.soul, 'utf8') > 65536
    || typeof value.model_alias !== 'string' || !aliases.has(value.model_alias)) return false;
  const reasoning = value.reasoning;
  if (reasoning !== null && (!object(reasoning) || !exact(reasoning, ['enabled', 'effort'])
    || typeof reasoning.enabled !== 'boolean'
    || !(reasoning.enabled === false && reasoning.effort === null
      || reasoning.enabled === true && typeof reasoning.effort === 'string' && efforts.has(reasoning.effort)))) return false;
  if (!Array.isArray(value.skills) || value.skills.length > 512) return false;
  const names = new Set<string>();
  for (const skill of value.skills) {
    if (!object(skill) || !exact(skill, ['name', 'sha256']) || typeof skill.name !== 'string'
      || skill.name.length < 1 || skill.name.length > 200 || /[\\\u0000-\u001f\u007f]/u.test(skill.name)
      || skill.name.split('/').some(part => part === '' || part === '.' || part === '..')
      || typeof skill.sha256 !== 'string' || !/^[a-f0-9]{64}$/.test(skill.sha256) || names.has(skill.name)) return false;
    names.add(skill.name);
  }
  return true;
}
