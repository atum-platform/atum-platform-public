export type Locale = "vi" | "en";

type Messages = {
  languageToggle: string;
  shell: {
    primaryNavigation: string;
    conversationsAction: string;
    backToConversations: string;
    settingsAction: string;
    conversations: string;
    conversationActions: string;
    archive: string;
    unarchive: string;
    archived: string;
    archiveFailed: string;
    specialistConversation: string;
    humanConversation: string;
    aiSpecialist: string;
    person: string;
    anonymousConversation: string;
    cannotSendConversation: string;
    context: string;
    startConversation: (name: string) => string;
    messagesAppear: string;
    messageSpecialist: (name: string) => string;
    messagePerson: (name: string) => string;
    messageLabel: string;
    composerHint: string;
    send: string;
    loading: string;
    noConversations: string;
    loadFailed: string;
    sendFailed: string;
    sendingMessage: string;
    retry: string;
    typing: string;
    delivered: string;
    read: string;
    unreadMessages: (count: number) => string;
    completionBadge: (count: number) => string;
    completionAnnounce: (name: string) => string;
    loadingHistory: string;
    recalledMessage: string;
    recall: string;
    recallFailed: string;
    reply: string;
    replyingTo: string;
    cancelReply: string;
    originalMessage: string;
    showOriginalMessage: string;
    react: string;
    forward: string;
    forwarded: string;
    forwardMessage: string;
    chooseConversation: string;
    forwardSucceeded: string;
    forwardFailed: string;
    noForwardTargets: string;
    closeForward: string;
    screen: string;
    close: string;
    contextArtifacts: string;
    contextDescription: string;
    activity: string;
    noActivity: string;
    progressRunning: string;
    progressDone: string;
    progressFailed: string;
    contacts: string;
    myQr: string;
    savedContacts: string;
    noContacts: string;
    findPeople: string;
    searchPlaceholder: string;
    search: string;
    noExactMatch: string;
    searchLimited: string;
    saveContact: string;
    contactDetails: string;
    alias: string;
    aliasPlaceholder: string;
    save: string;
    message: string;
    members: string;
    mediaAndFiles: string;
    comingSoon: string;
    notifyAtLaunch: string;
    interestRecorded: string;
    interestFailed: string;
    specialistUnavailable: (name: string) => string;
    openingConversation: string;
    conversationCreateFailed: string;
    willHelpWith: string;
    verified: string;
    turnFailed: string;
    turnFailedMemoryChanged: string;
    turnFailedTimeout: string;
    turnFailedIncompatible: string;
    turnFailedAuthority: string;
    turnFailedInvalidResponse: string;
    memorySuppliedAttribution: (app: string) => string;
    memoryUseUnconfirmed: (app: string) => string;
    grantDenied: (app: string) => string;
    grantAppAccess: (app: string) => string;
    grantNotNow: string;
    grantOffline: string;
    memoryGrantConfirmed: (app: string) => string;
    memoryReturnConversation: string;
    memoryScopeUnavailable: (app: string) => string;
    firstRunPreparing: string;
    specialistWorking: (name: string) => string;
    mentionHint: (name: string) => string;
    assistantOf: (name: string) => string;
    notes: string;
    noNotes: string;
    noNotesHint: string;
    artifactsUnavailable: string;
    artifactGenerating: string;
    artifactOpen: string;
    artifactBack: string;
    artifactNewWindow: string;
    workspace: string;
    viewer: string;
    files: string;
    workspaceLocal: string;
    workspaceLocalAria: string;
    localIntroTitle: string;
    localIntroBody: string;
    localIntroPrivacy: string;
    localContinue: string;
    localRoot: string;
    localLoadingFolder: string;
    localName: string;
    localSize: string;
    localModified: string;
    localEmpty: string;
    localReadFailed: string;
    localRetry: string;
    localPartial: (count: number) => string;
    localLoadMore: string;
    localResync: string;
    localReload: string;
    localNoAccess: string;
    localDeniedBody: (folder: string, isRoot: boolean) => string;
    localDeniedHint: string;
    localCheckAgain: string;
    localOffline: string;
    localOfflineStale: (time: string) => string;
    localVersionSkew: string;
    localSelectedOne: (name: string) => string;
    localSelectedMany: (count: number) => string;
    localClearSelection: string;
    localSelectionLimit: string;
    localFolder: string;
    localSymlinkHint: string;
    localNoPreview: string;
    localPreviewLoading: string;
    localPreviewFailed: string;
    localPreviewTruncated: string;
    openInWorkspace: (title: string) => string;
    workspaceOpened: (title: string) => string;
    panelOpenedByApp: (app: string, title: string) => string;
    panelPreparingByApp: (app: string, title: string) => string;
    panelOpenFailed: (app: string, title: string) => string;
    panelUnsupportedResource: (app: string) => string;
    panelShow: string;
    panelReopen: string;
    conversationDetails: string;
    viewerEmpty: string;
    filesEmpty: string;
    loadingResource: string;
    resourceUnavailable: string;
    viewerLoadFailed: string;
    viewerOffline: string;
    openExternal: string;
    workspaceResize: string;
    settingsDescription: string;
    connectedApps: string;
    connectedAppsDescription: string;
    manageConnectedApps: string;
    language: string;
    vietnamese: string;
    english: string;
    sharedMemory: string;
    sharedMemoryDescription: string;
    sharedMemoryHonesty: string;
    sensitiveMemoryConfirm: string;
    noSharedMemory: string;
    memoryGrants: string;
    memoryCategory: (category: string) => string;
    normalMemory: string;
    sensitiveMemory: string;
    deleteMemory: string;
    memoryUpdateFailed: string;
    memoryLoadFailed: string;
    memoryUsedBy: (names: string) => string;
    memoryAllApps: string;
    memoryScopeQuestion: (app: string) => string;
    memoryScopeSummary: (entries: number, categories: number) => string;
    memoryManageAccess: (app: string) => string;
    memoryLoading: string;
    memoryEmpty: string;
    memoryLoadFailure: string;
    memoryShowingPrevious: string;
    memoryRetry: string;
    memorySignIn: string;
    memorySignInAction: string;
    memoryOffline: string;
    memoryPartial: (entries: number) => string;
    memoryVersionSkew: string;
    memoryRecordedAt: (time: string, date: string) => string;
    memoryAppClaimedDate: (app: string, date: string) => string;
    memoryAppClaimHint: (app: string) => string;
    memorySource: (app: string, category: string) => string;
    memorySensitiveKicker: string;
    memoryReveal: string;
    memoryHide: string;
    memorySensitiveHidden: string;
    memoryReadOnce: (app: string, date: string) => string;
    memoryReadMany: (app: string, count: number, date: string) => string;
    memoryReadManyAtLeast: (app: string, count: number, date: string) => string;
    memoryNoRecentRead: string;
    memoryDelete: string;
    memoryDeleteTitle: string;
    memoryDeleteBody: string;
    memoryDeleteConfirm: string;
    memoryDeleteFailure: string;
    memoryDeleteRetry: string;
    memoryZeroGrantsTitle: string;
    memoryZeroGrantsBody: string;
    memoryChooseGrant: string;
    memoryGrantFailure: (app: string) => string;
    memoryRevokeFailure: (app: string, category: string) => string;
    memoryRevokeRetry: string;
    memoryRevokeTitle: (app: string, category: string) => string;
    memoryRevokeNone: (app: string, category: string) => string;
    memoryRevokeMeasured: (app: string, count: number, category: string, date: string) => string;
    memoryRevokeUnknown: string;
    memoryRevokeFuture: string;
    memoryRevokeIrreversible: (app: string) => string;
    memoryGoBack: string;
    memoryRevokeConfirm: string;
    memoryRevokedHeading: string;
    memoryRevokedAt: (time: string, date: string) => string;
    memoryRevokedBlocked: (app: string) => string;
    memoryRevokedNotRecalled: (app: string, count: number) => string;
    memoryRevokedNotRecalledAtLeast: (app: string, count: number) => string;
    memoryRegrant: string;
    talkToSpecialist: (name: string) => string;
    shareMemoryWith: (name: string) => string;
    openConversation: string;
    notNow: string;
    introductionFailed: string;
    sessionLoading: string;
    sessionRunningState: string;
    sessionWaitingApproval: string;
    sessionStopping: string;
    sessionDetails: string;
    sessionDetailsShort: string;
    sessionStop: string;
    sessionRefreshFailed: (time: string) => string;
    sessionOffline: (time: string) => string;
    sessionOfflineStop: string;
    sessionUnknown: string;
    sessionStopFailed: string;
    sessionSignInRequired: string;
    sessionStopDenied: (device: string) => string;
    sessionStopRateLimited: (seconds: number) => string;
    sessionDone: (count: number) => string;
    sessionDoneWithoutTotal: string;
    sessionInterruptedReason: (reason: string, device: string) => string;
    sessionFailed: string;
    sessionFinishedSteps: (count: number) => string;
    sessionPendingSteps: (count: number) => string;
    sessionUnknownSteps: (count: number) => string;
    sessionReceiptsIncomplete: string;
    sessionReconciliation: (count: number) => string;
    sessionReconciliationIncomplete: string;
    sessionShowReceipts: string;
    sessionHideReceipts: string;
    sessionReceiptFallback: string;
    sessionReceiptOutcome: (outcome: string) => string;
    sessionRunAgain: string;
  };
  desktopAuth: {
    eyebrow: string;
    doneTitle: string;
    doneBody: string;
    deniedTitle: string;
    deniedBody: string;
    failedTitle: string;
    failedBody: string;
    openNow: string;
    openAgain: string;
  };
  login: {
    title: string;
    description: string;
    google: string;
    googleUnavailable: string;
    orEmail: string;
    email: string;
    password: string;
    signIn: string;
    signOut: string;
    signingIn: string;
    missingConfig: string;
    genericError: string;
    identifierConflict: string;
    identifierInvalid: string;
    identifierUnverified: string;
    membershipSuspended: string;
    membershipDeleted: string;
    membershipUnavailable: string;
    membershipPreparing: string;
    sessionExpired: string;
    legalBefore: string;
    legalTerms: string;
    legalAnd: string;
    legalPrivacy: string;
    legalAfter: string;
  };
  intake: {
    eyebrow: string;
    title: (name: string) => string;
    description: string;
    loading: string;
    loadFailed: string;
    retry: string;
    preferredName: string;
    preferredNamePlaceholder: string;
    dob: string;
    birthTime: string;
    birthCity: string;
    birthCityPlaceholder: string;
    gender: string;
    genderPlaceholder: string;
    required: string;
    submit: string;
    submitting: string;
    submitFailed: string;
  };
  assistantNaming: {
    eyebrow: string;
    title: string;
    description: string;
    nameLabel: string;
    namePlaceholder: string;
    handleLabel: string;
    handleHint: string;
    regenerateHandle: string;
    avatarLabel: string;
    avatarHint: string;
    changeAvatar: string;
    submit: string;
    submitting: string;
    submitFailed: string;
    skip: string;
  };
  claimLink: {
    nativeReturn: string;
    title: string;
    checking: string;
    prompt: (app: string) => string;
    detail: string;
    signIn: string;
    connect: string;
    cancel: string;
    connecting: string;
    connected: (app: string) => string;
    returnToApp: (app: string) => string;
    unusable: string;
    unavailable: string;
    returnUnavailable: string;
    wrongAccount: string;
    switchAccount: string;
    membershipRequired: string;
    finishSetup: string;
  };
  moonConnect: {
    eyebrow: string;
    title: string;
    description: string;
    connect: string;
    notNow: string;
    starting: string;
    error: string;
  };
  appLinks: {
    title: string;
    description: string;
    back: string;
    loading: string;
    loadError: string;
    retry: string;
    unavailable: string;
    membership: string;
    empty: string;
    connected: string;
    notConnected: string;
    disconnected: string;
    connect: string;
    reconnect: string;
    opening: string;
    connectError: string;
    connectUnavailable: (app: string) => string;
    disconnect: string;
    disconnectTitle: (app: string) => string;
    disconnectDetail: (app: string) => string;
    confirmDisconnect: string;
    disconnecting: string;
    disconnectError: string;
    cancel: string;
  };
  qr: {
    title: string; description: string; back: string; label: string; copy: string; share: string;
    copied: string; failed: string; shareTitle: string;
  };
  invite: {
    notFound: string; expired: string; exhausted: string; self: string; failed: string; offline: string;
    errorTitle: string; connectingTitle: string; connectingDescription: string; openAtum: string;
  };
};

