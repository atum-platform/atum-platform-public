import registrations from "../app-registrations.json" with { type: "json" };
import type { Locale } from "@/i18n/messages";
import type { AtumCapability, MemoryCategory } from "@atum/protocol";

export type IntakeFieldName = "preferred_name" | "dob" | "birth_time" | "birth_city" | "gender";
export type LocalizedText = Record<Locale, string>;

export type IntakeFieldSpec = {
  name: IntakeFieldName;
  type: "text" | "date" | "time" | "select";
  options?: readonly { value: string; label: LocalizedText }[] | undefined;
};

export type SpecialistConfig = {
  id: string;
  name: string;
  subtitle: LocalizedText | null;
  status: "live" | "coming_soon";
  accent: string | null;
  verified: boolean;
  rosterOrder: number;
  /** Text glyph fallback (initial or symbol) rendered when `avatarSrc` is absent. */
  avatar: string | null;
  /** Path to a brand avatar image under /public. Takes precedence over `avatar`. */
  avatarSrc?: string | null;
  intake?: {
    fields: readonly IntakeFieldSpec[];
  };
  protocolCapabilities: readonly AtumCapability[];
  sharedMemoryCategories: readonly MemoryCategory[];
  bio?: {
    description: LocalizedText;
    capabilities: readonly [LocalizedText, LocalizedText, LocalizedText];
  };
};

/** Curated display data only. Server approval and availability are resolved separately. */
export const platformSpecialistRegistry: Record<string, SpecialistConfig> = Object.fromEntries(
  registrations.map(entry => [entry.specialist.id, entry.specialist as SpecialistConfig]),
);
type SpecialistEnvironment = Record<string, string | undefined>;
export function specialistRosterForEnvironment(_environment: SpecialistEnvironment, _userId?: string | null): SpecialistConfig[] {
  return Object.values(platformSpecialistRegistry).sort((left, right) => left.rosterOrder - right.rosterOrder);
}
export const specialistRoster = specialistRosterForEnvironment({});
export function getSpecialistConfigForUser(id: string | null | undefined, _userId: string | null | undefined, _environment: SpecialistEnvironment): SpecialistConfig | null {
  return getSpecialistConfig(id);
}
export function getSpecialistConfig(id: string | null | undefined): SpecialistConfig | null {
  return id && Object.hasOwn(platformSpecialistRegistry, id.toLowerCase()) ? platformSpecialistRegistry[id.toLowerCase()] ?? null : null;
}
export function getLiveIntroductionTarget(sourceId: string, targetId: string | null | undefined): SpecialistConfig | null {
  const target = getSpecialistConfig(targetId);
  return target && target.id !== sourceId && target.status === "live" ? target : null;
}
