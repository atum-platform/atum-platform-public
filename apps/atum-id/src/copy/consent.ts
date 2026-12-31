import type { Locale } from "./version.js";

/**
 * Structured copy contract for the hosted Atum ID authorization & consent screens
 * (`https://id.atumplatform.com/`).
 *
 * Every string is a plain template using `{token}` placeholders so the entire
 * bundle is 100% JSON-serializable for deterministic SHA-256 digesting
 * (Master Plan §§2.2.5–2.2.6, §3.4 V1–V3).
 */
export interface AtumIdConsentCopy {
  chrome: {
    brandName: string;
    eyebrow: string;
    pageTitle: string;
    languageSwitchLabel: string;
    languageSwitchAria: string;
    securityNote: string;
  };
  accountBanner: {
    sectionLabel: string;
    signedInAs: string;
    signedInAsFallback: string;
    verifyAccountHint: string;
    switchAccountButton: string;
    switchAccountHelper: string;
    switchingStatus: string;
    freshAuthNotice: string;
  };
  header: {
    title: string;
    subtitleFirstLink: string;
    subtitleReturning: string;
    subtitleReconnect: string;
    subtitleUpdatedConsent: string;
  };
  /**
   * Checkbox #1 — strictly separate from per-app connection consent.
   * Shown whenever the user has not yet acknowledged the current Atum account
   * Terms & Privacy version. Always unticked by default (`defaultChecked: false`).
   */
  accountTerms: {
    defaultChecked: false;
    heading: string;
    badgeRequired: string;
    summary: string;
    checkboxLabel: string;
    termsLinkText: string;
    privacyLinkText: string;
    separationNote: string;
    preSignupNotice: string;
    validationRequired: string;
  };
  /**
   * Checkbox #2 — strictly unbundled per-app connection consent.
   * Always unticked by default (`defaultChecked: false`). Explains pairwise
   * anonymous ID only (zero email/phone/birth data/Moon readings shared back
   * to Atum by default; no implicit bot/memory/launch grants; declining returns
   * `access_denied` cleanly).
   */
  appConnection: {
    defaultChecked: false;
    heading: string;
    badgeOptional: string;
    controllerDisclosure: string;
    whatIsSharedHeading: string;
    whatIsSharedBullets: readonly [string];
    whatIsNotSharedHeading: string;
    whatIsNotSharedBullets: readonly [string, string];
    checkboxLabel: string;
    appTermsLinkText: string;
    appPrivacyLinkText: string;
    declineConsequence: string;
    validationRequired: string;
  };
  actions: {
    continue: string;
    continuing: string;
    decline: string;
    cancel: string;
    switchAccount: string;
  };
  receiptNotice: {
    recordSummary: string;
    withdrawalHint: string;
    versionLabel: string;
  };
  states: {
    loadingTitle: string;
    loadingBody: string;
    sessionExpiredInline: string;
    formSubmitError: string;
    csrfMismatchError: string;
  };
}

