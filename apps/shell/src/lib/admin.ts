const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

export function adminUserIds(source = process.env.ATUM_ADMIN_USER_IDS) {
  return new Set((source ?? "")
    .split(",")
    .map((value) => value.trim().toLowerCase())
    .filter((value) => UUID_PATTERN.test(value)));
}

export function isAdminUser(userId: string, source = process.env.ATUM_ADMIN_USER_IDS) {
  return adminUserIds(source).has(userId.toLowerCase());
}

/**
 * MAS owner admission is deliberately stricter than the legacy Supabase gate.
 * A typo must not silently leave the remaining entries active: the whole
 * principal allow-list fails closed when it is empty, malformed, or contains a
 * duplicate. The legacy ATUM_ADMIN_USER_IDS parser above remains unchanged.
 */
export function adminPrincipalIds(source = process.env.ATUM_ADMIN_PRINCIPAL_IDS): ReadonlySet<string> | null {
  if (!source || source.trim() !== source || /[\r\n\0]/u.test(source)) return null;
  const values = source.split(",").map((value) => value.trim().toLowerCase());
  if (values.length === 0 || values.some((value) => !UUID_PATTERN.test(value))) return null;
  const ids = new Set(values);
  return ids.size === values.length ? ids : null;
}

export function isAdminPrincipal(principalId: string, source = process.env.ATUM_ADMIN_PRINCIPAL_IDS) {
  return adminPrincipalIds(source)?.has(principalId.toLowerCase()) === true;
}
