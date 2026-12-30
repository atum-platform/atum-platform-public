import { configuredAppRegistration } from "../app-registration";

/** Approved declaration fixture for consumers; resolver/credential tests exercise the actual DB seam separately. */
export function registrationFixture(slug: string, appVersionId = "66666666-6666-4666-8666-666666666666") {
  const registration = structuredClone(configuredAppRegistration(slug, {}));
  if (!registration) return { status: "not_found" as const };
  return {
    status: "ready" as const, runtimeKind: "remote" as const, registration, specialist: registration.specialist,
    appId: registration.appId, appVersionId, roomProfile: "atum.turn-room/2", advisoryProfile: "atum.turn-advisory/1",
  };
}
