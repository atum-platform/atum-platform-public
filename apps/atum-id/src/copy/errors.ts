import type { Locale } from "./version.js";

/**
 * Typed error codes rendered on Atum ID hosted screens.
 * Every code maps to honest, calm, non-blaming recovery guidance in VI and EN.
 */
export const ATUM_ID_ERROR_CODES = [
  "access_denied",
  "client_disabled",
  "cohort_not_eligible",
  "expired_interaction",
  "cookie_blocked",
  "upstream_unavailable",
  "invalid_request",
  "rate_limited",
  "generic_error",
] as const;

export type AtumIdErrorCode = (typeof ATUM_ID_ERROR_CODES)[number];

export interface AtumIdErrorEntry {
  code: AtumIdErrorCode;
  recoverable: boolean;
  title: string;
  body: string;
  recoveryGuidance: string;
  primaryActionLabel: string;
  secondaryActionLabel: string;
}

export interface AtumIdErrorChrome {
  eyebrow: string;
  codeLabel: string;
  backToAppFallback: string;
  tryAgain: string;
  switchAccount: string;
  supportNote: string;
}

export interface AtumIdErrorBundle {
  chrome: AtumIdErrorChrome;
  errors: Record<AtumIdErrorCode, AtumIdErrorEntry>;
}

