export type InviteLanguage = "vi" | "en";

/** `?lang=` wins; otherwise the first Accept-Language tag; Vietnamese when absent or not English. */
export function pickInviteLanguage(lang: string | undefined, acceptLanguage: string | null | undefined): InviteLanguage {
  if (lang === "en" || lang === "vi") return lang;
  const first = (acceptLanguage ?? "").split(",")[0]?.trim().toLowerCase() ?? "";
  return first.startsWith("en") ? "en" : "vi";
}

export interface InviteCopy {
  title: string; body: string; open: string; download: string; recovery: string; other: InviteLanguage; otherLabel: string;
}

const RECOVERY = {
  en: "Just installed Atum? Come back to this same link (in your email, or wherever you received it) and tap Open in Atum.",
  vi: "Vừa cài Atum xong? Hãy quay lại đúng liên kết này (trong email hoặc nơi bạn nhận được) rồi bấm Mở trong Atum.",
} as const;

export const INVITE_COPY: Record<InviteLanguage, { share: InviteCopy; email: InviteCopy; contact: InviteCopy; unavailable: InviteCopy }> = {
  en: {
    share: { title: "You're invited to a team on Atum", body: "Open this invite in Atum to preview the company and choose whether to join.",
      open: "Open in Atum", download: "Download Atum", recovery: RECOVERY.en, other: "vi", otherLabel: "Tiếng Việt" },
    email: { title: "You're invited to a team on Atum",
      body: "This invite was sent to your email address. Open Atum and sign in, or create an account, with that same address. Atum adds you once it confirms the address is verified.",
      open: "Open in Atum", download: "Download Atum", recovery: RECOVERY.en, other: "vi", otherLabel: "Tiếng Việt" },
    contact: { title: "You're invited to Atum",
      body: "Get Atum and create your account, then open this invite to start chatting with the person who sent it.",
      open: "Open in Atum", download: "Download Atum", recovery: RECOVERY.en, other: "vi", otherLabel: "Tiếng Việt" },
    unavailable: { title: "This invite is no longer available",
      body: "It may have expired, been withdrawn, or already been used. Ask the person who invited you to send a new one.",
      open: "", download: "Download Atum", recovery: "", other: "vi", otherLabel: "Tiếng Việt" },
  },
  vi: {
    share: { title: "Bạn được mời vào một nhóm trên Atum", body: "Mở lời mời này trong Atum để xem trước công ty và chọn có tham gia hay không.",
      open: "Mở trong Atum", download: "Tải Atum", recovery: RECOVERY.vi, other: "en", otherLabel: "English" },
    email: { title: "Bạn được mời vào một nhóm trên Atum",
      body: "Lời mời này được gửi tới địa chỉ email của bạn. Hãy mở Atum rồi đăng nhập, hoặc tạo tài khoản, bằng chính địa chỉ đó. Atum sẽ thêm bạn sau khi xác nhận địa chỉ đã được xác minh.",
      open: "Mở trong Atum", download: "Tải Atum", recovery: RECOVERY.vi, other: "en", otherLabel: "English" },
    contact: { title: "Bạn được mời dùng Atum",
      body: "Tải Atum và tạo tài khoản, rồi mở lời mời này để bắt đầu trò chuyện với người đã gửi.",
      open: "Mở trong Atum", download: "Tải Atum", recovery: RECOVERY.vi, other: "en", otherLabel: "English" },
    unavailable: { title: "Lời mời này không còn hiệu lực",
      body: "Có thể lời mời đã hết hạn, đã bị thu hồi hoặc đã được dùng. Hãy nhờ người mời bạn gửi lời mời mới.",
      open: "", download: "Tải Atum", recovery: "", other: "en", otherLabel: "English" },
  },
};
