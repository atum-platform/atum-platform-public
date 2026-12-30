/**
 * The listing (`atum_store.catalog_item`) values that publish-atum-store-shelf.ts binds as SQL
 * parameters, checked first with the rules the Shell's catalog projection applies to every row
 * it reads back (packages/store-contract `storeItem`). The Shell parses the whole catalog with
 * one `storeList(..., storeItem)`: a single row it refuses turns every user's catalog into a
 * 503, while the columns themselves (text, jsonb) accept almost anything. So a manifest entry
 * is refused here, before any INSERT, unless the row it writes is one the Shell accepts.
 *
 * Mirrored, not imported: a Medusa build bundles packages/api on its own (the same reason as
 * modules/atum-store/service-assertion.ts). packages/store-contract/src/catalog-listing-parity.test.ts
 * runs this file and `storeItem` over the same entries and requires them to agree.
 *
 * node-postgres sends a JavaScript array parameter as a PostgreSQL array literal
 * (`{"Atum Matrix"}`), which the jsonb `needs` column rejects with "invalid input syntax for
 * type json", and an empty array as `{}`, which jsonb stores as an object. The first production
 * pet publication (2026-10-04) stopped on exactly this. `needs` is therefore bound as JSON text.
 *
 * This module has no imports so that Node can run it directly (--experimental-strip-types).
 */
const CONTROL = /[\u0000-\u0008\u000b\u000c\u000e-\u001f]/;
const ITEM_ID = /^(skill|agent|pet)\/[a-z0-9][a-z0-9_/-]{0,119}$/;
const LOCALE = /^[a-z]{2}(?:-[A-Za-z]{2})?$/;
const ACCENT = /^#[a-f0-9]{6}$/i;
const CAPABILITY = /^[a-z][a-z0-9-]*(\.[a-z0-9-]+)*\.[0-9]{1,3}$/;
const HUB_INSTALL_ID = /^official\/[a-z0-9_-]+\/[a-z0-9_-]+$/;
/** `catalog_item.sort_order` is a PostgreSQL integer. */
const MAX_SORT_ORDER = 2_147_483_647;

const text = (value: unknown, max: number): value is string =>
  typeof value === "string" &&
  value.length > 0 &&
  value.length <= max &&
  !CONTROL.test(value);
const object = (value: unknown): value is Record<string, unknown> =>
  !!value && typeof value === "object" && !Array.isArray(value);

export function catalogNeedsParameter(needs: unknown): string {
  if (
    !Array.isArray(needs) ||
    needs.length > 20 ||
    !needs.every((need) => text(need, 128))
  )
    throw new Error(
      "catalog needs must be at most 20 non-empty strings of at most 128 characters",
    );
  return JSON.stringify(needs);
}

export function catalogAudiencesParameter(value: unknown): string {
  if (value === undefined) return '["personal"]';
  if (!Array.isArray(value) || value.length < 1 || value.length > 2 ||
      new Set(value).size !== value.length ||
      !value.every(a => a === "personal" || a === "company"))
    throw new Error("catalog audiences must be personal and/or company");
  return JSON.stringify(value);
}

function catalogRequirementsParameter(requires: unknown): string {
  if (requires === undefined) return "[]";
  if (
    !Array.isArray(requires) ||
    requires.length > 16 ||
    !requires.every((requirement) =>
      typeof requirement === "string" && CAPABILITY.test(requirement),
    )
  )
    throw new Error(
      "catalog requires must be at most 16 valid capability tokens",
    );
  return JSON.stringify(requires);
}

function catalogInstallParameter(
  install: unknown,
  itemId: string,
  kind: string,
  requires: string,
): string | null {
  if (install === undefined) return null;
  if (
    kind !== "skill" ||
    !object(install) ||
    Object.keys(install).length !== 2 ||
    install.source !== "hermes_hub" ||
    !text(install.id, 200) ||
    !HUB_INSTALL_ID.test(install.id) ||
    itemId !== `skill/${install.id}` ||
    !JSON.parse(requires).includes("skills.hub.1")
  )
    throw new Error(
      `catalog item ${itemId}: install must be a skills.hub.1-gated official Hermes Hub skill`,
    );
  return JSON.stringify({ source: "hermes_hub", id: install.id });
}

function localizedCopy(value: unknown, field: string): Record<string, string> {
  if (!object(value) || !text(value.vi, 12000) || Object.keys(value).length > 10)
    throw new Error(
      `catalog ${field} must hold Vietnamese copy and at most 10 locales`,
    );
  for (const [locale, copy] of Object.entries(value))
    if (!LOCALE.test(locale) || !text(copy, 12000))
      throw new Error(
        `catalog ${field} must map locale codes to 1-12000 characters of text`,
      );
  return value as Record<string, string>;
}

/** Parameters $1..$13 of the catalog_item INSERT, in column order. */
export type CatalogItemParameters = [
  itemId: string,
  kind: "skill" | "agent" | "pet",
  title: Record<string, string>,
  summary: Record<string, string>,
  description: Record<string, string>,
  tryPrompt: Record<string, string>,
  needs: string,
  glyph: string,
  accent: string,
  featured: boolean,
  sortOrder: number,
  requires: string,
  install: string | null,
  audiences: string,
];

/**
 * The checked catalog_item parameters of one manifest entry. `featured` and `sortOrder` may be
 * omitted (false and 0, as the publisher has always written them); everything else is required.
 */
export function catalogItemParameters(entry: unknown): CatalogItemParameters {
  if (!object(entry)) throw new Error("catalog entry must be an object");
  const { itemId, kind } = entry;
  if (
    !text(itemId, 128) ||
    !ITEM_ID.test(itemId) ||
    (kind !== "skill" && kind !== "agent" && kind !== "pet") ||
    !itemId.startsWith(`${kind}/`)
  )
    throw new Error(
      "catalog itemId must be <kind>/<lowercase id> for kind skill, agent or pet",
    );
  const label = `catalog item ${itemId}`;
  const glyph = entry.glyph;
  const accent = entry.accent;
  const featured = entry.featured ?? false;
  const sortOrder = entry.sortOrder ?? 0;
  if (!text(glyph, 8))
    throw new Error(`${label}: glyph must be 1-8 characters`);
  if (typeof accent !== "string" || !ACCENT.test(accent))
    throw new Error(`${label}: accent must be #rrggbb`);
  if (typeof featured !== "boolean")
    throw new Error(`${label}: featured must be a boolean`);
  if (
    typeof sortOrder !== "number" ||
    !Number.isSafeInteger(sortOrder) ||
    sortOrder < 0 ||
    sortOrder > MAX_SORT_ORDER
  )
    throw new Error(`${label}: sortOrder must be an integer 0..${MAX_SORT_ORDER}`);
  let needs: string, requires: string;
  try {
    needs = catalogNeedsParameter(entry.needs);
    requires = catalogRequirementsParameter(entry.requires);
  } catch (error) {
    throw new Error(`${label}: ${(error as Error).message}`);
  }
  try {
    const install = catalogInstallParameter(entry.install, itemId, kind, requires);
    return [
      itemId,
      kind,
      localizedCopy(entry.title, "title"),
      localizedCopy(entry.summary, "summary"),
      localizedCopy(entry.description, "description"),
      localizedCopy(entry.tryPrompt, "tryPrompt"),
      needs,
      glyph,
      accent,
      featured,
      sortOrder,
      requires,
      install,
      catalogAudiencesParameter(entry.audiences),
    ];
  } catch (error) {
    throw new Error(`${label}: ${(error as Error).message}`);
  }
}
