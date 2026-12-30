import { ASSISTANT_NAME_RULES } from "@atum/protocol";

export type AssistantNamingState = "unprompted" | "prompted" | "done";

export type NamingResolution =
  | { kind: "greeting"; reply: string }
  | { kind: "named"; name: string; reply: string }
  | { kind: "reserved"; reply: string }
  | { kind: "deflected"; namelessNote: string }
  | { kind: "ready" };

const KEEP_TROLY_VI = [
  "cứ để vậy", "trợ lý là được rồi", "thôi khỏi", "không cần", "sao cũng được",
];
const KEEP_TROLY_EN = ["keep assistant", "assistant is fine", "no need", "anything is fine"];

/**
 * Atum's own names (the platform's rule set, `ASSISTANT_NAME_RULES.reserved.exactNames`), for
 * the quick reply here, with the specialist's role when there is one. The default assistant
 * may be called Atum or Atum Bot (owner decisions D1 and 2026-10-20), so "atum" is not among
 * them and the longer primary-only exception is left to SQL. This is not the rule:
 * a name is stored only after `atum.assistant_name_check` (migration 0192, the desktop's rule
 * set) accepts it, in the form it returns. Compared case- and diacritic-insensitively.
 */
const RESERVED_ASSISTANT_NAMES: readonly string[] = ASSISTANT_NAME_RULES.reserved.exactNames.filter(
  (name) => name !== "atum",
);

const RESERVED_ROLE_VI: Record<string, string> = {
  moon: "Moon là chuyên gia tâm linh ở đây",
  ben: "Ben làm hướng nghiệp ở đây",
  andy: "Andy phụ trách tâm lý ở đây",
  taylor: "Taylor lo mảng đầu tư ở đây",
};
const RESERVED_ROLE_EN: Record<string, string> = {
  moon: "Moon is our spiritual guide",
  ben: "Ben does careers here",
  andy: "Andy handles wellbeing here",
  taylor: "Taylor covers investing here",
};

function normalizeName(value: string) {
  return value.trim().toLocaleLowerCase("vi").normalize("NFD").replace(/\p{M}/gu, "");
}

export function isReservedAssistantName(value: string) {
  const normalized = normalizeName(value);
  return RESERVED_ASSISTANT_NAMES.some((reserved) => normalizeName(reserved) === normalized);
}

export function reservedNameReply(value: string, locale: string): string {
  const key = normalizeName(value);
  const english = locale.toLowerCase().startsWith("en");
  const role = (english ? RESERVED_ROLE_EN : RESERVED_ROLE_VI)[key];
  if (english) return role ? `That one's taken here — ${role}. Pick another?` : "That one's taken here. Pick another?";
  return role ? `Cái tên đó trong Atum có người mang rồi — ${role}. Bạn chọn tên khác nhé?` : "Cái tên đó trong Atum có người mang rồi. Bạn chọn tên khác nhé?";
}

/** The reply once a name is kept, with the name as stored. */
export function namedReply(name: string, locale: string): string {
  return locale.toLowerCase().startsWith("en")
    ? `${name} — that works. I'm ${name} everywhere in Atum now, including when you call @${name} into a group chat.\n\nLet's go. What's first?`
    : `${name} — được đấy. Từ giờ mình là ${name} ở mọi nơi trong Atum, kể cả khi bạn gọi @${name} trong nhóm chat.\n\nBắt đầu thôi. Bạn cần gì trước?`;
}

/** The reply when the platform refuses a name that is not one of Atum's own (another
 * alphabet, a look-alike, a staff name inside a longer name…). */
export function unusableNameReply(locale: string): string {
  return locale.toLowerCase().startsWith("en")
    ? "That name won't work here. Pick another?"
    : "Tên này mình chưa dùng được. Bạn chọn tên khác nhé?";
}

export function isValidAssistantName(value: string) {
  const trimmed = value.trim();
  return trimmed.length >= 1 && trimmed.length <= 40 && !/[\n\r\t]/.test(trimmed);
}

export function isKeepTrolyRequest(value: string) {
  const normalized = value.trim().toLocaleLowerCase("vi").replace(/[.!?]+$/g, "").trim();
  return normalized === "trợ lý" || [...KEEP_TROLY_VI, ...KEEP_TROLY_EN].some((trigger) => normalized.includes(trigger));
}

/**
 * Persona edge case: the reply after the greeting is only a name if it looks
 * like one. Questions and running sentences are answered normally and the
 * naming window closes (never ask again; renaming stays available).
 */
export function isLikelyName(value: string) {
  const trimmed = value.trim();
  if (!trimmed || trimmed.length > 40) return false;
  if (trimmed.includes("?")) return false;
  return trimmed.split(/\s+/).length <= 4;
}

export function namelessNote(locale: string) {
  return locale.toLowerCase().startsWith("en")
    ? "Also — still nameless over here. Tell me whenever something comes to mind."
    : "À, và mình vẫn chưa có tên nhé — lúc nào bạn nghĩ ra thì bảo mình.";
}

export function resolveNamingTurn(input: {
  namingState: AssistantNamingState;
  message: string;
  locale: string;
}): NamingResolution {
  if (input.namingState === "done") return { kind: "ready" };
  const english = input.locale.toLowerCase().startsWith("en");
  if (input.namingState === "unprompted") {
    return {
      kind: "greeting",
      reply: english
        ? "Hi — I'm your assistant.\n\nFrom here I'll handle the small stuff: notes, calendar, and showing up when you call me into a group chat.\n\nOne thing though: I don't have a name yet. \"Assistant\" is a job title, not a name. What would you like to call me?"
        : "Chào bạn, mình là trợ lý riêng của bạn.\n\nTừ giờ mình lo mấy việc lặt vặt: ghi chú, dựng lịch, và có mặt khi bạn gọi tên mình trong nhóm.\n\nCó điều mình chưa có tên — \"Trợ lý\" mới là chức danh thôi. Bạn muốn gọi mình là gì?",
    };
  }

  if (isKeepTrolyRequest(input.message)) {
    return {
      kind: "named",
      name: "Trợ lý",
      reply: english
        ? "Trợ lý it is. Short and clear.\n\nIf you change your mind, just say \"rename yourself\" and it's done. Ready when you are — what's first?"
        : "Vậy giữ \"Trợ lý\" nhé. Gọn mà rõ.\n\nLúc nào đổi ý, bạn chỉ cần bảo \"đặt tên lại cho mình\" là xong. Giờ thì mình sẵn sàng — bạn cần gì trước?",
    };
  }

  if (!isLikelyName(input.message)) {
    return { kind: "deflected", namelessNote: namelessNote(input.locale) };
  }

  const name = input.message.trim();
  if (isReservedAssistantName(name)) {
    return { kind: "reserved", reply: reservedNameReply(name, input.locale) };
  }
  if (!isValidAssistantName(name)) {
    return { kind: "deflected", namelessNote: namelessNote(input.locale) };
  }
  return { kind: "named", name, reply: namedReply(name, input.locale) };
}
