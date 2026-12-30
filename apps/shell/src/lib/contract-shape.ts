// Exact JSON shape checks for the S1 contract packs (spec/{agent-home,device-service,
// cloud-answering}/v1): a value passes only with exactly its required keys, any of its optional
// keys, and each value valid. Mirrors the contract checkers' `required`/`optional` semantics.

import { UUID_LOWER_RE, isPlainObject } from "./http-guards.ts";

export type Check = (value: unknown) => boolean;
const MAX_SAFE = Number.MAX_SAFE_INTEGER;
export const object = isPlainObject;
export const pattern = (expression: RegExp, min = 0, max = Infinity): Check => value =>
  typeof value === "string" && value.length >= min && value.length <= max && expression.test(value);
export const int = (min: number, max = MAX_SAFE): Check => value => Number.isSafeInteger(value) && (value as number) >= min && (value as number) <= max;
export const constant = (expected: unknown): Check => value => value === expected;
export const oneOf = (...values: readonly unknown[]): Check => value => values.includes(value);
export const nullable = (check: Check): Check => value => value === null || check(value);
export const bool: Check = value => typeof value === "boolean";
export const array = (check: Check, max: number, unique = false, min = 0): Check => value =>
  Array.isArray(value) && value.length >= min && value.length <= max && value.every(check) && (!unique || new Set(value).size === value.length);
/** Exactly the required keys, plus any of the optional ones, each passing its check. */
export function shape(required: Record<string, Check>, optional: Record<string, Check> = {}): Check {
  return value => object(value)
    && Object.keys(required).every(key => Object.hasOwn(value, key) && required[key]!(value[key]))
    && Object.keys(value).every(key => Object.hasOwn(required, key) || (Object.hasOwn(optional, key) && optional[key]!(value[key])));
}

export const UUID_TEXT = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}";
export const uuid = pattern(UUID_LOWER_RE);
export const timestamp = int(0);
export const keyId = pattern(/^[A-Za-z0-9_-]{43}$/u);
export const sig64 = pattern(/^[A-Za-z0-9_-]{86}$/u);
export const spkiP256 = pattern(/^[A-Za-z0-9_-]{122}$/u);
export const deviceId = pattern(/^[!-~]+$/u, 1, 255);
export const userId = pattern(/^@[!-9;-~]+:[!-~]+$/u, 4, 1024);
export const fingerprint = pattern(/^[A-Za-z0-9+/]{43}$/u);
export const capability = oneOf("terminal", "files", "computer", "send_file", "apple_pim");
export const capabilities = array(capability, 5, true, 1);
export const pinnedKeys = array(keyId, 8, true, 1);
