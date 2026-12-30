/**
 * Canonical first-party public MAS client IDs pinned to their role in
 * `deploy/chat/first-party-clients.json`. A configured env var may hold a
 * synthetic test ID or the registered ID for its own role, never a registered
 * ID belonging to a different role.
 */
export const FIRST_PARTY_CLIENT_IDS = Object.freeze({
  mac_matrix: "01J00000000000000000000001",
  mac_domain: "01J00000000000000000000003",
  drive_engine: "01JDRVCMPNXQ7R8S9T0V2W3X4Y",
  ios_matrix: "01M4AFFPZ5299GNAEJFKC5HAF8",
  ios_domain: "01M4AFFPZJKYKMRFVGWZ1GP3FJ",
  ios_drive: "01M4SYXQ8KGGTZFVC9F484ZAA6",
  browser_matrix: "01M5DW3X007217PJC2AQKGXGT5",
  browser_domain: "01M5DW3X00PVXVF5HGET92EJ5H",
  admin_account: "01M68CYB0E8M74M999A0Q220YC",
  ios_combined: "01MDQW96M08CJ0D1ZS9C69PAMX",
  mac_combined: "01M9ASSG4DC6M2K0MTMGDT8JPC",
  browser_combined: "01M9ASSG4EGJ1WAB2RJX6KEJS1",
} as const);

export type FirstPartyClientKind = keyof typeof FIRST_PARTY_CLIENT_IDS;

const FIRST_PARTY_KIND_BY_ID: ReadonlyMap<string, FirstPartyClientKind> = new Map(
  (Object.entries(FIRST_PARTY_CLIENT_IDS) as [FirstPartyClientKind, string][]).map(([kind, id]) => [id, kind]),
);

/**
 * Returns true if `clientId` is unset, unregistered (e.g. a synthetic test ID),
 * or matches `expectedKind`. Returns false if `clientId` is a registered
 * first-party client ID belonging to a different role (or any first-party role
 * when `expectedKind` is `null`, as for confidential clients).
 */
export function isFirstPartyClientRoleMatch(
  clientId: string | undefined,
  expectedKind: FirstPartyClientKind | null,
): boolean {
  if (clientId === undefined) return true;
  const registeredKind = FIRST_PARTY_KIND_BY_ID.get(clientId.toUpperCase());
  return registeredKind === undefined || registeredKind === expectedKind;
}
