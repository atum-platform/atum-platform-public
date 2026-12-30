// Who the hosted cloud is open for.
//
// ATUM_MATRIX_CLOUD_ENABLED is the cloud's kill switch. Since 2026-10-19 (owner: "everyone gets
// cloud access, right upon signup, by default") turning it on opens the cloud routes for every
// owner, and the database decides per owner (entitlement, consent, capacity) at every step.
//
// The owner reader (`kind: owner_reader`, which lets the cloud read the owner's own account rooms
// while their devices are off) follows the same switch. Since 2026-10-20 (owner: the morning
// brief reads "Atum chats with everyone else, including bots") it is no longer owner-by-owner;
// spec/cloud-owner-reader/v1.1. It still needs the owner's own enrollment, disclosure and live
// session, and it reads plain rooms with no key; encrypted rooms stay unreadable until a verified
// reader holds keys. ATUM_MATRIX_CLOUD_OWNERS is no longer read here (the H2 realm tooling keeps it).

export function cloudEnabled(env: Readonly<Record<string, string | undefined>>): boolean {
  return env.ATUM_MATRIX_CLOUD_ENABLED === "true";
}

/** True whenever the cloud is on: every owner. The database refuses an owner it cannot serve. */
export function cloudOpenFor(env: Readonly<Record<string, string | undefined>>, _owner: string): boolean {
  return cloudEnabled(env);
}

/** The owner reader is open whenever the cloud is: the database and the owner's enrollment decide the rest. */
export function cloudReaderOpenFor(env: Readonly<Record<string, string | undefined>>, _owner: string): boolean {
  return cloudEnabled(env);
}
