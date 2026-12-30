const CLAIM_TOKEN_PATTERN = /^[A-Za-z0-9_-]{43,128}$/;

function cleanRelativeUrl(location) {
  return `${location.pathname}${location.search}`;
}

/**
 * Reference-only fragment exchange for the atum.claims/1 redemption page.
 *
 * The caller supplies browser capabilities so this stays framework-neutral and
 * directly testable. It removes any non-empty fragment synchronously before
 * validating or exchanging it and never returns token or exception material.
 */
export async function consumeClaimFragment({ location, history, exchange }) {
  if (typeof exchange !== "function") throw new TypeError("exchange must be a function");

  const fragment = location.hash;
  if (!fragment) return Object.freeze({ status: "absent" });

  const token = fragment.slice(1);
  try {
    history.replaceState(history.state ?? null, "", cleanRelativeUrl(location));
  } catch {
    throw new Error("claim fragment cleanup failed");
  }
  if (location.hash && location.hash !== "#") {
    throw new Error("claim fragment cleanup failed");
  }

  if (fragment === "#") return Object.freeze({ status: "absent" });

  if (!CLAIM_TOKEN_PATTERN.test(token)) {
    return Object.freeze({ status: "invalid" });
  }

  try {
    await exchange(Object.freeze({
      profile: "atum.claims/1",
      claim_token: token,
    }));
    return Object.freeze({ status: "exchanged" });
  } catch {
    return Object.freeze({ status: "exchange_failed" });
  }
}
