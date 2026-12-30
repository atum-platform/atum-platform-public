import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  COMPANY_PROJECT_BRAIN_BOARD_PIN,
  COMPANY_PROJECT_BRAIN_PROFILE,
  CompanyProjectBrainCorrectionRequestV4Schema,
  CompanyProjectBrainReceiptResponseV4Schema,
  CompanyProjectBrainReceiptV4Schema,
  CompanyProjectBrainSummaryCommitResponseV4Schema,
  CompanyProjectBrainSummaryCommitV4Schema,
  CompanyProjectBrainV4Schema,
  CompanyProjectBrainWorkPageV4Schema,
} from "../src/company-project-brain.js";

const root = new URL("../../../spec/company-project-brain/v4/", import.meta.url);
const v3Root = new URL("../../../spec/company-project-brain/v3/", import.meta.url);
const read = (name: string, at = root): unknown => JSON.parse(readFileSync(new URL(`fixtures/${name}`, at), "utf8"));
const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as {
  fixtures: Array<{ file: string; message: string; expect: "accept" | "reject" }>;
};
const schemas: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
  "brain.response": CompanyProjectBrainV4Schema,
  "correction.request": CompanyProjectBrainCorrectionRequestV4Schema,
  "work.response": CompanyProjectBrainWorkPageV4Schema,
  "receipt.request": CompanyProjectBrainReceiptV4Schema,
  "receipt.response": CompanyProjectBrainReceiptResponseV4Schema,
  "summary-commit.request": CompanyProjectBrainSummaryCommitV4Schema,
  "summary-commit.response": CompanyProjectBrainSummaryCommitResponseV4Schema,
};

interface DataSchema { ref?: string; anyOf?: DataSchema[]; const?: unknown; enum?: unknown[]; type?: string;
  required?: Record<string, DataSchema>; optional?: Record<string, DataSchema>; additional?: boolean;
  items?: DataSchema; prefixItems?: DataSchema[]; min?: number; max?: number; pattern?: string; }
const same = (left: unknown, right: unknown) => JSON.stringify(left) === JSON.stringify(right);
function accepts(schema: DataSchema, value: unknown, types: Record<string, DataSchema>): boolean {
  if (schema.ref) return accepts(types[schema.ref]!, value, types);
  if (schema.anyOf) return schema.anyOf.some(option => accepts(option, value, types));
  if (Object.hasOwn(schema, "const")) return same(value, schema.const);
  if (schema.enum) return schema.enum.some(option => same(value, option));
  if (schema.type === "string") return typeof value === "string"
    && value.length >= (schema.min ?? 0) && (schema.max === undefined || value.length <= schema.max)
    && (schema.pattern === undefined || new RegExp(`^(?:${schema.pattern})$`, "u").test(value));
  if (schema.type === "integer") return typeof value === "number" && Number.isSafeInteger(value)
    && value >= (schema.min ?? Number.MIN_SAFE_INTEGER) && value <= (schema.max ?? Number.MAX_SAFE_INTEGER);
  if (schema.type === "boolean") return typeof value === "boolean";
  if (schema.type === "null") return value === null;
  if (schema.type === "array") return Array.isArray(value) && value.length >= (schema.min ?? 0)
    && (schema.max === undefined || value.length <= schema.max)
    && (schema.prefixItems ? value.every((item, index) => schema.prefixItems![index] !== undefined
      && accepts(schema.prefixItems![index]!, item, types)) : schema.items !== undefined && value.every(item => accepts(schema.items!, item, types)));
  if (schema.type === "object") {
    if (value === null || typeof value !== "object" || Array.isArray(value)) return false;
    const object = value as Record<string, unknown>, required = schema.required ?? {}, optional = schema.optional ?? {};
    return !Object.entries(required).some(([key, child]) => !(key in object) || !accepts(child, object[key], types))
      && !Object.entries(optional).some(([key, child]) => key in object && !accepts(child, object[key], types))
      && (schema.additional === true || Object.keys(object).every(key => key in required || key in optional));
  }
  return false;
}

describe("atum.company-project-brain/4", () => {
  it("freezes the board-aligned v4 identity", () => {
    expect(COMPANY_PROJECT_BRAIN_PROFILE).toBe("atum.company-project-brain/4");
    expect(COMPANY_PROJECT_BRAIN_BOARD_PIN).toBe("d66554aea988a777e0b2aafae0485937a656949ed0c2a402cb7fa7fd6704ced4");
  });

  it("matches every accepted and rejected v4 fixture", () => {
    for (const entry of contract.fixtures) {
      const schema = schemas[entry.message];
      expect(schema, entry.message).toBeDefined();
      expect(schema!.safeParse(read(entry.file.replace("fixtures/", ""))).success, entry.file)
        .toBe(entry.expect === "accept");
    }
  });

  it("uses board task revisions and has no independent commitments", () => {
    const brain = CompanyProjectBrainV4Schema.parse(read("brain-live.response.json"));
    expect("brief" in brain).toBe(true);
    if (!("brief" in brain)) throw new Error("expected current brief");
    expect(brain.brief.tasks.accepted[0]).toMatchObject({ cardRevision: 3, accepted: true, status: "blocked" });
    expect(brain.brief.tasks.suggested[0]).toMatchObject({ cardRevision: 1, accepted: false, status: "suggested" });
    expect(brain.brief.tasks.overdueAcceptedCount).toBe(0);
    expect(brain.brief).not.toHaveProperty("commitments");
  });

  it("withholds stale prose and hidden task counts", () => {
    expect(CompanyProjectBrainV4Schema.safeParse(read("brain-stale-leak.response.json")).success).toBe(false);
    expect(CompanyProjectBrainV4Schema.safeParse(read("brain-hidden-count.response.json")).success).toBe(false);
  });

  it("routes task correction to Board and keeps only decision/question annotations", () => {
    expect(CompanyProjectBrainCorrectionRequestV4Schema.safeParse(read("correction.request.json")).success).toBe(true);
    expect(CompanyProjectBrainCorrectionRequestV4Schema.safeParse(read("correction-task.request.json")).success).toBe(false);
  });

  it("separates board and source freshness in the summary identity", () => {
    const commit = CompanyProjectBrainSummaryCommitV4Schema.parse(read("summary-commit.request.json"));
    expect(commit).toMatchObject({ boardRevision: 4, projectionRevision: 2 });
    expect(commit.cardRevisionDigest).not.toBe(commit.evidenceDigest);
    expect(commit.acceptedTasks[0]?.cardId).toBe("77000000-0000-4000-8000-000000000010");
  });

  it("keeps v4 mutually exclusive with the real frozen v3 consumer", () => {
    const v3Contract = JSON.parse(readFileSync(new URL("contract.json", v3Root), "utf8")) as {
      types: Record<string, DataSchema>; messages: Record<string, { schema: DataSchema }>;
    };
    const v3 = read("brief-live.response.json", v3Root), v4 = read("brain-live.response.json");
    expect(accepts(v3Contract.messages["brief-document.response"]!.schema, v3, v3Contract.types)).toBe(true);
    expect(accepts(v3Contract.messages["brief-document.response"]!.schema, v4, v3Contract.types)).toBe(false);
    expect(CompanyProjectBrainV4Schema.safeParse(v3).success).toBe(false);
    expect(CompanyProjectBrainV4Schema.safeParse(v4).success).toBe(true);
  });
});
