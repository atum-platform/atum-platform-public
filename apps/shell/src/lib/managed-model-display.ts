import display from "../../../../spec/model-choice/atum-display-2026-11-27.json" with { type: "json" };

const roster = [...display.shortlist, ...display.showMore];
const legacyOfferAliases = new Set(["nguyet-thuc", "nhat-thuc"]);

const byAlias = new Map<string, { name: string; model: string; order: number }>(
  roster.map(({ alias, model, name }, order) => [alias, { name, model, order }]),
);
const byModel = new Map<string, string>(roster.map(({ model, name }) => [model, name]));
// Recorded canonical pins and earlier serving routes can also appear on receipts.
for (const [model, name] of [
  ["openai/gpt-6-luna-20260922", "GPT-6 Luna"],
  ["openai/gpt-6.1-terra-20261026", "GPT-6.1 Terra"],
  ["openai/gpt-6.1-sol", "GPT-6.1 Sol"],
  ["openai/gpt-6.1-sol-20260929", "GPT-6.1 Sol"],
  ["anthropic/claude-sonnet-5.5-20260928", "Sonnet 5.5"],
  ["google/gemini-2.5-flash", "Gemini 2.5 Flash"],
  ["meta/muse-spark-1.3", "Muse Spark 1.3"],
  ["deepseek-v4-flash", "DeepSeek V4 Flash"],
  ["deepseek-v4-pro", "DeepSeek V4 Pro"],
  ["deepseek/deepseek-v4-flash", "DeepSeek V4 Flash"],
  ["deepseek/deepseek-v4-pro", "DeepSeek V4 Pro"],
  ["deepseek/deepseek-v4-flash-0731", "DeepSeek V4 Flash 0731"],
  ["deepseek/deepseek-v4-pro-0813", "DeepSeek V4 Pro 0813"],
  ["kimi-k3", "Kimi K3"],
] as const) byModel.set(model, name);

export function managedServingModelName(model: unknown): string {
  return (typeof model === "string" && byModel.get(model)) || display.provider;
}

export function managedSelectionName(alias: string): string {
  return byAlias.get(alias)?.name ?? display.provider;
}

/** The two original rows are required by installed readers, even when unavailable. */
export function presentManagedOffers<T extends {
  alias: string;
  providerModel: string;
  displayName: string;
  eligibility: { state: string };
}>(rows: readonly T[], current: string): T[] {
  return rows.flatMap((row) => {
    const entry = byAlias.get(row.alias);
    if (row.alias !== current && (!entry
      || (!legacyOfferAliases.has(row.alias) && (row.eligibility.state !== "ready" || entry.model !== row.providerModel)))) {
      return [];
    }
    return [{
      row: { ...row, displayName: entry?.model === row.providerModel ? entry.name : managedServingModelName(row.providerModel) },
      order: entry?.order ?? roster.length,
    }];
  }).sort((a, b) => a.order - b.order).map(({ row }) => row);
}