export const ATUM_ID_ERRORS_COPY: Record<Locale, AtumIdErrorBundle> = {
  vi: {
    chrome: {
      eyebrow: "Atum ID",
      codeLabel: "Mã: {code}",
      backToAppFallback: "Quay lại ứng dụng",
      tryAgain: "Thử lại",
      switchAccount: "Đổi tài khoản",
      supportNote:
        "Bạn luôn có thể quay lại ứng dụng và chọn cách đăng nhập khác.",
    },
    errors: {
      access_denied: {
        code: "access_denied",
        recoverable: true,
        title: "Bạn đã chọn không kết nối",
        body: "Atum chưa chia sẻ thông tin nào với {appName} và không thay đổi tài khoản của bạn.",
        recoveryGuidance:
          "Quay lại {appName} để đăng nhập bằng cách khác, hoặc thử lại khi bạn sẵn sàng.",
        primaryActionLabel: "Quay lại {appName}",
        secondaryActionLabel: "Thử lại",
      },
      client_disabled: {
        code: "client_disabled",
        recoverable: false,
        title: "Đăng nhập bằng Atum đang tạm nghỉ",
        body: "Đăng nhập với Atum cho {appName} hiện tạm đóng; dữ liệu của bạn vẫn nguyên vẹn.",
        recoveryGuidance:
          "Hãy quay lại {appName} và chọn cách đăng nhập khác nhé.",
        primaryActionLabel: "Quay lại {appName}",
        secondaryActionLabel: "Bạn có thể đóng trang này.",
      },
      cohort_not_eligible: {
        code: "cohort_not_eligible",
        recoverable: true,
        title: "Tài khoản này chưa được mở sớm",
        body: "Đăng nhập với Atum cho {appName} đang mở dần từng nhóm nên tài khoản này chưa dùng được.",
        recoveryGuidance:
          "Bạn có thể đổi sang tài khoản Atum khác, hoặc quay lại {appName} đăng nhập bình thường.",
        primaryActionLabel: "Quay lại {appName}",
        secondaryActionLabel: "Đổi tài khoản",
      },
      expired_interaction: {
        code: "expired_interaction",
        recoverable: true,
        title: "Phiên đăng nhập đã hết hạn",
        body: "Bước xác nhận này đã hết thời gian chờ hoặc vừa được dùng ở thẻ khác.",
        recoveryGuidance:
          "Quay lại {appName} và bắt đầu đăng nhập lại nhé.",
        primaryActionLabel: "Quay lại {appName}",
        secondaryActionLabel: "Thử lại",
      },
      cookie_blocked: {
        code: "cookie_blocked",
        recoverable: true,
        title: "Trình duyệt đang chặn cookie",
        body: "Atum cần cookie bảo mật để giữ an toàn cho bước đăng nhập này.",
        recoveryGuidance:
          "Hãy bật cookie cho id.atumplatform.com hoặc mở lại bằng Safari / Chrome.",
        primaryActionLabel: "Quay lại {appName}",
        secondaryActionLabel: "Thử lại",
      },
      upstream_unavailable: {
        code: "upstream_unavailable",
        recoverable: true,
        title: "Atum đang tạm gián đoạn",
        body: "Hệ thống đăng nhập tạm thời không phản hồi; tài khoản của bạn vẫn an toàn.",
        recoveryGuidance:
          "Đợi một chút rồi thử lại, hoặc quay lại {appName} chọn cách đăng nhập khác.",
        primaryActionLabel: "Thử lại",
        secondaryActionLabel: "Quay lại {appName}",
      },
      invalid_request: {
        code: "invalid_request",
        recoverable: true,
        title: "Đường dẫn đăng nhập không hợp lệ",
        body: "Yêu cầu này bị thiếu hoặc sai thông tin bảo mật nên Atum đã dừng lại để bảo vệ bạn.",
        recoveryGuidance:
          "Hãy quay lại {appName} và bấm lại nút Đăng nhập với Atum.",
        primaryActionLabel: "Quay lại {appName}",
        secondaryActionLabel: "Bạn có thể đóng trang này.",
      },
      rate_limited: {
        code: "rate_limited",
        recoverable: true,
        title: "Bạn thử hơi nhanh rồi",
        body: "Để bảo vệ tài khoản, Atum tạm nghỉ nhận yêu cầu đăng nhập liên tiếp.",
        recoveryGuidance:
          "Chờ vài phút rồi thử lại, hoặc quay lại {appName} chọn cách đăng nhập khác.",
        primaryActionLabel: "Quay lại {appName}",
        secondaryActionLabel: "Thử lại sau",
      },
      generic_error: {
        code: "generic_error",
        recoverable: true,
        title: "Chưa thể đăng nhập lúc này",
        body: "Có chút trục trặc phía hệ thống trước khi hoàn tất; tài khoản của bạn chưa có gì thay đổi.",
        recoveryGuidance:
          "Bạn thử lại nhé, hoặc quay lại {appName} chọn cách đăng nhập khác.",
        primaryActionLabel: "Thử lại",
        secondaryActionLabel: "Quay lại {appName}",
      },
    },
  },
  en: {
    chrome: {
      eyebrow: "Atum ID",
      codeLabel: "Code: {code}",
      backToAppFallback: "Back to app",
      tryAgain: "Try again",
      switchAccount: "Switch account",
      supportNote:
        "You can always go back to the app and choose another sign-in option.",
    },
    errors: {
      access_denied: {
        code: "access_denied",
        recoverable: true,
        title: "No connection was made",
        body: "Atum didn’t share anything with {appName} or change your account.",
        recoveryGuidance:
          "Head back to {appName} to sign in another way, or try again whenever you’re ready.",
        primaryActionLabel: "Back to {appName}",
        secondaryActionLabel: "Try again",
      },
      client_disabled: {
        code: "client_disabled",
        recoverable: false,
        title: "Atum sign-in is paused for {appName}",
        body: "Sign in with Atum isn’t available for {appName} right now, and your account is untouched.",
        recoveryGuidance:
          "Return to {appName} and use another sign-in option.",
        primaryActionLabel: "Back to {appName}",
        secondaryActionLabel: "You can close this tab.",
      },
      cohort_not_eligible: {
        code: "cohort_not_eligible",
        recoverable: true,
        title: "Not available for this account yet",
        body: "Sign in with Atum for {appName} is rolling out in stages and isn’t open for this account yet.",
        recoveryGuidance:
          "Switch to another Atum account, or go back to {appName} to sign in as usual.",
        primaryActionLabel: "Back to {appName}",
        secondaryActionLabel: "Switch account",
      },
      expired_interaction: {
        code: "expired_interaction",
        recoverable: true,
        title: "This sign-in step expired",
        body: "This confirmation timed out or was already completed in another tab.",
        recoveryGuidance:
          "Return to {appName} and start sign-in again.",
        primaryActionLabel: "Back to {appName}",
        secondaryActionLabel: "Try again",
      },
      cookie_blocked: {
        code: "cookie_blocked",
        recoverable: true,
        title: "Cookies are blocked",
        body: "Atum needs a security cookie to keep this sign-in safe in your browser.",
        recoveryGuidance:
          "Allow cookies for id.atumplatform.com, or open this page in Safari or Chrome.",
        primaryActionLabel: "Back to {appName}",
        secondaryActionLabel: "Try again",
      },
      upstream_unavailable: {
        code: "upstream_unavailable",
        recoverable: true,
        title: "Atum is temporarily unavailable",
        body: "Our sign-in service couldn’t be reached just now, and nothing on your account changed.",
        recoveryGuidance:
          "Wait a moment and try again, or go back to {appName} to sign in another way.",
        primaryActionLabel: "Try again",
        secondaryActionLabel: "Back to {appName}",
      },
      invalid_request: {
        code: "invalid_request",
        recoverable: true,
        title: "That sign-in link didn’t work",
        body: "Something in this link was missing or changed, so Atum stopped it to keep you safe.",
        recoveryGuidance:
          "Return to {appName} and tap Sign in with Atum again.",
        primaryActionLabel: "Back to {appName}",
        secondaryActionLabel: "You can close this tab.",
      },
      rate_limited: {
        code: "rate_limited",
        recoverable: true,
        title: "Too many tries in a row",
        body: "To keep your account safe, Atum paused rapid sign-in attempts for a moment.",
        recoveryGuidance:
          "Wait a few minutes and try again, or return to {appName} to sign in another way.",
        primaryActionLabel: "Back to {appName}",
        secondaryActionLabel: "Try again shortly",
      },
      generic_error: {
        code: "generic_error",
        recoverable: true,
        title: "Couldn’t finish signing in",
        body: "Something went wrong on our side before sign-in finished, and nothing was changed.",
        recoveryGuidance:
          "Please try again, or go back to {appName} to use another sign-in option.",
        primaryActionLabel: "Try again",
        secondaryActionLabel: "Back to {appName}",
      },
    },
  },
};

export function isAtumIdErrorCode(value: string): value is AtumIdErrorCode {
  return (ATUM_ID_ERROR_CODES as readonly string[]).includes(value);
}

export function getAtumIdErrorEntry(
  locale: Locale,
  code: string | null | undefined,
): AtumIdErrorEntry {
  const bundle = ATUM_ID_ERRORS_COPY[locale].errors;
  if (typeof code === "string" && isAtumIdErrorCode(code)) {
    return bundle[code];
  }
  return bundle.generic_error;
}