export const ATUM_ID_CONSENT_COPY: Record<Locale, AtumIdConsentCopy> = {
  vi: {
    chrome: {
      brandName: "Atum ID",
      eyebrow: "Đăng nhập với Atum",
      pageTitle: "Tiếp tục tới {appName} · Atum ID",
      languageSwitchLabel: "English",
      languageSwitchAria: "Chuyển sang tiếng Anh",
      securityNote: "Trang xác thực chính thức của Atum.",
    },
    accountBanner: {
      sectionLabel: "Tài khoản Atum",
      signedInAs: "{handle}",
      signedInAsFallback: "Tài khoản Atum của bạn",
      verifyAccountHint: "Hãy kiểm tra đúng tài khoản Atum bạn muốn dùng.",
      switchAccountButton: "Đổi tài khoản",
      switchAccountHelper: "Bạn có thể đổi tài khoản bất kỳ lúc nào rồi quay lại bước này.",
      switchingStatus: "Đang mở đăng nhập Atum…",
      freshAuthNotice: "Atum vừa xác minh lại đăng nhập của bạn cho bước kết nối này.",
    },
    header: {
      title: "Tiếp tục tới {appName}",
      subtitleFirstLink: "Kết nối nhanh tài khoản Atum của bạn với {appName}.",
      subtitleReturning: "Đăng nhập nhanh bằng tài khoản Atum của bạn.",
      subtitleReconnect: "Kết nối lại tài khoản Atum của bạn với {appName}.",
      subtitleUpdatedConsent:
        "Nội dung kết nối với {appName} vừa cập nhật — xem lại trước khi tiếp tục nhé.",
    },
    accountTerms: {
      defaultChecked: false,
      heading: "Điều khoản Atum",
      badgeRequired: "Chi tiết",
      summary: "Atum · {atumController}",
      checkboxLabel:
        "Tôi từ 18 tuổi trở lên và đồng ý Điều khoản và Quyền riêng tư của Atum.",
      termsLinkText: "Điều khoản",
      privacyLinkText: "Quyền riêng tư",
      separationNote:
        "Mục này chỉ áp dụng cho tài khoản Atum, tách biệt hoàn toàn với việc kết nối tới {appName}.",
      preSignupNotice:
        "Điều khoản tài khoản Atum được hiển thị trước khi tạo tài khoản; bạn xác nhận riêng tại đây khi phiên bản hiện tại chưa được ghi nhận.",
      validationRequired:
        "Vui lòng tích đồng ý Điều khoản và Quyền riêng tư của Atum để tiếp tục.",
    },
    appConnection: {
      defaultChecked: false,
      heading: "Kết nối với {appName}",
      badgeOptional: "Chi tiết",
      controllerDisclosure: "{appName} · {appController}",
      whatIsSharedHeading: "Chỉ chia sẻ",
      whatIsSharedBullets: [
        "Chỉ dùng mã ẩn danh và trạng thái kết nối để đăng nhập — không chia sẻ email hay SĐT.",
      ],
      whatIsNotSharedHeading: "Không chia sẻ",
      whatIsNotSharedBullets: [
        "Email, SĐT, tài khoản Google/Apple hay tên Atum.",
        "Ngày sinh, trò chuyện, luận giải hay quyền bot/trí nhớ.",
      ],
      checkboxLabel: "Tôi đồng ý kết nối tài khoản Atum với {appName}.",
      appTermsLinkText: "Điều khoản",
      appPrivacyLinkText: "Quyền riêng tư",
      declineConsequence:
        "Nếu từ chối, Atum không gửi dữ liệu nào tới {appName} và không tạo tài khoản mới. Bạn có thể ngắt kết nối bất cứ lúc nào.",
      validationRequired:
        "Vui lòng tích đồng ý kết nối với {appName}, hoặc bấm Từ chối.",
    },
    actions: {
      continue: "Tiếp tục tới {appName}",
      continuing: "Đang tiếp tục…",
      decline: "Từ chối",
      cancel: "Hủy",
      switchAccount: "Đổi tài khoản",
    },
    receiptNotice: {
      recordSummary:
        "Atum lưu thời điểm, ngôn ngữ và phiên bản nội dung bạn xác nhận cho từng mục riêng biệt.",
      withdrawalHint:
        "Bạn có thể xem lại hoặc ngắt kết nối ứng dụng bất cứ lúc nào trong cài đặt Atum.",
      versionLabel: "Phiên bản: {copyVersion}",
    },
    states: {
      loadingTitle: "Đang kiểm tra…",
      loadingBody: "Chờ chút nhé — chưa có gì thay đổi cho đến khi bạn xác nhận.",
      sessionExpiredInline:
        "Phiên xác nhận đã hết hạn. Quay lại {appName} để bắt đầu lại nhé.",
      formSubmitError:
        "Chưa gửi được lúc này. Chưa có gì thay đổi — bạn thử lại nhé.",
      csrfMismatchError:
        "Trang này đã cũ hoặc vừa mở ở thẻ khác. Hãy tải lại hoặc bắt đầu lại từ {appName}.",
    },
  },
  en: {
    chrome: {
      brandName: "Atum ID",
      eyebrow: "Sign in with Atum",
      pageTitle: "Continue to {appName} · Atum ID",
      languageSwitchLabel: "Tiếng Việt",
      languageSwitchAria: "Switch to Vietnamese",
      securityNote: "Official Atum sign-in page.",
    },
    accountBanner: {
      sectionLabel: "Atum account",
      signedInAs: "{handle}",
      signedInAsFallback: "Your Atum account",
      verifyAccountHint: "Make sure this is the Atum account you want to use.",
      switchAccountButton: "Switch account",
      switchAccountHelper: "You can switch accounts anytime and return to this step.",
      switchingStatus: "Opening Atum sign-in…",
      freshAuthNotice: "Atum re-verified your sign-in for this connection.",
    },
    header: {
      title: "Continue to {appName}",
      subtitleFirstLink: "Quickly connect your Atum account with {appName}.",
      subtitleReturning: "Sign in quickly with your Atum account.",
      subtitleReconnect: "Reconnect your Atum account with {appName}.",
      subtitleUpdatedConsent:
        "The connection notice for {appName} was updated — please review it to continue.",
    },
    accountTerms: {
      defaultChecked: false,
      heading: "Atum Terms",
      badgeRequired: "Details",
      summary: "Atum · {atumController}",
      checkboxLabel: "I am 18+ and agree to Atum’s Terms and Privacy Policy.",
      termsLinkText: "Terms",
      privacyLinkText: "Privacy",
      separationNote:
        "Applies only to your Atum account and stays completely separate from connecting to {appName}.",
      preSignupNotice:
        "Atum account terms are shown before account creation; you confirm them separately here when no current-version record exists.",
      validationRequired: "Please agree to Atum’s Terms and Privacy Policy to continue.",
    },
    appConnection: {
      defaultChecked: false,
      heading: "Connect with {appName}",
      badgeOptional: "Details",
      controllerDisclosure: "{appName} · {appController}",
      whatIsSharedHeading: "Shared",
      whatIsSharedBullets: [
        "Uses only an anonymous ID and connection status to sign in — never your email or phone.",
      ],
      whatIsNotSharedHeading: "Not shared",
      whatIsNotSharedBullets: [
        "Email, phone, Google/Apple details, or your Atum handle.",
        "Birth data, chats, readings, or bot/memory access.",
      ],
      checkboxLabel: "I agree to connect my Atum account with {appName}.",
      appTermsLinkText: "Terms",
      appPrivacyLinkText: "Privacy",
      declineConsequence:
        "If you decline, Atum shares nothing with {appName} and creates no account. You can disconnect anytime.",
      validationRequired:
        "Please check the box to connect with {appName}, or choose Decline.",
    },
    actions: {
      continue: "Continue to {appName}",
      continuing: "Continuing…",
      decline: "Decline",
      cancel: "Cancel",
      switchAccount: "Switch account",
    },
    receiptNotice: {
      recordSummary:
        "Atum records the time, language, and notice version for each choice separately.",
      withdrawalHint:
        "You can review or disconnect apps anytime in your Atum settings.",
      versionLabel: "Version: {copyVersion}",
    },
    states: {
      loadingTitle: "Checking your request…",
      loadingBody: "Just a moment — nothing changes until you confirm.",
      sessionExpiredInline: "This step expired. Return to {appName} to start again.",
      formSubmitError:
        "Couldn’t send your choice right now. Nothing changed — please try again.",
      csrfMismatchError:
        "This page is out of date or opened in another tab. Reload or start again from {appName}.",
    },
  },
};
