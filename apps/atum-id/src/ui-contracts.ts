import type { ConsentView, CopyBundle } from "./views/copy-bundle.js";
export type { ConsentView, CopyBundle } from "./views/copy-bundle.js";
import { ATUM_ID_COPY, LEGAL_PLACEHOLDERS, type Locale } from "./copy/index.js";
import { buildCopyBundleFromAtumIdCopy } from "./views/index.js";

function bundle(locale: Locale) {
  return buildCopyBundleFromAtumIdCopy(locale, ATUM_ID_COPY, { legal: LEGAL_PLACEHOLDERS });
}
export const hostedCopy = { vi: bundle("vi"), en: bundle("en") };

export interface ViewRenderer {
  consent(view: ConsentView, copy: CopyBundle): string;
}
