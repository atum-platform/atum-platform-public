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
    whatIsSharedBullets: readonly [string, string];
    whatIsNotSharedHeading: string;
    whatIsNotSharedBullets: readonly [string, string, string];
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
      pageTitle: "Xác nhận tiếp tục tới {appName} · Atum ID",
      languageSwitchLabel: "English",
      languageSwitchAria: "Chuyển ngôn ngữ sang tiếng Anh",
      securityNote: "Bạn đang ở trang xác thực chính thức của Atum.",
    },
    accountBanner: {
      sectionLabel: "Tài khoản Atum hiện tại",
      signedInAs: "Đang đăng nhập bằng {handle}",
      signedInAsFallback: "Đang đăng nhập tài khoản Atum của bạn",
      verifyAccountHint:
        "Hãy kiểm tra đúng tài khoản Atum bạn muốn dùng trước khi tiếp tục.",
      switchAccountButton: "Đổi tài khoản",
      switchAccountHelper:
        "Muốn dùng tài khoản Atum khác? Bạn sẽ đăng nhập lại rồi quay về bước xác nhận này.",
      switchingStatus: "Đang mở trang đăng nhập Atum…",
      freshAuthNotice:
        "Vì bước này tạo hoặc thay đổi liên kết tài khoản, Atum đã yêu cầu bạn xác minh lại phiên đăng nhập.",
    },
    header: {
      title: "Tiếp tục tới {appName}",
      subtitleFirstLink:
        "Xác nhận để liên kết tài khoản Atum của bạn với {appName}.",
      subtitleReturning:
        "Xác nhận để tiếp tục đăng nhập vào {appName} bằng tài khoản Atum đã kết nối.",
      subtitleReconnect:
        "Tài khoản Atum của bạn và {appName} trước đây đã ngắt kết nối. Xác nhận nếu bạn muốn kết nối lại.",
      subtitleUpdatedConsent:
        "Nội dung đồng ý kết nối với {appName} đã được cập nhật. Vui lòng xem lại trước khi tiếp tục.",
    },
    accountTerms: {
      defaultChecked: false,
      heading: "Điều khoản & quyền riêng tư tài khoản Atum",
      badgeRequired: "Riêng cho tài khoản Atum",
      summary:
        "Áp dụng cho tài khoản Atum do {atumController} vận hành. Mục này tách biệt hoàn toàn với việc kết nối tới {appName}.",
      checkboxLabel:
        "Tôi xác nhận mình từ 18 tuổi trở lên và đồng ý với Điều khoản sử dụng cùng Chính sách quyền riêng tư của tài khoản Atum.",
      termsLinkText: "Điều khoản sử dụng Atum",
      privacyLinkText: "Chính sách quyền riêng tư Atum",
      separationNote:
        "Xác nhận mục này chỉ áp dụng cho tài khoản Atum của bạn và không tự động kết nối hay chia sẻ dữ liệu với {appName}.",
      preSignupNotice:
        "Thông báo về điều khoản và quyền riêng tư của tài khoản Atum được hiển thị trước khi tạo tài khoản. Nếu tài khoản chưa có ghi nhận cho phiên bản hiện tại, bạn xác nhận riêng tại đây.",
      validationRequired:
        "Vui lòng đánh dấu đồng ý Điều khoản sử dụng và Chính sách quyền riêng tư của tài khoản Atum để tiếp tục.",
    },
    appConnection: {
      defaultChecked: false,
      heading: "Kết nối với {appName}",
      badgeOptional: "Lựa chọn riêng cho {appName}",
      controllerDisclosure:
        "{appName} do {appController} vận hành. Bạn có thể xem chính sách riêng của ứng dụng trước khi quyết định.",
      whatIsSharedHeading: "Thông tin Atum gửi tới {appName}",
      whatIsSharedBullets: [
        "Một mã định danh ẩn danh chỉ dùng riêng cho {appName} (không dùng để theo dõi bạn ở ứng dụng khác).",
        "Trạng thái kết nối và mã đối chiếu dùng một lần (khi bạn tạo liên kết mới).",
      ],
      whatIsNotSharedHeading: "Không chia sẻ mặc định",
      whatIsNotSharedBullets: [
        "Không gửi email, số điện thoại, thông tin tài khoản Google/Apple hay tên định danh Atum của bạn.",
        "Không gửi ngược thông tin ngày sinh, cuộc trò chuyện hay nội dung luận giải từ {appName} về Atum.",
        "Không tự cấp quyền bot, quyền đọc trí nhớ chung hay quyền tự mở ứng dụng.",
      ],
      checkboxLabel:
        "Tôi đồng ý để Atum gửi mã định danh ẩn danh riêng cho {appName} nhằm đăng nhập và liên kết tài khoản.",
      appTermsLinkText: "Điều khoản của {appName}",
      appPrivacyLinkText: "Chính sách quyền riêng tư của {appName}",
      declineConsequence:
        "Nếu bạn từ chối hoặc hủy, Atum không gửi thông tin nào tới {appName} và không tạo tài khoản mới. Bạn có thể ngắt kết nối bất cứ lúc nào trong phần Ứng dụng đã kết nối.",
      validationRequired:
        "Vui lòng đánh dấu đồng ý kết nối với {appName}, hoặc bấm Từ chối để quay lại mà không kết nối.",
    },
    actions: {
      continue: "Tiếp tục tới {appName}",
      continuing: "Đang xác nhận…",
      decline: "Từ chối và quay lại",
      cancel: "Hủy",
      switchAccount: "Đổi tài khoản Atum",
    },
    receiptNotice: {
      recordSummary:
        "Atum lưu lại thời điểm, ngôn ngữ và phiên bản nội dung bạn đã xác nhận cho từng mục riêng biệt.",
      withdrawalHint:
        "Bạn có thể xem lại hoặc ngắt kết nối ứng dụng bất cứ lúc nào trong cài đặt tài khoản Atum.",
      versionLabel: "Phiên bản nội dung: {copyVersion}",
    },
    states: {
      loadingTitle: "Đang kiểm tra yêu cầu đăng nhập…",
      loadingBody: "Vui lòng đợi trong giây lát. Không có thay đổi nào được thực hiện cho đến khi bạn xác nhận.",
      sessionExpiredInline:
        "Phiên xác nhận này đã hết hạn. Vui lòng quay lại {appName} và bắt đầu lại.",
      formSubmitError:
        "Chưa thể gửi xác nhận lúc này. Chưa có liên kết nào bị thay đổi — bạn thử lại nhé.",
      csrfMismatchError:
        "Trang xác nhận đã cũ hoặc vừa được mở ở một thẻ khác. Hãy tải lại hoặc bắt đầu lại từ {appName}.",
    },
  },
  en: {
    chrome: {
      brandName: "Atum ID",
      eyebrow: "Sign in with Atum",
      pageTitle: "Confirm continuing to {appName} · Atum ID",
      languageSwitchLabel: "Tiếng Việt",
      languageSwitchAria: "Switch language to Vietnamese",
      securityNote: "You are on the official Atum sign-in page.",
    },
    accountBanner: {
      sectionLabel: "Current Atum account",
      signedInAs: "Signed in as {handle}",
      signedInAsFallback: "Signed in to your Atum account",
      verifyAccountHint:
        "Check that this is the Atum account you want to use before continuing.",
      switchAccountButton: "Switch account",
      switchAccountHelper:
        "Want to use a different Atum account? You will sign in again and return to this step.",
      switchingStatus: "Opening Atum sign-in…",
      freshAuthNotice:
        "Because this step creates or updates an account link, Atum asked you to confirm your sign-in again.",
    },
    header: {
      title: "Continue to {appName}",
      subtitleFirstLink:
        "Confirm to connect your Atum account with {appName}.",
      subtitleReturning:
        "Confirm to sign in to {appName} with your connected Atum account.",
      subtitleReconnect:
        "Your Atum account and {appName} were previously disconnected. Confirm if you want to reconnect.",
      subtitleUpdatedConsent:
        "The consent notice for {appName} has been updated. Please review it before continuing.",
    },
    accountTerms: {
      defaultChecked: false,
      heading: "Atum account Terms & Privacy",
      badgeRequired: "Atum account only",
      summary:
        "Applies to your Atum account operated by {atumController}. This acknowledgement is separate from connecting to {appName}.",
      checkboxLabel:
        "I confirm I am 18 or older and agree to the Atum account Terms of Service and Privacy Policy.",
      termsLinkText: "Atum Terms of Service",
      privacyLinkText: "Atum Privacy Policy",
      separationNote:
        "Checking this box applies only to your Atum account and does not connect you to or share anything with {appName}.",
      preSignupNotice:
        "Atum account terms and privacy notices are presented before account creation. When a current-version record is missing, you confirm it separately here.",
      validationRequired:
        "Please check the box agreeing to the Atum account Terms of Service and Privacy Policy to continue.",
    },
    appConnection: {
      defaultChecked: false,
      heading: "Connect with {appName}",
      badgeOptional: "Separate choice for {appName}",
      controllerDisclosure:
        "{appName} is operated by {appController}. You can review the app’s own policies before deciding.",
      whatIsSharedHeading: "What Atum shares with {appName}",
      whatIsSharedBullets: [
        "An app-specific pairwise anonymous ID unique to {appName} (it cannot track you across other apps).",
        "Connection status and a one-time confirmation reference (when creating a new link).",
      ],
      whatIsNotSharedHeading: "Not shared by default",
      whatIsNotSharedBullets: [
        "Your email address, phone number, Google or Apple account details, or Atum handle are never sent.",
        "Birth details, conversations, charts, or readings inside {appName} are not sent back to Atum.",
        "Does not grant bot access, shared-memory access, or automatic app-launch permissions.",
      ],
      checkboxLabel:
        "I agree to let Atum share an app-specific anonymous identifier with {appName} to sign in and link my account.",
      appTermsLinkText: "{appName} Terms",
      appPrivacyLinkText: "{appName} Privacy Policy",
      declineConsequence:
        "If you decline or cancel, Atum shares nothing with {appName} and creates no new account. You can disconnect anytime under Connected apps.",
      validationRequired:
        "Please check the box to connect with {appName}, or choose Decline to go back without connecting.",
    },
    actions: {
      continue: "Continue to {appName}",
      continuing: "Confirming…",
      decline: "Decline and go back",
      cancel: "Cancel",
      switchAccount: "Switch Atum account",
    },
    receiptNotice: {
      recordSummary:
        "Atum records the timestamp, language, and notice version for each choice separately.",
      withdrawalHint:
        "You can review or disconnect apps anytime in your Atum account settings.",
      versionLabel: "Notice version: {copyVersion}",
    },
    states: {
      loadingTitle: "Checking your sign-in request…",
      loadingBody:
        "Just a moment. Nothing is shared or changed until you confirm.",
      sessionExpiredInline:
        "This confirmation step has expired. Return to {appName} and start again.",
      formSubmitError:
        "We could not submit your choice right now. No connection was changed — please try again.",
      csrfMismatchError:
        "This confirmation page is out of date or was superseded in another tab. Reload or start again from {appName}.",
    },
  },
};
