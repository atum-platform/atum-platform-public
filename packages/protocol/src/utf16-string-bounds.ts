import { z } from "zod";

// Keep Zod's native length descriptors for getters, JSON Schema and error
// formatting. Override only the runtime check on these protocol-local instances.
export function utf16Min(minimum: number) {
  const check = z.minLength(minimum);
  check._zod.check = ({ value, issues }) => {
    if (typeof value === "string" && value.length < minimum) {
      issues.push({ code: "too_small", origin: "string", minimum, inclusive: true, input: value, inst: check, continue: true });
    }
  };
  return check;
}

export function utf16Max(maximum: number) {
  const check = z.maxLength(maximum);
  check._zod.check = ({ value, issues }) => {
    if (typeof value === "string" && value.length > maximum) {
      issues.push({ code: "too_big", origin: "string", maximum, inclusive: true, input: value, inst: check, continue: true });
    }
  };
  return check;
}

export function utf16Length(length: number) {
  const check = z.length(length);
  check._zod.check = ({ value, issues }) => {
    if (typeof value !== "string" || value.length === length) return;
    issues.push({
      ...(value.length > length ? { code: "too_big", maximum: length } : { code: "too_small", minimum: length }),
      origin: "string", inclusive: true, exact: true, input: value, inst: check, continue: true,
    });
  };
  return check;
}
