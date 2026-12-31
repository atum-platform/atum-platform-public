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
      codeLabel: "Mã trạng thái: {code}",
      backToAppFallback: "Quay lại ứng dụng",
      tryAgain: "Thử lại",
      switchAccount: "Đổi tài khoản Atum",
      supportNote:
        "Nếu sự cố vẫn lặp lại, bạn vẫn có thể quay lại ứng dụng và chọn cách đăng nhập khác.",
    },
    errors: {
      access_denied: {
        code: "access_denied",
        recoverable: true,
        title: "Bạn đã chọn không kết nối",
        body: "Atum không gửi thông tin nào tới {appName} và chưa tạo hay thay đổi tài khoản nào.",
        recoveryGuidance:
          "Bạn có thể quay lại {appName} để chọn cách đăng nhập khác, hoặc bắt đầu lại nếu bạn đổi ý.",
        primaryActionLabel: "Quay lại {appName}",
        secondaryActionLabel: "Thử lại từ đầu",
      },
      client_disabled: {
        code: "client_disabled",
        recoverable: false,
        title: "Đăng nhập với Atum cho {appName} đang tạm đóng",
        body: "Cổng đăng nhập Atum dành cho {appName} hiện đang tạm ngưng hoặc chưa được bật. Dữ liệu hiện có của bạn không bị ảnh hưởng.",
        recoveryGuidance:
          "Hãy quay lại {appName} và đăng nhập bằng các phương thức khác sẵn có trên ứng dụng.",
        primaryActionLabel: "Quay lại {appName}",
        secondaryActionLabel: "Đóng trang này",
      },
      cohort_not_eligible: {
        code: "cohort_not_eligible",
        recoverable: true,
        title: "Tài khoản này chưa nằm trong nhóm thử nghiệm",
        body: "Tính năng Đăng nhập với Atum cho {appName} đang được mở dần theo từng nhóm và chưa khả dụng cho tài khoản Atum này.",
        recoveryGuidance:
          "Không có thay đổi nào được thực hiện. Bạn có thể đổi sang tài khoản Atum khác đã được cấp quyền, hoặc quay lại {appName} để đăng nhập bình thường.",
        primaryActionLabel: "Quay lại {appName}",
        secondaryActionLabel: "Đổi tài khoản Atum",
      },
      expired_interaction: {
        code: "expired_interaction",
        recoverable: true,
        title: "Phiên xác nhận đã hết hạn",
        body: "Yêu cầu đăng nhập này đã quá thời gian chờ hoặc đã được xử lý ở một thẻ trình duyệt khác.",
        recoveryGuidance:
          "Để đảm bảo an toàn, mỗi phiên xác nhận chỉ có hiệu lực trong vài phút. Hãy quay lại {appName} và bấm đăng nhập lại từ đầu.",
        primaryActionLabel: "Quay lại {appName}",
        secondaryActionLabel: "Thử lại",
      },
      cookie_blocked: {
        code: "cookie_blocked",
        recoverable: true,
        title: "Trình duyệt đang chặn cookie bảo mật",
        body: "Atum ID cần một cookie bảo mật cùng nguồn để xác nhận yêu cầu này đến từ chính trình duyệt của bạn, nhưng trình duyệt hiện không gửi kèm cookie đó.",
        recoveryGuidance:
          "Hãy bật cookie cho id.atumplatform.com, tắt chế độ chặn nghiêm ngặt hoặc mở lại trang bằng Safari / Chrome thay vì trình duyệt tích hợp trong ứng dụng.",
        primaryActionLabel: "Quay lại {appName}",
        secondaryActionLabel: "Thử lại sau khi bật cookie",
      },
      upstream_unavailable: {
        code: "upstream_unavailable",
        recoverable: true,
        title: "Dịch vụ xác thực Atum tạm thời không phản hồi",
        body: "Hệ thống xác thực của Atum đang gặp gián đoạn tạm thời nên chưa thể hoàn tất bước đăng nhập này.",
        recoveryGuidance:
          "Tài khoản của bạn vẫn an toàn và chưa có gì thay đổi. Bạn có thể đợi ít phút rồi thử lại, hoặc quay lại {appName} dùng cách đăng nhập khác.",
        primaryActionLabel: "Thử lại",
        secondaryActionLabel: "Quay lại {appName}",
      },
      invalid_request: {
        code: "invalid_request",
        recoverable: true,
        title: "Yêu cầu đăng nhập không hợp lệ",
        body: "Đường dẫn đăng nhập này bị thiếu thông tin bắt buộc, đã bị chỉnh sửa hoặc không khớp cấu hình bảo mật của {appName}.",
        recoveryGuidance:
          "Vì lý do an toàn, Atum đã dừng yêu cầu này. Hãy quay lại {appName} và bắt đầu lại từ nút đăng nhập chính thức.",
        primaryActionLabel: "Quay lại {appName}",
        secondaryActionLabel: "Đóng trang này",
      },
      rate_limited: {
        code: "rate_limited",
        recoverable: true,
        title: "Bạn đã thử quá nhiều lần trong thời gian ngắn",
        body: "Để bảo vệ tài khoản của bạn, Atum đang tạm giới hạn các yêu cầu đăng nhập liên tiếp.",
        recoveryGuidance:
          "Vui lòng đợi vài phút rồi thử lại, hoặc quay lại {appName} để đăng nhập bằng phương thức khác.",
        primaryActionLabel: "Quay lại {appName}",
        secondaryActionLabel: "Thử lại sau ít phút",
      },
      generic_error: {
        code: "generic_error",
        recoverable: true,
        title: "Chưa thể hoàn tất đăng nhập với Atum",
        body: "Đã xảy ra sự cố không mong muốn phía hệ thống trước khi bước xác nhận kết thúc. Chưa có liên kết tài khoản nào bị thay đổi.",
        recoveryGuidance:
          "Bạn có thể thử lại ngay, hoặc quay lại {appName} để chọn cách đăng nhập khác.",
        primaryActionLabel: "Thử lại",
        secondaryActionLabel: "Quay lại {appName}",
      },
    },
  },
  en: {
    chrome: {
      eyebrow: "Atum ID",
      codeLabel: "Status code: {code}",
      backToAppFallback: "Back to app",
      tryAgain: "Try again",
      switchAccount: "Switch Atum account",
      supportNote:
        "If this keeps happening, you can always return to the app and use another sign-in option.",
    },
    errors: {
      access_denied: {
        code: "access_denied",
        recoverable: true,
        title: "You chose not to connect",
        body: "Atum sent nothing to {appName}, and no account was created or changed.",
        recoveryGuidance:
          "You can return to {appName} to sign in another way, or start over anytime if you change your mind.",
        primaryActionLabel: "Back to {appName}",
        secondaryActionLabel: "Start again",
      },
      client_disabled: {
        code: "client_disabled",
        recoverable: false,
        title: "Sign in with Atum is currently paused for {appName}",
        body: "Atum sign-in for {appName} is temporarily disabled or not yet turned on. Your existing account data is untouched.",
        recoveryGuidance:
          "Return to {appName} and use one of the other sign-in options available there.",
        primaryActionLabel: "Back to {appName}",
        secondaryActionLabel: "Close this tab",
      },
      cohort_not_eligible: {
        code: "cohort_not_eligible",
        recoverable: true,
        title: "This account is not in the preview yet",
        body: "Sign in with Atum for {appName} is rolling out in stages and is not yet open for this Atum account.",
        recoveryGuidance:
          "Nothing was changed. You can switch to another eligible Atum account, or return to {appName} and sign in normally.",
        primaryActionLabel: "Back to {appName}",
        secondaryActionLabel: "Switch Atum account",
      },
      expired_interaction: {
        code: "expired_interaction",
        recoverable: true,
        title: "This sign-in step expired",
        body: "This confirmation timed out or was already completed in another browser tab.",
        recoveryGuidance:
          "For your security, each sign-in step stays valid for only a few minutes. Return to {appName} and start sign-in again.",
        primaryActionLabel: "Back to {appName}",
        secondaryActionLabel: "Try again",
      },
      cookie_blocked: {
        code: "cookie_blocked",
        recoverable: true,
        title: "Your browser blocked a security cookie",
        body: "Atum ID needs a first-party security cookie to keep this request bound to your browser, but the cookie was not received.",
        recoveryGuidance:
          "Allow cookies for id.atumplatform.com, turn off strict tracking/private blocking, or open the page in Safari or Chrome instead of an in-app browser.",
        primaryActionLabel: "Back to {appName}",
        secondaryActionLabel: "Try again after allowing cookies",
      },
      upstream_unavailable: {
        code: "upstream_unavailable",
        recoverable: true,
        title: "Atum authentication is temporarily unavailable",
        body: "Atum’s authentication service could not be reached to finish this sign-in.",
        recoveryGuidance:
          "Your account is safe and nothing was changed. Wait a moment and try again, or return to {appName} to sign in another way.",
        primaryActionLabel: "Try again",
        secondaryActionLabel: "Back to {appName}",
      },
      invalid_request: {
        code: "invalid_request",
        recoverable: true,
        title: "This sign-in request could not be verified",
        body: "The sign-in link is missing required details, was altered, or does not match {appName}’s registered security settings.",
        recoveryGuidance:
          "For your safety, Atum stopped this request. Return to {appName} and start from the official sign-in button.",
        primaryActionLabel: "Back to {appName}",
        secondaryActionLabel: "Close this tab",
      },
      rate_limited: {
        code: "rate_limited",
        recoverable: true,
        title: "Too many sign-in attempts",
        body: "To protect your account, Atum has temporarily paused rapid sign-in attempts.",
        recoveryGuidance:
          "Please wait a few minutes before trying again, or return to {appName} to use another sign-in option.",
        primaryActionLabel: "Back to {appName}",
        secondaryActionLabel: "Try again shortly",
      },
      generic_error: {
        code: "generic_error",
        recoverable: true,
        title: "Could not finish signing in with Atum",
        body: "Something went wrong on our side before confirmation completed. No account link was changed.",
        recoveryGuidance:
          "You can try again now, or return to {appName} and choose another sign-in method.",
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
