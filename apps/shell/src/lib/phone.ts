export function normalizeVietnamesePhone(value: string) {
  const digits = value.replace(/\D/g, "");
  if (/^0\d{9}$/.test(digits)) return `+84${digits.slice(1)}`;
  if (/^84\d{9}$/.test(digits)) return `+${digits}`;
  if (/^\d{9}$/.test(digits)) return `+84${digits}`;
  return null;
}

export function formatVietnamesePhone(value: string) {
  let digits = value.replace(/\D/g, "");
  if (digits.startsWith("84")) digits = `0${digits.slice(2)}`;
  digits = digits.slice(0, 10);
  return [digits.slice(0, 4), digits.slice(4, 7), digits.slice(7)].filter(Boolean).join(" ");
}

export function normalizeExactPhoneQuery(value: string) {
  const compact = value.trim().replace(/[\s().-]/g, "");
  if (/^0\d{9}$/.test(compact)) return `+84${compact.slice(1)}`;
  if (/^84\d{9}$/.test(compact)) return `+${compact}`;
  if (/^\+84\d{9}$/.test(compact)) return compact;
  if (/^\+[1-9]\d{7,14}$/.test(compact)) return compact;
  return null;
}

/** Normalize the phone representation returned by Supabase Auth/GoTrue. */
export function normalizeAuthPhoneIdentifier(value: string) {
  const compact = value.trim().replace(/[\s().-]/g, "");
  if (/^\+[1-9]\d{7,14}$/.test(compact)) return compact;
  // GoTrue currently returns a canonical E.164 phone without the leading `+`.
  if (/^[1-9]\d{7,14}$/.test(compact)) return `+${compact}`;
  return normalizeExactPhoneQuery(value);
}