export const messages: Record<Locale, Messages> = {
  vi: {
    languageToggle: "English",
    shell: {
      primaryNavigation: "Điều hướng chính",
      conversationsAction: "Cuộc trò chuyện",
      backToConversations: "Quay lại danh sách trò chuyện",
      settingsAction: "Cài đặt",
      conversations: "Cuộc trò chuyện",
      conversationActions: "Tùy chọn cuộc trò chuyện",
      archive: "Lưu trữ",
      unarchive: "Bỏ lưu trữ",
      archived: "Đã lưu trữ",
      archiveFailed: "Chưa thể cập nhật lưu trữ. Vui lòng thử lại.",
      specialistConversation: "Trò chuyện với chuyên gia",
      humanConversation: "Trò chuyện trực tiếp",
      aiSpecialist: "Chuyên gia AI",
      person: "Người dùng Atum",
      anonymousConversation: "Cuộc trò chuyện ẩn danh",
      cannotSendConversation: "Bạn không thể nhắn trong phòng này.",
      context: "Ngữ cảnh",
      startConversation: (name) => `Bắt đầu trò chuyện với ${name}`,
      messagesAppear: "Tin nhắn từ chuyên gia này sẽ xuất hiện tại đây.",
      messageSpecialist: (name) => `Nhắn cho ${name}`,
      messagePerson: (name) => `Nhắn cho ${name}`,
      messageLabel: "Tin nhắn",
      composerHint: "Nhấn Enter để gửi, Shift+Enter để xuống dòng.",
      send: "Gửi",
      loading: "Đang tải…",
      noConversations: "Chưa có cuộc trò chuyện nào.",
      loadFailed: "Không thể tải cuộc trò chuyện. Vui lòng thử lại.",
      sendFailed: "Không thể gửi tin nhắn. Vui lòng thử lại.",
      sendingMessage: "Đang gửi…",
      retry: "Thử lại",
      typing: "đang nhập…",
      delivered: "Đã gửi",
      read: "Đã xem",
      unreadMessages: (count) => `${count} tin nhắn chưa đọc`,
      completionBadge: (count) => `${count} việc đã xong, bạn chưa xem`,
      completionAnnounce: (name) => `Có việc vừa hoàn tất trong cuộc trò chuyện với ${name}.`,
      loadingHistory: "Đang tải tin nhắn cũ…",
      recalledMessage: "Tin nhắn đã được thu hồi",
      recall: "Thu hồi",
      recallFailed: "Không thể thu hồi tin nhắn. Tin nhắn có thể đã quá thời hạn cho phép.",
      reply: "Trả lời",
      replyingTo: "Đang trả lời",
      cancelReply: "Hủy trả lời",
      originalMessage: "Tin nhắn gốc",
      showOriginalMessage: "Xem tin nhắn gốc",
      react: "Bày tỏ cảm xúc",
      forward: "Chuyển tiếp",
      forwarded: "Đã chuyển tiếp",
      forwardMessage: "Chuyển tiếp tin nhắn",
      chooseConversation: "Chọn cuộc trò chuyện",
      forwardSucceeded: "Đã chuyển tiếp tin nhắn.",
      forwardFailed: "Không thể chuyển tiếp tin nhắn. Vui lòng thử lại.",
      noForwardTargets: "Không có cuộc trò chuyện khác để chuyển tiếp.",
      closeForward: "Đóng",
      screen: "Màn hình",
      close: "Đóng",
      contextArtifacts: "Ngữ cảnh và sản phẩm",
      contextDescription: "Sản phẩm và ngữ cảnh đang hoạt động của chuyên gia sẽ xuất hiện tại đây.",
      activity: "Hoạt động",
      noActivity: "Chưa có hoạt động nào trong cuộc trò chuyện này.",
      progressRunning: "Đang chạy…",
      progressDone: "Xong",
      progressFailed: "Thất bại",
      contacts: "Liên hệ",
      myQr: "Mã QR",
      savedContacts: "Liên hệ đã lưu",
      noContacts: "Bạn chưa lưu liên hệ nào.",
      findPeople: "Tìm người dùng",
      searchPlaceholder: "Số điện thoại hoặc tên Atum",
      search: "Tìm",
      noExactMatch: "Không tìm thấy kết quả chính xác.",
      searchLimited: "Bạn đã tìm quá nhiều lần. Hãy thử lại sau.",
      saveContact: "Lưu liên hệ",
      contactDetails: "Thông tin liên hệ",
      alias: "Tên gợi nhớ",
      aliasPlaceholder: "Đặt tên riêng cho liên hệ",
      save: "Lưu",
      message: "Nhắn tin",
      members: "Thành viên",
      mediaAndFiles: "Ảnh & File",
      comingSoon: "Sắp ra mắt",
      notifyAtLaunch: "Báo tôi khi ra mắt",
      interestRecorded: "Atum sẽ báo bạn khi chuyên gia này ra mắt.",
      interestFailed: "Chưa thể ghi nhận. Vui lòng thử lại.",
      specialistUnavailable: (name) => `${name} chưa nhận tin nhắn`,
      openingConversation: "Đang mở cuộc trò chuyện…",
      conversationCreateFailed: "Chưa thể mở cuộc trò chuyện. Vui lòng thử lại.",
      willHelpWith: "Bạn có thể cùng chuyên gia",
      verified: "Đã xác minh",
      turnFailed: "Mình lỡ nhịp mất rồi. Thử lại nhé?",
      turnFailedMemoryChanged: "Trí nhớ chung đã thay đổi trong lúc {app} trả lời, nên Atum đã dừng phản hồi đó. Bạn có thể thử lại.",
      turnFailedTimeout: "{app} đang mất nhiều thời gian hơn dự kiến. Bạn có thể thử lại.",
      turnFailedIncompatible: "{app} tạm thời chưa dùng được trong Atum. Vui lòng thử lại sau khi hệ thống được cập nhật.",
      turnFailedAuthority: "Atum chưa kết nối an toàn được với {app}. Vui lòng thử lại sau.",
      turnFailedInvalidResponse: "Phản hồi của {app} chưa hoàn tất an toàn, nên Atum không hiển thị nội dung dở dang. Bạn có thể thử lại.",
      memorySuppliedAttribution: (app) => `${app} đã dùng trí nhớ chung bạn cho phép cho phản hồi này.`,
      memoryUseUnconfirmed: (app) => `Atum chưa xác nhận được câu trả lời này của ${app} có dùng trí nhớ chung hay không.`,
      grantDenied: (app) => `${app} chưa được đọc một nhóm trong trí nhớ chung, nên câu trả lời này chưa đầy đủ.`,
      grantAppAccess: (app) => `Cấp quyền cho ${app}`,
      grantNotNow: "Để sau",
      grantOffline: "Cần kết nối để cấp quyền.",
      memoryGrantConfirmed: (app) => `Đã cấp quyền. Câu trả lời vừa rồi không đổi — hãy hỏi lại để ${app} dùng thông tin này.`,
      memoryReturnConversation: "Quay lại cuộc trò chuyện",
      memoryScopeUnavailable: (app) => `Chưa mở được mục quyền của ${app}. Bạn vẫn có thể xem các quyền hiện có.`,
      firstRunPreparing: "Đang chuẩn bị cuộc trò chuyện…",
      specialistWorking: (name) => `${name} đang xem…`,
      mentionHint: (name) => `@${name} để gọi trợ lý của bạn — chỉ đọc khoảng 20 tin gần nhất.`,
      assistantOf: (name) => `Trợ lý của ${name}`,
      notes: "Ghi chú",
      noNotes: "Chưa có ghi chú nào.",
      noNotesHint: "Đang nói chuyện, bạn chỉ cần bảo “ghi lại giúp mình” là nó nằm ở đây.",
      artifactsUnavailable: "Chưa tải được nội dung của chuyên gia.",
      artifactGenerating: "Đang chuẩn bị",
      artifactOpen: "Mở trong màn hình",
      artifactBack: "Quay lại danh sách",
      artifactNewWindow: "Mở ở cửa sổ mới",
      workspace: "Không gian thao tác",
      viewer: "Xem",
      files: "Tệp",
      workspaceLocal: "Trên máy",
      workspaceLocalAria: "Tệp trên máy Mac của bạn",
      localIntroTitle: "Xem tệp trên máy Mac này",
      localIntroBody: "Atum có thể hiện thư mục và tệp tại đây để bạn theo dõi những gì đang thay đổi.",
      localIntroPrivacy: "Atum chỉ bắt đầu đọc danh sách sau khi bạn tiếp tục. macOS có thể hỏi quyền cho từng thư mục được bảo vệ.",
      localContinue: "Tiếp tục",
      localRoot: "Trên máy",
      localLoadingFolder: "Đang tải thư mục…",
      localName: "Tên",
      localSize: "Kích thước",
      localModified: "Sửa đổi",
      localEmpty: "Thư mục này trống.",
      localReadFailed: "Chưa đọc được thư mục này. Thư mục vẫn còn nguyên trên máy.",
      localRetry: "Thử lại",
      localPartial: (count) => `Đang hiện ${count} mục đầu tiên trong thư mục này.`,
      localLoadMore: "Tải thêm",
      localResync: "Một số thay đổi có thể chưa hiện. Bấm để tải lại.",
      localReload: "Tải lại",
      localNoAccess: "Chưa có quyền",
      localDeniedBody: (folder, isRoot) => isRoot
        ? "Atum chưa đọc được các tệp trên máy Mac này."
        : `Atum chưa đọc được thư mục ${folder}.`,
      localDeniedHint: "Quyền đọc thư mục do macOS quản lý, không phải cài đặt trong Atum — bạn cấp quyền trong Cài đặt hệ thống.",
      localCheckAgain: "Kiểm tra lại",
      localOffline: "Chưa kết nối được với ứng dụng Atum trên máy Mac này.",
      localOfflineStale: (time) => `Đang hiện danh sách đã tải lúc ${time}.`,
      localVersionSkew: "Ứng dụng Atum trên máy này đã cũ. Hãy cập nhật để dùng mục Trên máy.",
      localSelectedOne: (name) => `Đang chọn ${name}.`,
      localSelectedMany: (count) => `Đang chọn ${count} mục.`,
      localClearSelection: "Bỏ chọn",
      localSelectionLimit: "Chỉ chọn được 256 mục một lúc. Atum đã chọn 256 mục đầu.",
      localFolder: "Thư mục",
      localSymlinkHint: "Đây là lối tắt. Atum chưa mở được lối tắt.",
      localNoPreview: "Atum chưa xem trước được nội dung này.",
      localPreviewLoading: "Đang tải bản xem trước…",
      localPreviewFailed: "Chưa đọc được bản xem trước. Tệp vẫn còn nguyên trên máy.",
      localPreviewTruncated: "Chỉ hiện 128 KB đầu.",
      openInWorkspace: (title) => `Mở ${title} trong không gian thao tác`,
      workspaceOpened: (title) => `Đã mở ${title} trong không gian thao tác.`,
      panelOpenedByApp: (app, title) => `${app} đã mở ${title} trong không gian thao tác.`,
      panelPreparingByApp: (app, title) => `${app} đang chuẩn bị ${title}.`,
      panelOpenFailed: (app, title) => `${app} đã thử mở ${title} nhưng chưa mở được.`,
      panelUnsupportedResource: (app) => `${app} đã gửi một nội dung mà bản Atum này chưa mở được. Hãy cập nhật ứng dụng.`,
      panelShow: "Xem ngay",
      panelReopen: "Mở lại",
      conversationDetails: "Thông tin cuộc trò chuyện",
      viewerEmpty: "Chọn một tệp để xem tại đây.",
      filesEmpty: "Chưa có tệp nào từ chuyên gia này.",
      loadingResource: "Đang tải nội dung…",
      resourceUnavailable: "Chưa tải được nội dung này.",
      viewerLoadFailed: "Trình xem không phản hồi. Bạn có thể thử lại hoặc mở bản gốc.",
      viewerOffline: "Không có kết nối.",
      openExternal: "Mở bản gốc",
      workspaceResize: "Thay đổi độ rộng không gian thao tác",
      settingsDescription: "Chọn ngôn ngữ và quản lý cách Atum dùng dữ liệu của bạn.",
      connectedApps: "Ứng dụng đã kết nối",
      connectedAppsDescription: "Xem và quản lý các tài khoản ứng dụng được liên kết với Atum.",
      manageConnectedApps: "Quản lý ứng dụng",
      language: "Ngôn ngữ",
      vietnamese: "Tiếng Việt",
      english: "English",
      sharedMemory: "Trí nhớ chung",
      sharedMemoryDescription: "Những điều bạn đã cho phép Atum giữ lại, luôn kèm nguồn và quyền chia sẻ rõ ràng.",
      sharedMemoryHonesty: "Thu hồi quyền sẽ chặn các lượt sau, nhưng không thể xóa ngữ cảnh mà chuyên gia đã dùng trong một lượt đã hoàn tất.",
      sensitiveMemoryConfirm: "Cho phép chuyên gia này nhận cả trí nhớ nhạy cảm thuộc nhóm này trong các lượt sau? Bạn có thể thu hồi quyền bất cứ lúc nào.",
      noSharedMemory: "Chưa có trí nhớ chung nào.",
      memoryGrants: "Quyền của chuyên gia",
      memoryCategory: (category) => ({ career: "Sự nghiệp", life_event: "Sự kiện cuộc sống", preference: "Sở thích", relationship: "Mối quan hệ", concern: "Điều đang lo", fact: "Thông tin", health: "Sức khỏe", spiritual: "Chiêm tinh & tinh thần" }[category] ?? category),
      normalMemory: "Cho phép trí nhớ thường",
      sensitiveMemory: "Cho phép cả trí nhớ nhạy cảm",
      deleteMemory: "Xóa",
      memoryUpdateFailed: "Chưa thể cập nhật trí nhớ. Vui lòng thử lại.",
      memoryLoadFailed: "Chưa tải được trí nhớ. Vui lòng thử lại.",
      memoryUsedBy: (names) => `Đã dùng bởi: ${names}`,
      memoryAllApps: "Tất cả",
      memoryScopeQuestion: (app) => `${app} biết gì về bạn?`,
      memoryScopeSummary: (entries, categories) => `${entries} mục · ${categories} nhóm được cấp quyền`,
      memoryManageAccess: (app) => `Quản lý quyền của ${app}`,
      memoryLoading: "Đang tải trí nhớ chung…",
      memoryEmpty: "Chưa có trí nhớ chung nào. Khi một trợ lý ghi lại điều gì, mục đó sẽ hiện ở đây kèm nguồn và thời điểm.",
      memoryLoadFailure: "Chưa tải được trí nhớ chung. Không có gì bị mất hay thay đổi.",
      memoryShowingPrevious: "Đang hiện nội dung đã tải trước đó.",
      memoryRetry: "Thử lại",
      memorySignIn: "Bạn cần đăng nhập để xem trí nhớ chung.",
      memorySignInAction: "Đăng nhập",
      memoryOffline: "Không có kết nối. Đang hiện những gì đã tải trước đó; chưa thể cấp hay thu hồi quyền lúc này.",
      memoryPartial: (entries) => `Đang hiện ${entries} mục gần nhất. Lịch sử đọc cũ hơn không nằm trong danh sách này, nên số lần đọc thực tế có thể cao hơn.`,
      memoryVersionSkew: "Bản Atum này chưa hiểu một số mục. Hãy cập nhật ứng dụng để xem đầy đủ.",
      memoryRecordedAt: (time, date) => `Atum ghi lúc ${time} · ${date}`,
      memoryAppClaimedDate: (app, date) => `${app} nói việc này xảy ra ngày ${date}`,
      memoryAppClaimHint: (app) => `Đây là điều ${app} nói, không phải thời điểm Atum ghi lại.`,
      memorySource: (app, category) => `${app} ghi · ${category}`,
      memorySensitiveKicker: "Nhạy cảm",
      memoryReveal: "Hiện nội dung",
      memoryHide: "Ẩn nội dung",
      memorySensitiveHidden: "Nội dung đang ẩn. Bạn vẫn xem được nguồn và lịch sử đọc.",
      memoryReadOnce: (app, date) => `${app} đã đọc 1 lần · ${date}`,
      memoryReadMany: (app, count, date) => `${app} đã đọc ${count} lần · gần nhất ${date}`,
      memoryReadManyAtLeast: (app, count, date) => `${app} đã đọc ít nhất ${count} lần · gần nhất ${date}`,
      memoryNoRecentRead: "Chưa có ứng dụng nào đọc mục này trong lịch sử gần đây.",
      memoryDelete: "Xóa",
      memoryDeleteTitle: "Xóa mục này khỏi trí nhớ chung?",
      memoryDeleteBody: "Các ứng dụng sẽ không đọc được nữa. Việc này không lấy lại được những gì ứng dụng đã đọc trước đó.",
      memoryDeleteConfirm: "Xóa mục",
      memoryDeleteFailure: "Chưa xóa được mục này. Mục vẫn còn trong trí nhớ chung và các quyền không đổi.",
      memoryDeleteRetry: "Thử xóa lại",
      memoryZeroGrantsTitle: "Chưa có ứng dụng nào được đọc trí nhớ của bạn.",
      memoryZeroGrantsBody: "Atum vẫn ghi lại những điều bạn kể, và hiện chỉ mình bạn thấy. Khi bạn muốn một trợ lý nhớ giúp, hãy cấp quyền theo từng nhóm — và thu hồi bất cứ lúc nào.",
      memoryChooseGrant: "Chọn nhóm để cấp quyền",
      memoryGrantFailure: (app) => `Chưa cấp được quyền. Quyền của ${app} vẫn như cũ.`,
      memoryRevokeFailure: (app, category) => `Chưa thu hồi được quyền. ${app} vẫn đọc được nhóm “${category}”.`,
      memoryRevokeRetry: "Thử thu hồi lại",
      memoryRevokeTitle: (app, category) => `Thu hồi quyền “${category}” của ${app}?`,
      memoryRevokeNone: (app, category) => `${app} chưa đọc mục nào trong nhóm “${category}”.`,
      memoryRevokeMeasured: (app, count, category, date) => `${app} đã đọc ${count} mục trong nhóm “${category}”, gần nhất ngày ${date}.`,
      memoryRevokeUnknown: "Lịch sử đọc quá dài nên Atum không đếm chính xác được.",
      memoryRevokeFuture: "Thu hồi sẽ chặn mọi lượt đọc sau này.",
      memoryRevokeIrreversible: (app) => `Những gì ${app} đã đọc thì không lấy lại được — thu hồi chỉ chặn từ bây giờ.`,
      memoryGoBack: "Quay lại",
      memoryRevokeConfirm: "Thu hồi quyền",
      memoryRevokedHeading: "Quyền đã thu hồi",
      memoryRevokedAt: (time, date) => `Đã thu hồi lúc ${time} · ${date}`,
      memoryRevokedBlocked: (app) => `${app} không đọc được nhóm này nữa.`,
      memoryRevokedNotRecalled: (app, count) => `${app} đã đọc ${count} mục trước khi bạn thu hồi. Thu hồi không lấy lại được những gì đã đọc.`,
      memoryRevokedNotRecalledAtLeast: (app, count) => `${app} đã đọc ít nhất ${count} mục trước khi bạn thu hồi. Thu hồi không lấy lại được những gì đã đọc.`,
      memoryRegrant: "Cấp lại quyền",
      talkToSpecialist: (name) => `Nói chuyện với ${name}?`,
      shareMemoryWith: (name) => `Chia sẻ trí nhớ liên quan với ${name}`,
      openConversation: "Mở cuộc trò chuyện",
      notNow: "Để sau",
      introductionFailed: "Chưa thể cập nhật lời giới thiệu. Vui lòng thử lại.",
      sessionLoading: "Đang tải trạng thái…",
      sessionRunningState: "Đang chạy",
      sessionWaitingApproval: "Đang chờ bạn duyệt một việc",
      sessionStopping: "Đang dừng…",
      sessionDetails: "Xem chi tiết",
      sessionDetailsShort: "Chi tiết",
      sessionStop: "Dừng",
      sessionRefreshFailed: (time) => `Chưa cập nhật được. Đang hiện trạng thái lúc ${time}.`,
      sessionOffline: (time) => `Mất kết nối. Trợ lý có thể vẫn đang chạy trên máy. Trạng thái mới nhất lúc ${time}.`,
      sessionOfflineStop: "Cần kết nối để dừng việc đang chạy.",
      sessionUnknown: "Bản Atum này chưa hiểu trạng thái của việc đang chạy. Atum không hiện kết quả, để tránh báo sai.",
      sessionStopFailed: "Chưa dừng được. Trợ lý có thể vẫn đang chạy. Thử lại.",
      sessionSignInRequired: "Phiên đăng nhập đã hết hạn. Hãy đăng nhập lại để dừng việc này.",
      sessionStopDenied: (device) => `Bạn không dừng được việc này từ máy này. Việc đang chạy trên "${device}".`,
      sessionStopRateLimited: (seconds) => `Chưa dừng được. Thử lại sau ${seconds} giây.`,
      sessionDone: (count) => `Xong · ${count} việc`,
      sessionDoneWithoutTotal: "Xong",
      sessionInterruptedReason: (reason, device) => ({
        agent_reported_interrupt: "Đã dừng giữa chừng.",
        owner_stopped: "Bạn đã dừng việc này.",
        device_revoked: `Đã dừng vì bạn thu hồi quyền của máy "${device}".`,
        credential_revoked: `Đã dừng vì quyền truy cập của máy "${device}" không còn hiệu lực.`,
        host_gone: `Đã dừng vì Atum mất liên lạc với máy "${device}".`,
        boot_changed: `Đã dừng vì máy "${device}" đã khởi động lại.`,
        lease_expired: `Đã dừng vì máy "${device}" ngừng báo về.`,
        claim_window_expired: `Đã dừng vì máy "${device}" không phản hồi.`,
        hard_expiry: "Đã dừng vì việc này đã chạy quá thời hạn tối đa.",
        receipt_budget_exhausted: "Đã dừng vì nhật ký việc đã đầy.",
        superseded: "Đã dừng vì một yêu cầu mới đã thay thế yêu cầu này.",
      }[reason] ?? "Đã dừng giữa chừng."),
      sessionFailed: "Không hoàn tất. Một việc bị lỗi.",
      sessionFinishedSteps: (count) => `${count} việc đã chạy xong và được ghi nhận.`,
      sessionPendingSteps: (count) => `${count} việc chưa bắt đầu.`,
      sessionUnknownSteps: (count) => `${count} việc đang chạy lúc dừng — Atum không biết việc đó đã xong hay chưa. Bạn nên kiểm tra lại trước khi chạy tiếp.`,
      sessionReceiptsIncomplete: "Danh sách việc chưa đầy đủ.",
      sessionReconciliation: (count) => `Máy báo thêm ${count} việc sau khi đã dừng. Atum ghi nhận nhưng không xác nhận được.`,
      sessionReconciliationIncomplete: "Máy báo thêm việc sau khi đã dừng. Atum ghi nhận nhưng không xác nhận được; danh sách này chưa đầy đủ.",
      sessionShowReceipts: "Xem việc đã làm",
      sessionHideReceipts: "Ẩn việc đã làm",
      sessionReceiptFallback: "Không có mô tả cho bước này.",
      sessionReceiptOutcome: (outcome) => ({ succeeded: "Đã xong", partial: "Một phần", failed: "Không hoàn tất", skipped: "Đã bỏ qua" }[outcome] ?? "Chưa rõ"),
      sessionRunAgain: "Chạy lại yêu cầu",
    },
    desktopAuth: {
      eyebrow: "Atum cho máy tính",
      doneTitle: "Đã đăng nhập",
      doneBody: "Bạn có thể đóng thẻ này và quay lại ứng dụng Atum.",
      deniedTitle: "Chưa hoàn tất đăng nhập",
      deniedBody: "Không thể hoàn tất đăng nhập. Hãy quay lại Atum và thử lại.",
      failedTitle: "Liên kết không hợp lệ",
      failedBody: "Thẻ này không mang kết quả đăng nhập hợp lệ. Hãy quay lại Atum và thử đăng nhập lại.",
      openNow: "Mở Atum",
      openAgain: "Mở lại Atum",
    },
    login: {
      title: "Chào mừng đến Atum",
      description: "Điều khiển mọi tác vụ trên máy tính, sử dụng app yêu thích, nhắn tin cho bạn bè - tất cả cùng một nơi.",
      google: "Đăng nhập với Google",
      googleUnavailable: "Đăng nhập Google chưa được cấu hình cho môi trường này.",
      orEmail: "Hoặc đăng nhập bằng email",
      email: "Email",
      password: "Mật khẩu",
      signIn: "Đăng nhập",
      signOut: "Đăng xuất",
      signingIn: "Đang đăng nhập…",
      missingConfig: "Supabase auth chưa được cấu hình. Hãy thêm các giá trị từ .env.example.",
      genericError: "Có lỗi xảy ra. Vui lòng thử lại.",
      identifierConflict: "Email hoặc số điện thoại này đã được liên kết với một tài khoản Atum khác.",
      identifierInvalid: "Atum chưa thể xác nhận email hoặc số điện thoại này. Vui lòng kiểm tra thông tin đăng nhập.",
      identifierUnverified: "Hãy xác minh email hoặc số điện thoại trước khi tiếp tục.",
      membershipSuspended: "Tài khoản Atum này đang bị tạm ngưng. Vui lòng liên hệ hỗ trợ.",
      membershipDeleted: "Tài khoản Atum này đã bị xóa và không thể khôi phục bằng cách đăng nhập lại.",
      membershipUnavailable: "Atum chưa thể chuẩn bị tài khoản của bạn. Vui lòng thử lại.",
      membershipPreparing: "Atum đang chuẩn bị tài khoản của bạn…",
      sessionExpired: "Phiên đăng nhập đã hết hạn. Vui lòng đăng nhập lại.",
      legalBefore: "Khi tiếp tục, bạn xác nhận mình từ 18 tuổi trở lên và đồng ý với ",
      legalTerms: "Điều khoản sử dụng",
      legalAnd: " và ",
      legalPrivacy: "Chính sách quyền riêng tư",
      legalAfter: ".",
    },
    intake: {
      eyebrow: "Thông tin trước khi bắt đầu",
      title: (name) => `Chuẩn bị buổi trò chuyện với ${name}`,
      description: "Những thông tin này giúp chuyên gia hiểu đúng về bạn ngay từ đầu. Bạn chỉ cần điền một lần.",
      loading: "Đang kiểm tra thông tin của bạn…",
      loadFailed: "Chưa thể tải biểu mẫu. Vui lòng kiểm tra kết nối và thử lại.",
      retry: "Thử lại",
      preferredName: "Tên bạn muốn được gọi",
      preferredNamePlaceholder: "Ví dụ: Minh",
      dob: "Ngày sinh",
      birthTime: "Giờ sinh",
      birthCity: "Nơi sinh",
      birthCityPlaceholder: "Ví dụ: Hà Nội",
      gender: "Giới tính",
      genderPlaceholder: "Chọn giới tính",
      required: "Vui lòng điền thông tin này.",
      submit: "Bắt đầu trò chuyện",
      submitting: "Đang lưu…",
      submitFailed: "Chưa thể lưu thông tin. Vui lòng thử lại.",
    },
    assistantNaming: {
      eyebrow: "Trợ lý của bạn",
      title: "Đặt tên cho trợ lý",
      description: "Trợ lý là của riêng bạn. Đặt cho nó một cái tên và một khuôn mặt — bạn có thể đổi bất cứ lúc nào.",
      nameLabel: "Tên hiển thị",
      namePlaceholder: "Ví dụ: Bống",
      handleLabel: "Định danh",
      handleHint: "Định danh này là duy nhất và được tạo tự động.",
      regenerateHandle: "Tạo lại",
      avatarLabel: "Ảnh đại diện",
      avatarHint: "Mặc định dùng khuôn mặt trợ lý.",
      changeAvatar: "Đổi ảnh",
      submit: "Lưu và bắt đầu",
      submitting: "Đang lưu…",
      submitFailed: "Chưa thể lưu tên trợ lý. Vui lòng thử lại.",
      skip: "Bỏ qua",
    },
    claimLink: {
      nativeReturn: "Quay lại Atum để kiểm tra và xác nhận kết nối. Trang này không tự kết nối tài khoản.",
      title: "Kết nối tài khoản",
      checking: "Đang kiểm tra yêu cầu kết nối…",
      prompt: (app: string) => `Kết nối tài khoản ${app} của bạn với Atum?`,
      detail: "Atum sẽ ghi nhận liên kết này. Ứng dụng không nhận được email, số điện thoại hay ID Atum của bạn.",
      signIn: "Đăng nhập để tiếp tục",
      connect: "Kết nối",
      cancel: "Để sau",
      connecting: "Đang kết nối…",
      connected: (app: string) => `Đã kết nối tài khoản ${app}.`,
      returnToApp: (app: string) => `Quay lại ${app}`,
      unusable: "Yêu cầu kết nối này không còn dùng được. Hãy thử lại từ ứng dụng.",
      unavailable: "Hiện chưa kết nối được. Vui lòng thử lại sau.",
      returnUnavailable: "Tài khoản đã được kết nối, nhưng Atum chưa thể quay lại ứng dụng. Bạn có thể đóng tab này.",
      wrongAccount: "Bạn đang đăng nhập bằng một tài khoản Atum khác với tài khoản đã bắt đầu kết nối này.",
      switchAccount: "Đổi tài khoản Atum",
      membershipRequired: "Tài khoản Atum của bạn cần được kiểm tra trước khi kết nối ứng dụng. Yêu cầu này vẫn được giữ lại.",
      finishSetup: "Kiểm tra tài khoản Atum",
    },
    moonConnect: {
      eyebrow: "Tài khoản hiện có",
      title: "Kết nối Moon",
      description: "Atum đã tìm thấy một tài khoản Moon phù hợp. Đăng nhập Moon để xác nhận và tiếp tục các cuộc trò chuyện trước đây của bạn.",
      connect: "Kết nối Moon",
      notNow: "Để sau",
      starting: "Đang mở Moon…",
      error: "Chưa thể mở Moon. Vui lòng thử lại.",
    },
    appLinks: {
      title: "Ứng dụng đã kết nối",
      description: "Quản lý các tài khoản ứng dụng được liên kết với Atum.",
      back: "Quay lại Atum",
      loading: "Đang tải ứng dụng…",
      loadError: "Chưa tải được ứng dụng. Không có liên kết nào bị thay đổi.",
      retry: "Thử lại",
      unavailable: "Tính năng kết nối ứng dụng chưa khả dụng cho tài khoản này.",
      membership: "Tài khoản Atum của bạn cần được kiểm tra trước khi quản lý ứng dụng.",
      empty: "Chưa có ứng dụng nào để quản lý.",
      connected: "Đã kết nối",
      notConnected: "Chưa kết nối",
      disconnected: "Đã ngắt kết nối",
      connect: "Kết nối",
      reconnect: "Kết nối lại",
      opening: "Đang mở…",
      connectError: "Chưa thể bắt đầu kết nối. Vui lòng thử lại.",
      connectUnavailable: (app: string) => `Chưa tìm thấy tài khoản ${app} phù hợp với tài khoản Atum này. Hãy đăng nhập ${app} bằng cùng địa chỉ email rồi thử lại.`,
      disconnect: "Ngắt kết nối",
      disconnectTitle: (app: string) => `Ngắt kết nối ${app}?`,
      disconnectDetail: (app: string) => `${app} sẽ không còn dùng liên kết tài khoản này. Dữ liệu ${app} đã lưu không bị xóa. Bạn có thể kết nối lại sau.`,
      confirmDisconnect: "Ngắt kết nối",
      disconnecting: "Đang ngắt kết nối…",
      disconnectError: "Chưa thể ngắt kết nối. Liên kết hiện tại chưa thay đổi.",
      cancel: "Hủy",
    },
    qr: {
      title: "Mã QR của tôi", description: "Quét mã để kết nối và bắt đầu trò chuyện.", back: "Atum",
      label: "Mã QR lời mời Atum", copy: "Sao chép", share: "Chia sẻ", copied: "Đã sao chép liên kết.",
      failed: "Không thể tạo mã mời. Vui lòng thử lại.", shareTitle: "Kết nối với tôi trên Atum",
    },
    invite: {
      notFound: "Liên kết mời này không tồn tại.", expired: "Liên kết mời này đã hết hạn.",
      exhausted: "Liên kết mời này đã được sử dụng hết.", self: "Đây là mã mời của chính bạn.",
      failed: "Không thể dùng lời mời lúc này. Vui lòng thử lại.", offline: "Không thể kết nối. Vui lòng thử lại.",
      errorTitle: "Lời mời chưa thể mở", connectingTitle: "Đang kết nối…",
      connectingDescription: "Atum đang mở cuộc trò chuyện cho bạn.", openAtum: "Mở Atum",
    },
  },
  en: {
    languageToggle: "Tiếng Việt",
    shell: {
      primaryNavigation: "Primary navigation",
      conversationsAction: "Conversations",
      backToConversations: "Back to conversations",
      settingsAction: "Settings",
      conversations: "Conversations",
      conversationActions: "Conversation actions",
      archive: "Archive",
      unarchive: "Unarchive",
      archived: "Archived",
      archiveFailed: "Could not update the archive. Please try again.",
      specialistConversation: "Specialist conversation",
      humanConversation: "Direct conversation",
      aiSpecialist: "AI specialist",
      person: "Atum member",
      anonymousConversation: "Anonymous conversation",
      cannotSendConversation: "You cannot send messages in this room.",
      context: "Context",
      startConversation: (name) => `Start a conversation with ${name}`,
      messagesAppear: "Messages from this specialist will appear here.",
      messageSpecialist: (name) => `Message ${name}`,
      messagePerson: (name) => `Message ${name}`,
      messageLabel: "Message",
      composerHint: "Press Enter to send, Shift+Enter for a new line.",
      send: "Send",
      loading: "Loading…",
      noConversations: "No conversations yet.",
      loadFailed: "Could not load conversations. Please try again.",
      sendFailed: "Could not send the message. Please try again.",
      sendingMessage: "Sending…",
      retry: "Retry",
      typing: "typing…",
      delivered: "Delivered",
      read: "Read",
      unreadMessages: (count) => `${count} unread message${count === 1 ? "" : "s"}`,
      completionBadge: (count) => `${count} finished task${count === 1 ? "" : "s"} you haven't opened`,
      completionAnnounce: (name) => `A task just finished in your conversation with ${name}.`,
      loadingHistory: "Loading older messages…",
      recalledMessage: "This message was recalled",
      recall: "Recall",
      recallFailed: "Could not recall this message. It may be outside the allowed recall window.",
      reply: "Reply",
      replyingTo: "Replying to",
      cancelReply: "Cancel reply",
      originalMessage: "Original message",
      showOriginalMessage: "Show original message",
      react: "React",
      forward: "Forward",
      forwarded: "Forwarded",
      forwardMessage: "Forward message",
      chooseConversation: "Choose a conversation",
      forwardSucceeded: "Message forwarded.",
      forwardFailed: "Could not forward the message. Please try again.",
      noForwardTargets: "There are no other conversations to forward to.",
      closeForward: "Close",
      screen: "The screen",
      close: "Close",
      contextArtifacts: "Context and artifacts",
      contextDescription: "Specialist artifacts and active context will appear here.",
      activity: "Activity",
      noActivity: "No activity in this conversation yet.",
      progressRunning: "Running…",
      progressDone: "Done",
      progressFailed: "Failed",
      contacts: "Contacts",
      myQr: "My QR",
      savedContacts: "Saved contacts",
      noContacts: "You have no saved contacts yet.",
      findPeople: "Find a person",
      searchPlaceholder: "Phone number or Atum handle",
      search: "Search",
      noExactMatch: "No exact match found.",
      searchLimited: "You have searched too often. Try again later.",
      saveContact: "Save contact",
      contactDetails: "Contact details",
      alias: "Contact alias",
      aliasPlaceholder: "Set a private name for this contact",
      save: "Save",
      message: "Message",
      members: "Members",
      mediaAndFiles: "Photos & Files",
      comingSoon: "Coming soon",
      notifyAtLaunch: "Notify me at launch",
      interestRecorded: "Atum will let you know when this specialist launches.",
      interestFailed: "Could not record your interest. Please try again.",
      specialistUnavailable: (name) => `${name} is not accepting messages yet`,
      openingConversation: "Opening conversation…",
      conversationCreateFailed: "Could not open the conversation. Please try again.",
      willHelpWith: "What you can work on together",
      verified: "Verified",
      turnFailed: "I dropped that one. Try again?",
      turnFailedMemoryChanged: "Shared memory changed while {app} was responding, so Atum stopped that response. You can try again.",
      turnFailedTimeout: "{app} is taking longer than expected. You can try again.",
      turnFailedIncompatible: "{app} is temporarily unavailable in Atum. Please try again after the systems are updated.",
      turnFailedAuthority: "Atum could not connect securely to {app}. Please try again later.",
      turnFailedInvalidResponse: "{app}'s response did not finish safely, so Atum did not show partial content. You can try again.",
      memorySuppliedAttribution: (app) => `${app} used shared memory you allowed for this response.`,
      memoryUseUnconfirmed: (app) => `Atum could not confirm whether ${app} used your shared memory for this answer.`,
      grantDenied: (app) => `${app} cannot read one category of your shared memory, so this answer is incomplete.`,
      grantAppAccess: (app) => `Grant ${app} access`,
      grantNotNow: "Not now",
      grantOffline: "A connection is required to grant access.",
      memoryGrantConfirmed: (app) => `Access granted. The previous answer does not change — ask again so ${app} can use this.`,
      memoryReturnConversation: "Back to the conversation",
      memoryScopeUnavailable: (app) => `${app}'s access controls could not be opened. You can still review existing access.`,
      firstRunPreparing: "Preparing your conversation…",
      specialistWorking: (name) => `${name} is working…`,
      mentionHint: (name) => `@${name} to bring in your assistant — reads only the last ~20 messages.`,
      assistantOf: (name) => `${name}'s assistant`,
      notes: "Notes",
      noNotes: "No notes yet.",
      noNotesHint: "Anytime we're talking, just say “note that down” and it'll land here.",
      artifactsUnavailable: "Specialist content is temporarily unavailable.",
      artifactGenerating: "Preparing",
      artifactOpen: "Open in the screen",
      artifactBack: "Back to list",
      artifactNewWindow: "Open in a new window",
      workspace: "Action workspace",
      viewer: "Viewer",
      files: "Files",
      workspaceLocal: "On your Mac",
      workspaceLocalAria: "Files on your Mac",
      localIntroTitle: "View files on this Mac",
      localIntroBody: "Atum can show folders and files here so you can watch what changes.",
      localIntroPrivacy: "Atum does not read a listing until you continue. macOS may ask for access to each protected folder.",
      localContinue: "Continue",
      localRoot: "On your Mac",
      localLoadingFolder: "Loading folder…",
      localName: "Name",
      localSize: "Size",
      localModified: "Modified",
      localEmpty: "This folder is empty.",
      localReadFailed: "This folder could not be read. It is still on your Mac, untouched.",
      localRetry: "Try again",
      localPartial: (count) => `Showing the first ${count} items in this folder.`,
      localLoadMore: "Load more",
      localResync: "Some changes may not be shown. Reload to be sure.",
      localReload: "Reload",
      localNoAccess: "No access",
      localDeniedBody: (folder, isRoot) => isRoot
        ? "Atum could not read files on this Mac."
        : `Atum could not read your ${folder} folder.`,
      localDeniedHint: "Folder access is managed by macOS, not by a setting in Atum — you grant it in System Settings.",
      localCheckAgain: "Check again",
      localOffline: "Cannot reach the Atum app on this Mac.",
      localOfflineStale: (time) => `Showing the listing loaded at ${time}.`,
      localVersionSkew: "The Atum app on this Mac is out of date. Update it to use On your Mac.",
      localSelectedOne: (name) => `${name} selected.`,
      localSelectedMany: (count) => `${count} items selected.`,
      localClearSelection: "Clear",
      localSelectionLimit: "Only 256 items can be selected at once. Atum selected the first 256.",
      localFolder: "Folder",
      localSymlinkHint: "This is a link. Atum cannot follow links yet.",
      localNoPreview: "Atum cannot preview this content yet.",
      localPreviewLoading: "Loading preview…",
      localPreviewFailed: "The preview could not be read. The file is still on your Mac, untouched.",
      localPreviewTruncated: "Showing the first 128 KB.",
      openInWorkspace: (title) => `Open ${title} in workspace`,
      workspaceOpened: (title) => `Opened ${title} in the action workspace.`,
      panelOpenedByApp: (app, title) => `${app} opened ${title} in the action workspace.`,
      panelPreparingByApp: (app, title) => `${app} is preparing ${title}.`,
      panelOpenFailed: (app, title) => `${app} tried to open ${title}, but it did not open.`,
      panelUnsupportedResource: (app) => `${app} sent content this version of Atum cannot open. Update the app.`,
      panelShow: "Show",
      panelReopen: "Open again",
      conversationDetails: "Conversation details",
      viewerEmpty: "Choose a file to view it here.",
      filesEmpty: "This specialist has not shared any files yet.",
      loadingResource: "Loading content…",
      resourceUnavailable: "This content is temporarily unavailable.",
      viewerLoadFailed: "The viewer did not respond. Try again or open the original.",
      viewerOffline: "You are offline.",
      openExternal: "Open original",
      workspaceResize: "Resize action workspace",
      settingsDescription: "Choose your language and manage how Atum uses your data.",
      connectedApps: "Connected apps",
      connectedAppsDescription: "View and manage app accounts linked to Atum.",
      manageConnectedApps: "Manage apps",
      language: "Language",
      vietnamese: "Tiếng Việt",
      english: "English",
      sharedMemory: "Shared memory",
      sharedMemoryDescription: "What you have allowed Atum to retain, always with clear provenance and sharing controls.",
      sharedMemoryHonesty: "Revoking access blocks future turns, but cannot erase context a specialist already used in a completed turn.",
      sensitiveMemoryConfirm: "Allow this specialist to receive sensitive memories in this category on future turns? You can revoke access at any time.",
      noSharedMemory: "No shared memories yet.",
      memoryGrants: "Specialist access",
      memoryCategory: (category) => ({ career: "Career", life_event: "Life events", preference: "Preferences", relationship: "Relationships", concern: "Concerns", fact: "Facts", health: "Health", spiritual: "Astrology & spiritual" }[category] ?? category),
      normalMemory: "Allow normal memory",
      sensitiveMemory: "Allow sensitive memory too",
      deleteMemory: "Delete",
      memoryUpdateFailed: "Could not update memory. Please try again.",
      memoryLoadFailed: "Could not load memory. Please try again.",
      memoryUsedBy: (names) => `Used by: ${names}`,
      memoryAllApps: "All",
      memoryScopeQuestion: (app) => `What does ${app} know about you?`,
      memoryScopeSummary: (entries, categories) => `${entries} ${entries === 1 ? "entry" : "entries"} · ${categories} ${categories === 1 ? "category" : "categories"} granted`,
      memoryManageAccess: (app) => `Manage ${app}'s access`,
      memoryLoading: "Loading shared memory…",
      memoryEmpty: "No shared memory yet. When an assistant records something, it appears here with its source and time.",
      memoryLoadFailure: "Shared memory could not be loaded. Nothing was lost or changed.",
      memoryShowingPrevious: "Showing previously loaded content.",
      memoryRetry: "Try again",
      memorySignIn: "Sign in to see your shared memory.",
      memorySignInAction: "Sign in",
      memoryOffline: "You are offline. Showing what was loaded earlier; access cannot be granted or revoked right now.",
      memoryPartial: (entries) => `Showing the ${entries} most recent ${entries === 1 ? "entry" : "entries"}. Older read history is not included, so the real counts may be higher.`,
      memoryVersionSkew: "This version of Atum does not understand some entries. Update the app to see all of them.",
      memoryRecordedAt: (time, date) => `Atum recorded this at ${time} on ${date}`,
      memoryAppClaimedDate: (app, date) => `${app} says this happened on ${date}`,
      memoryAppClaimHint: (app) => `That is ${app}'s claim, not Atum's record.`,
      memorySource: (app, category) => `${app} recorded · ${category}`,
      memorySensitiveKicker: "Sensitive",
      memoryReveal: "Show content",
      memoryHide: "Hide content",
      memorySensitiveHidden: "Content is hidden. You can still see its source and read history.",
      memoryReadOnce: (app, date) => `${app} read this once on ${date}`,
      memoryReadMany: (app, count, date) => `${app} read this ${count} times · last on ${date}`,
      memoryReadManyAtLeast: (app, count, date) => `${app} read this at least ${count === 1 ? "once" : `${count} times`} · last on ${date}`,
      memoryNoRecentRead: "No app read this entry in the recent history available to Atum.",
      memoryDelete: "Delete",
      memoryDeleteTitle: "Delete this entry from shared memory?",
      memoryDeleteBody: "Apps will no longer be able to read it. This does not erase what an app already read.",
      memoryDeleteConfirm: "Delete entry",
      memoryDeleteFailure: "This entry was not deleted. It is still in shared memory and no permission changed.",
      memoryDeleteRetry: "Try deleting again",
      memoryZeroGrantsTitle: "No app can read your memory yet.",
      memoryZeroGrantsBody: "Atum still records what you tell it, and right now only you can see it. When you want an assistant to remember for you, grant access one category at a time — and revoke it whenever you like.",
      memoryChooseGrant: "Choose a category to grant",
      memoryGrantFailure: (app) => `Access was not granted. ${app}'s permissions are unchanged.`,
      memoryRevokeFailure: (app, category) => `Access was not revoked. ${app} can still read “${category}”.`,
      memoryRevokeRetry: "Try revoking again",
      memoryRevokeTitle: (app, category) => `Revoke ${app}'s access to “${category}”?`,
      memoryRevokeNone: (app, category) => `${app} has not read any entry in “${category}”.`,
      memoryRevokeMeasured: (app, count, category, date) => `${app} has read ${count} ${count === 1 ? "entry" : "entries"} in “${category}”, most recently on ${date}.`,
      memoryRevokeUnknown: "The read history is too long for Atum to count exactly.",
      memoryRevokeFuture: "Revoking blocks every future read.",
      memoryRevokeIrreversible: (app) => `What ${app} has already read cannot be recalled — Atum cannot take back what an app has read.`,
      memoryGoBack: "Go back",
      memoryRevokeConfirm: "Revoke access",
      memoryRevokedHeading: "Revoked access",
      memoryRevokedAt: (time, date) => `Revoked at ${time} on ${date}`,
      memoryRevokedBlocked: (app) => `${app} can no longer read this category.`,
      memoryRevokedNotRecalled: (app, count) => `${app} already read ${count} ${count === 1 ? "entry" : "entries"}. Revoking does not undo that.`,
      memoryRevokedNotRecalledAtLeast: (app, count) => `${app} already read at least ${count} ${count === 1 ? "entry" : "entries"}. Revoking does not undo that.`,
      memoryRegrant: "Grant again",
      talkToSpecialist: (name) => `Talk to ${name}?`,
      shareMemoryWith: (name) => `Share relevant memory with ${name}`,
      openConversation: "Open conversation",
      notNow: "Not now",
      introductionFailed: "Could not update the introduction. Please try again.",
      sessionLoading: "Loading session state…",
      sessionRunningState: "Running",
      sessionWaitingApproval: "Waiting for you to approve a step",
      sessionStopping: "Stopping…",
      sessionDetails: "View details",
      sessionDetailsShort: "Details",
      sessionStop: "Stop",
      sessionRefreshFailed: (time) => `Session state could not be refreshed. Showing state as of ${time}.`,
      sessionOffline: (time) => `Connection lost. The assistant may still be running on your Mac. Last known state at ${time}.`,
      sessionOfflineStop: "A connection is required to stop the session.",
      sessionUnknown: "This version of Atum does not understand the current work state. No outcome is shown, to avoid reporting it wrongly.",
      sessionStopFailed: "The session was not stopped. The assistant may still be running. Try again.",
      sessionSignInRequired: "Your sign-in expired. Sign in again to stop this session.",
      sessionStopDenied: (device) => `This session cannot be stopped from this device. The work is running on "${device}".`,
      sessionStopRateLimited: (seconds) => `The session was not stopped. Try again in ${seconds === 1 ? "1 second" : `${seconds} seconds`}.`,
      sessionDone: (count) => `Done · ${count === 1 ? "1 step" : `${count} steps`}`,
      sessionDoneWithoutTotal: "Done",
      sessionInterruptedReason: (reason, device) => ({
        agent_reported_interrupt: "Stopped part-way.",
        owner_stopped: "You stopped this work.",
        device_revoked: `Stopped because you revoked access for "${device}".`,
        credential_revoked: `Stopped because access for "${device}" is no longer valid.`,
        host_gone: `Stopped because Atum lost contact with "${device}".`,
        boot_changed: `Stopped because "${device}" restarted.`,
        lease_expired: `Stopped because "${device}" stopped checking in.`,
        claim_window_expired: `Stopped because "${device}" did not respond.`,
        hard_expiry: "Stopped because this work ran past its maximum time.",
        receipt_budget_exhausted: "Stopped because the step log for this work is full.",
        superseded: "Stopped because a newer request replaced this one.",
      }[reason] ?? "Stopped part-way."),
      sessionFailed: "Did not complete. A step failed.",
      sessionFinishedSteps: (count) => `${count === 1 ? "1 step" : `${count} steps`} finished and ${count === 1 ? "was" : "were"} recorded.`,
      sessionPendingSteps: (count) => `${count === 1 ? "1 step" : `${count} steps`} never started.`,
      sessionUnknownSteps: (count) => `${count === 1 ? "1 step was" : `${count} steps were`} running when the work stopped — Atum does not know whether ${count === 1 ? "it" : "they"} finished. Check before running again.`,
      sessionReceiptsIncomplete: "This list of steps is incomplete.",
      sessionReconciliation: (count) => `The Mac reported ${count === 1 ? "1 more step" : `${count} more steps`} after the stop. Atum recorded them but could not confirm them.`,
      sessionReconciliationIncomplete: "The Mac reported more steps after the stop. Atum recorded them but could not confirm them; this list is incomplete.",
      sessionShowReceipts: "See what was done",
      sessionHideReceipts: "Hide what was done",
      sessionReceiptFallback: "No description recorded for this step.",
      sessionReceiptOutcome: (outcome) => ({ succeeded: "Succeeded", partial: "Partial", failed: "Failed", skipped: "Skipped" }[outcome] ?? "Unknown"),
      sessionRunAgain: "Run the request again",
    },
    desktopAuth: {
      eyebrow: "Atum for desktop",
      doneTitle: "You're signed in",
      doneBody: "You can close this tab and go back to the Atum app.",
      deniedTitle: "Sign-in not completed",
      deniedBody: "Sign-in couldn't be completed. Go back to Atum and try again.",
      failedTitle: "Invalid link",
      failedBody: "This tab does not carry a valid sign-in result. Go back to Atum and start sign-in again.",
      openNow: "Open Atum",
      openAgain: "Open Atum again",
    },
    login: {
      title: "Welcome to Atum",
      description: "Sign in to continue your journey with Atum specialists.",
      google: "Sign in with Google",
      googleUnavailable: "Google Sign-In is not configured for this environment.",
      orEmail: "Or sign in with email",
      email: "Email",
      password: "Password",
      signIn: "Sign in",
      signOut: "Sign out",
      signingIn: "Signing in…",
      missingConfig: "Supabase auth is not configured. Add the values from .env.example.",
      genericError: "Something went wrong. Please try again.",
      identifierConflict: "This email or phone is already linked to another Atum account.",
      identifierInvalid: "Atum could not validate this email or phone. Check your sign-in details.",
      identifierUnverified: "Verify your email or phone before continuing.",
      membershipSuspended: "This Atum account is suspended. Contact support for help.",
      membershipDeleted: "This Atum account was deleted and cannot be restored by signing in again.",
      membershipUnavailable: "Atum could not prepare your account. Please try again.",
      membershipPreparing: "Atum is preparing your account…",
      sessionExpired: "Your session expired. Please sign in again.",
      legalBefore: "By continuing you confirm you're 18 or older and agree to the ",
      legalTerms: "Terms",
      legalAnd: " and ",
      legalPrivacy: "Privacy Policy",
      legalAfter: ".",
    },
    intake: {
      eyebrow: "Before you begin",
      title: (name) => `Prepare your conversation with ${name}`,
      description: "This helps your specialist understand you from the start. You only need to complete it once.",
      loading: "Checking your information…",
      loadFailed: "The form could not be loaded. Check your connection and try again.",
      retry: "Try again",
      preferredName: "Preferred name",
      preferredNamePlaceholder: "For example: Minh",
      dob: "Date of birth",
      birthTime: "Time of birth",
      birthCity: "Birth city",
      birthCityPlaceholder: "For example: Hanoi",
      gender: "Gender",
      genderPlaceholder: "Select gender",
      required: "Please complete this field.",
      submit: "Start conversation",
      submitting: "Saving…",
      submitFailed: "Your information could not be saved. Please try again.",
    },
    assistantNaming: {
      eyebrow: "Your assistant",
      title: "Name your assistant",
      description: "The assistant is yours. Give it a name and a face — you can change both at any time.",
      nameLabel: "Display name",
      namePlaceholder: "For example: Bống",
      handleLabel: "Handle",
      handleHint: "This handle is unique and generated for you.",
      regenerateHandle: "Regenerate",
      avatarLabel: "Avatar",
      avatarHint: "Defaults to the assistant face.",
      changeAvatar: "Change",
      submit: "Save and start",
      submitting: "Saving…",
      submitFailed: "The assistant name could not be saved. Please try again.",
      skip: "Skip",
    },
    claimLink: {
      nativeReturn: "Return to Atum to review and confirm the connection. This page does not connect accounts automatically.",
      title: "Connect account",
      checking: "Checking this connection request…",
      prompt: (app: string) => `Connect your ${app} account to Atum?`,
      detail: "Atum records the link. The app never receives your email, phone number, or Atum ID.",
      signIn: "Sign in to continue",
      connect: "Connect",
      cancel: "Not now",
      connecting: "Connecting…",
      connected: (app: string) => `Your ${app} account is connected.`,
      returnToApp: (app: string) => `Return to ${app}`,
      unusable: "This connection request is no longer usable. Start again from the app.",
      unavailable: "Connecting is unavailable right now. Please try again later.",
      returnUnavailable: "Your account is connected, but Atum could not return to the app. You can close this tab.",
      wrongAccount: "You are signed in to a different Atum account from the one that started this connection.",
      switchAccount: "Switch Atum account",
      membershipRequired: "Your Atum account needs attention before connecting an app. This request is still saved.",
      finishSetup: "Check Atum account",
    },
    moonConnect: {
      eyebrow: "Existing account",
      title: "Connect Moon",
      description: "Atum found a matching Moon account. Sign in to Moon to confirm and continue your previous conversations.",
      connect: "Connect Moon",
      notNow: "Not now",
      starting: "Opening Moon…",
      error: "Moon could not be opened. Please try again.",
    },
    appLinks: {
      title: "Connected apps",
      description: "Manage app accounts linked to Atum.",
      back: "Back to Atum",
      loading: "Loading apps…",
      loadError: "Apps could not be loaded. No connection was changed.",
      retry: "Try again",
      unavailable: "App connections are not available for this account yet.",
      membership: "Your Atum account needs attention before you can manage apps.",
      empty: "There are no apps to manage yet.",
      connected: "Connected",
      notConnected: "Not connected",
      disconnected: "Disconnected",
      connect: "Connect",
      reconnect: "Reconnect",
      opening: "Opening…",
      connectError: "The connection could not be started. Please try again.",
      connectUnavailable: (app: string) => `No matching ${app} account was found for this Atum account yet. Sign in to ${app} with the same email, then try again.`,
      disconnect: "Disconnect",
      disconnectTitle: (app: string) => `Disconnect ${app}?`,
      disconnectDetail: (app: string) => `${app} will no longer use this account link. Data already stored by ${app} is not deleted. You can reconnect later.`,
      confirmDisconnect: "Disconnect",
      disconnecting: "Disconnecting…",
      disconnectError: "The app could not be disconnected. The current link is unchanged.",
      cancel: "Cancel",
    },
    qr: {
      title: "My QR code", description: "Scan to connect and start a conversation.", back: "Atum",
      label: "Atum invite QR code", copy: "Copy", share: "Share", copied: "Link copied.",
      failed: "Could not create an invite. Please try again.", shareTitle: "Connect with me on Atum",
    },
    invite: {
      notFound: "This invite link does not exist.", expired: "This invite link has expired.",
      exhausted: "This invite link has reached its usage limit.", self: "This is your own invite code.",
      failed: "This invite cannot be used right now. Please try again.", offline: "Could not connect. Please try again.",
      errorTitle: "Invite could not open", connectingTitle: "Connecting…",
      connectingDescription: "Atum is opening the conversation for you.", openAtum: "Open Atum",
    },
  },
};
