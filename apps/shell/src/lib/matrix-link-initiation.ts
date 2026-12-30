import "server-only";
import { linkInitiationEnabled } from "./link-initiation";

export function matrixAppLinkingEnabled() {
  return process.env.ATUM_MATRIX_DOMAIN_ENABLED === "true"
    && process.env.ATUM_MATRIX_APP_LINKS_ENABLED === "true" && linkInitiationEnabled();
}
