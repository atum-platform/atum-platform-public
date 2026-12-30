export const ACCOUNT_PREFERENCES_MAX_BYTES = 32 * 1024;

const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/u;
const slug = /^[a-z0-9][a-z0-9._-]{0,79}$/u;
const dangerousKeys = new Set(["__proto__", "constructor", "prototype"]);

export interface AccountPreferencesPetSetting {
  ref: null | { kind: "personal"; pet_id: string } | { kind: "bundled" | "petdex"; slug: string } | { kind: "catalog"; item_id: string };
  enabled: boolean;
  scale: number;
}

export interface AccountPreferencesSnapshot {
  schema_version: 1;
  app?: {
    language?: "vi" | "en";
    appearance_mode?: "system" | "light" | "dark";
    text_size_percent?: number;
    notifications?: {
      enabled: boolean;
      kinds: { approval: boolean; input: boolean; turnDone: boolean; turnError: boolean; backgroundDone: boolean; credits: boolean };
    };
    completion_sound_variant?: number;
    pet_roaming?: boolean;
  };
  roster?: { pins: string[]; order: string[] };
  chat_pins?: string[];
  assistants?: Record<string, { pet: AccountPreferencesPetSetting }>;
  work?: { pet: AccountPreferencesPetSetting };
}

function record(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function onlyKnownKeys(value: Record<string, unknown>, keys: readonly string[]): boolean {
  const allowed = new Set(keys);
  return Object.keys(value).every((key) => allowed.has(key) && !dangerousKeys.has(key));
}

function exactKeys(value: Record<string, unknown>, keys: readonly string[]): boolean {
  return Object.keys(value).length === keys.length && keys.every((key) => Object.hasOwn(value, key));
}

function uuidArray(value: unknown, maximum: number): value is string[] {
  return Array.isArray(value) && value.length <= maximum
    && value.every((item) => typeof item === "string" && uuid.test(item))
    && new Set(value).size === value.length;
}

function notifications(value: unknown): boolean {
  if (!record(value) || !exactKeys(value, ["enabled", "kinds"]) || typeof value.enabled !== "boolean" || !record(value.kinds)) return false;
  const kinds = value.kinds;
  const keys = ["approval", "input", "turnDone", "turnError", "backgroundDone", "credits"];
  return exactKeys(kinds, keys) && keys.every((key) => typeof kinds[key] === "boolean");
}

function app(value: unknown): boolean {
  if (!record(value) || !onlyKnownKeys(value, ["language", "appearance_mode", "text_size_percent", "notifications", "completion_sound_variant", "pet_roaming"])) return false;
  const textSize = value.text_size_percent;
  const soundVariant = value.completion_sound_variant;
  return (value.language === undefined || value.language === "vi" || value.language === "en")
    && (value.appearance_mode === undefined || value.appearance_mode === "system" || value.appearance_mode === "light" || value.appearance_mode === "dark")
    && (textSize === undefined || (typeof textSize === "number" && Number.isInteger(textSize) && textSize >= 19 && textSize <= 516))
    && (value.notifications === undefined || notifications(value.notifications))
    && (soundVariant === undefined || (typeof soundVariant === "number" && Number.isInteger(soundVariant) && soundVariant >= 1 && soundVariant <= 14))
    && (value.pet_roaming === undefined || typeof value.pet_roaming === "boolean");
}

function roster(value: unknown): boolean {
  return record(value) && exactKeys(value, ["pins", "order"])
    && uuidArray(value.pins, 200) && uuidArray(value.order, 200);
}

function pet(value: unknown): boolean {
  if (value === null) return true;
  if (!record(value) || typeof value.kind !== "string") return false;
  if (value.kind === "personal") return exactKeys(value, ["kind", "pet_id"]) && typeof value.pet_id === "string" && uuid.test(value.pet_id);
  if (value.kind === "bundled" || value.kind === "petdex") return exactKeys(value, ["kind", "slug"]) && typeof value.slug === "string" && slug.test(value.slug);
  return value.kind === "catalog" && exactKeys(value, ["kind", "item_id"]) && typeof value.item_id === "string" && slug.test(value.item_id);
}

function petSetting(value: unknown): boolean {
  return record(value) && exactKeys(value, ["ref", "enabled", "scale"])
    && pet(value.ref) && typeof value.enabled === "boolean"
    && typeof value.scale === "number" && Number.isFinite(value.scale) && value.scale >= 0.1 && value.scale <= 3;
}

function assistants(value: unknown): boolean {
  if (!record(value)) return false;
  return Object.keys(value).length <= 200 && Object.entries(value).every(([assistantId, setting]) => uuid.test(assistantId) && record(setting)
    && exactKeys(setting, ["pet"]) && petSetting(setting.pet));
}

function work(value: unknown): boolean {
  return record(value) && exactKeys(value, ["pet"]) && petSetting(value.pet);
}

/** Validates the intentionally small portable preferences document; it is not a generic JSON carrier. */
export function validAccountPreferencesSnapshot(value: unknown): value is AccountPreferencesSnapshot {
  if (!record(value) || !onlyKnownKeys(value, ["schema_version", "app", "roster", "chat_pins", "assistants", "work"])
    || value.schema_version !== 1) return false;
  if (Buffer.byteLength(JSON.stringify(value), "utf8") > ACCOUNT_PREFERENCES_MAX_BYTES) return false;
  return (value.app === undefined || app(value.app))
    && (value.roster === undefined || roster(value.roster))
    && (value.chat_pins === undefined || uuidArray(value.chat_pins, 5))
    && (value.assistants === undefined || assistants(value.assistants))
    && (value.work === undefined || work(value.work));
}
