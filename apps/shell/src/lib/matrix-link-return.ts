import { isAppLinkRedirectUri, isAppLinkReturnUrl } from "@atum/protocol";

// Shared wire grammar, usable by the browser without importing server secrets.
// The protocol helper keeps the legacy desktop loopback grammar and adds only
// the exact iOS associated-domain return from claims/2.1.
export function isMatrixLinkReturnUri(value: unknown): value is string {
  return isAppLinkRedirectUri(value);
}

export function isMatrixLinkReturnUrl(value: unknown): value is string {
  return isAppLinkReturnUrl(value);
}
