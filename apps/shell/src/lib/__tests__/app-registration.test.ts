// @vitest-environment node
import { describe, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));
import { AppRegistrationSchema, IOS_COMMERCE_ROUTE_IDS, isIosCommerceRoute, appRegistrations, appRegistrationDigest, configuredAppRegistration, resolveAppRegistration } from "../app-registration";

function fixture() {
  const registration = structuredClone(configuredAppRegistration("moon", {})!);
  // Exercise an initially unmodified legacy surface before each opt-in mutation.
  const surface = registration.surface!;
  for (const item of [...surface.panel_menu, ...surface.composer_actions]) delete item.ios_route;
  surface.ios_non_commerce_route_ids = ["nhan-duyen"];
  delete surface.chip_labels;
  delete surface.chip_label_instance_routes;
  registration.appId = "11111111-1111-4111-8111-111111111111";
  registration.specialist.id = "river";
  registration.specialist.name = "River";
  registration.specialist.intake = { fields: [{ name: "preferred_name", type: "text" }] };
  const app = { id: registration.appId, slug: "river", status: "active", active_version_id: "22222222-2222-4222-8222-222222222222", room_context_profile: "atum.turn-room/2", advisory_context_profile: null };
  const version = { runtime_kind: "remote", id: app.active_version_id, app_id: app.id, status: "approved", conformance_status: "passed", manifest_digest: appRegistrationDigest(registration) };
  const errors: Record<string, unknown> = {};
  const service = { schema: () => ({ from: (table: string) => {
    const query = { select: () => query, eq: () => query, maybeSingle: async () => ({ data: table === "apps" ? app : version, error: errors[table] ?? null }) };
    return query;
  } }) };
  const environment = { ATUM_APP_REGISTRATIONS_JSON: JSON.stringify([registration]) };
  const resolve = () => resolveAppRegistration("river", service as never, environment);
  return { registration, app, version, errors, service, environment, resolve };
}

describe("reviewed app registration authority", () => {
  it("admits a third app only through the existing approved version and exact declaration digest", async () => {
    const state = fixture();
    expect(await state.resolve()).toMatchObject({ status: "ready", appId: state.app.id, appVersionId: state.version.id, roomProfile: "atum.turn-room/2", advisoryProfile: null });
    state.registration.specialist.name = "Changed after approval";
    state.environment.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify([state.registration]);
    expect(await state.resolve()).toEqual({ status: "feature_unavailable" });
  });
  it.each(["status", "conformance_status", "manifest_digest", "app_id", "id"])("rejects a mismatched version %s", async key => {
    const state = fixture();
    Object.assign(state.version, { [key]: "incorrect" });
    expect(await state.resolve()).toEqual({ status: "feature_unavailable" });
  });
  it.each(["status", "active_version_id", "id"])("rejects a mismatched app %s", async key => {
    const state = fixture();
    Object.assign(state.app, { [key]: "incorrect" });
    expect(await state.resolve()).toEqual({ status: "feature_unavailable" });
  });
  it.each(["apps", "app_versions"])("distinguishes a %s outage from withdrawal", async table => {
    const state = fixture(); state.errors[table] = { message: "offline" };
    expect(await state.resolve()).toEqual({ status: "temporarily_unavailable" });
  });
  it("never resolves an undeclared slug or an object prototype key", async () => {
    const state = fixture();
    expect(await resolveAppRegistration("constructor", state.service as never, state.environment)).toEqual({ status: "not_found" });
    expect(configuredAppRegistration("__proto__", state.environment)).toBeNull();
  });
  it("allows group-only declarations without accidentally granting direct chat", async () => {
    const state = fixture(); state.registration.ordinaryProfile = null;
    state.registration.memoryContext = "not_supplied";
    state.version.manifest_digest = appRegistrationDigest(state.registration);
    state.environment.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify([state.registration]);
    expect(await state.resolve()).toMatchObject({ status: "ready", registration: { ordinaryProfile: null } });
  });
  it("accepts the explicit guest-authority direct profile without treating it as consented Atum memory", () => {
    const { registration } = fixture();
    registration.ordinaryProfile = "atum.turn-memory/2";
    registration.memoryContext = "not_supplied";
    expect(AppRegistrationSchema.parse(registration).ordinaryProfile).toBe("atum.turn-memory/2");
    registration.memoryContext = "consented";
    expect(AppRegistrationSchema.safeParse(registration).success).toBe(false);
  });
  it("rejects malformed, duplicate or secret-bearing configuration without a bundled fallback", () => {
    const { registration } = fixture();
    for (const raw of ["broken", JSON.stringify([registration, registration]), JSON.stringify([{ ...registration, token: "must-not-be-accepted" }])]) {
      expect(() => appRegistrations({ ATUM_APP_REGISTRATIONS_JSON: raw })).toThrow();
    }
    expect(appRegistrations({ ATUM_APP_REGISTRATIONS_JSON: "[]" })).toEqual([]);
  });
  it.each(["http://provider.example/connect", "https://user@provider.example/connect", "https://provider.example/connect?identity=1", "https://provider.example/connect#token"])("rejects unsafe connection endpoint %s", authorizeUrl => {
    expect(AppRegistrationSchema.safeParse({ ...fixture().registration, connection: { authorizeUrl } }).success).toBe(false);
  });
  it("hashes canonical approved data independently of object key order", () => {
    const { registration } = fixture();
    expect(appRegistrationDigest(Object.fromEntries(Object.entries(registration).reverse()) as typeof registration)).toBe(appRegistrationDigest(registration));
  });
  it("rejects unrenderable copy and out-of-range ordering without trimming legacy digest inputs", () => {
    const { registration } = fixture();
    for (const specialist of [{ ...registration.specialist, name: " " },
      { ...registration.specialist, subtitle: { en: " ", vi: "Label" } },
      { ...registration.specialist, rosterOrder: 2147483648 }])
      expect(AppRegistrationSchema.safeParse({ ...registration, specialist }).success).toBe(false);
    registration.specialist.name = " River ";
    registration.specialist.subtitle = { en: " A river ", vi: " Con sông " };
    expect(AppRegistrationSchema.parse(registration)).toEqual(registration);
  });
  it("presentation is optional, operator-authored and bound to the approved digest", async () => {
    const state = fixture();
    expect(AppRegistrationSchema.parse(state.registration)).not.toHaveProperty("presentation");
    const changed = { ...state.registration, presentation: { affiliation: "partner", roster_default: true } };
    state.environment.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify([changed]);
    expect(await state.resolve()).toEqual({ status: "feature_unavailable" });
    state.version.manifest_digest = appRegistrationDigest(changed as typeof state.registration);
    expect(await state.resolve()).toMatchObject({ status: "ready", registration: { presentation: { affiliation: "partner" } } });
    for (const presentation of [{ affiliation: "self_verified" }, { accent: "url(https://evil.test)" }, { roster_default: "yes" }, { arbitrary_badges: ["trusted"] }])
      expect(AppRegistrationSchema.safeParse({ ...state.registration, presentation }).success).toBe(false);
  });
});

describe("iOS reviewed surface declarations", () => {
  type Registration = ReturnType<typeof fixture>["registration"];
  type Surface = NonNullable<Registration["surface"]>;
  // Moon's reviewed shape: chat /chat, library /thu-vien, readings /readings,
  // nhan-duyen /nhan-duyen (reviewed), tarot /tarot, do-gio-sinh
  // /birth-time-explorer/start, composer top-up /pricing.
  const withSurface = (edit: (surface: Surface) => void) => {
    const { registration } = fixture();
    edit(registration.surface!);
    return registration;
  };
  const issues = (registration: Registration) => AppRegistrationSchema.safeParse(registration).error?.issues ?? [];
  const parses = (registration: Registration) => AppRegistrationSchema.safeParse(registration).success;
  const readerOf = (surface: Surface, id: string, variant: { id: string; path: string }) => {
    for (const item of [...surface.panel_menu, ...surface.composer_actions]) if (item.id === id) item.ios_route = variant;
  };
  const list = (surface: Surface, ...ids: string[]) => {
    surface.ios_non_commerce_route_ids = [...surface.ios_non_commerce_route_ids!, ...ids];
  };
  const item = (id: string, path: string) => ({ id, label_vi: id, label_en: id, icon: "sparkle", path });

  it("binds the reviewed Moon and Andy iOS routes and preserves other registrations", () => {
    for (const entry of appRegistrations({})) {
      const parsed = AppRegistrationSchema.parse(entry);
      if (entry.specialist.id === "moon") {
        expect(parsed.surface?.ios_non_commerce_route_ids).toEqual(["nhan-duyen", "tarot-reader", "readings-reader", "library-reader"]);
        expect(parsed.surface?.chip_label_instance_routes).toEqual({ nd_daily_box: "nhan-duyen" });
        continue;
      }
      if (entry.specialist.id === "andy") {
        expect(parsed.surface?.ios_non_commerce_route_ids).toEqual(["chat-reader", "reports-reader"]);
        expect(parsed.surface?.panel_menu.map(route => route.ios_route)).toEqual([
          { id: "chat-reader", path: "/reader/chat" },
          { id: "reports-reader", path: "/reader/reports" },
        ]);
        expect(parsed.surface?.composer_actions.map(route => route.ios_route)).toEqual([
          { id: "reports-reader", path: "/reader/reports" },
        ]);
        continue;
      }
      expect(parsed.surface ?? {}).not.toHaveProperty("chip_labels");
      for (const declared of [...parsed.surface?.panel_menu ?? [], ...parsed.surface?.composer_actions ?? []])
        expect(declared).not.toHaveProperty("ios_route");
      expect(appRegistrationDigest(parsed)).toBe(appRegistrationDigest(entry));
    }
  });

  it("binds chip labels and variants to the approved digest", async () => {
    const state = fixture();
    const changed = withSurface(surface => { surface.chip_labels = { open_box: { vi: "Mở Hộp duyên hôm nay", en: "Open today's box" } }; });
    expect(appRegistrationDigest(changed)).not.toBe(appRegistrationDigest(state.registration));
    state.environment.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify([changed]);
    expect(await state.resolve()).toEqual({ status: "feature_unavailable" });
    state.version.manifest_digest = appRegistrationDigest(changed);
    expect(await state.resolve()).toMatchObject({ status: "ready", registration: { surface: { chip_labels: changed.surface!.chip_labels } } });
  });

  it("requires an instance label declaration to name an existing label and route", () => {
    const registration = withSurface(surface => {
      surface.chip_label_instance_routes = { open_box: "nhan-duyen" };
    });
    expect(parses(registration)).toBe(false);
    registration.surface!.chip_labels = { open_box: { vi: "Mở hộp", en: "Open box" } };
    expect(parses(registration)).toBe(true);
    registration.surface!.chip_label_instance_routes = { open_box: "unknown" };
    expect(parses(registration)).toBe(false);
  });

  it("accepts reviewed chip labels within the iOS decoder's single-line and length limits only", () => {
    const ok = { vi: "Mở Hộp duyên hôm nay", en: "Open today's box" };
    expect(parses(withSurface(surface => { surface.chip_labels = { "open_box:1.a~b-c": ok }; }))).toBe(true);
    expect(parses(withSurface(surface => { surface.chip_labels = { x: { vi: "a".repeat(40), en: "b".repeat(40) } }; }))).toBe(true);
    // Format characters (Cf) stay allowed, as in the Swift decoder: an emoji ZWJ sequence and a soft hyphen.
    expect(parses(withSurface(surface => { surface.chip_labels = { x: { vi: "👩‍💻 Hộp", en: "Open­box" } }; }))).toBe(true);
    for (const labels of [
      { open_box: { vi: "Line 1\nLine 2", en: "ok" } },
      { open_box: { vi: "ok", en: "c".repeat(41) } },
      { open_box: { vi: "ok", en: "" } },
      { open_box: { vi: "ok" } },
      { open_box: { ...ok, fr: "Ouvrir" } },
      { "bad id": ok },
      { ["a".repeat(65)]: ok },
      Object.fromEntries(Array.from({ length: 33 }, (_, index) => [`chip_${index}`, ok])),
    ]) expect(parses(withSurface(surface => { surface.chip_labels = labels as Surface["chip_labels"]; }))).toBe(false);
    expect(parses(withSurface(surface => {
      surface.chip_labels = Object.fromEntries(Array.from({ length: 32 }, (_, index) => [`chip_${index}`, ok]));
    }))).toBe(true);
  });

  // Unicode general category Cc, which `AppBotChatChips.swift:45` refuses: C0, DEL and the whole C1 block.
  it.each(["\u0000", "\u001f", "\u007f", "\u0080", "\u0085", "\u009b", "\u009f"])("refuses control character U+%s in a chip label", control => {
    for (const label of [{ vi: `Mở${control}hộp`, en: "Open" }, { vi: "Mở hộp", en: `Open${control}` }])
      expect(parses(withSurface(surface => { surface.chip_labels = { open_box: label }; }))).toBe(false);
  });

  it("accepts a listed variant on its own path, in menu and composer alike", () => {
    const registration = withSurface(surface => {
      readerOf(surface, "readings", { id: "readings-reader", path: "/reader/readings" });
      list(surface, "readings-reader");
    });
    expect(issues(registration)).toEqual([]);
  });

  it("lets a starter chip target a variant id", () => {
    const registration = withSurface(surface => {
      readerOf(surface, "readings", { id: "readings-reader", path: "/reader" });
      list(surface, "readings-reader");
      surface.starter_chips = [{ id: "reader", label: { vi: "Đọc", en: "Read" }, action: { kind: "route", route_id: "readings-reader" } }];
    });
    expect(issues(registration)).toEqual([]);
  });

  it.each([
    ["is not listed as reviewed", (surface: Surface) => readerOf(surface, "readings", { id: "readings-reader", path: "/reader" })],
    ["reuses its own parent's id", (surface: Surface) => {
      readerOf(surface, "readings", { id: "readings", path: "/reader" });
    }],
    ["reuses another route's id", (surface: Surface) => {
      readerOf(surface, "readings", { id: "tarot", path: "/reader" });
      list(surface, "tarot");
    }],
    ["reuses another variant's id", (surface: Surface) => {
      readerOf(surface, "readings", { id: "reader", path: "/reader/a" });
      readerOf(surface, "tarot", { id: "reader", path: "/reader/b" });
      list(surface, "reader");
    }],
    ["disagrees between menu and composer", (surface: Surface) => {
      surface.panel_menu.find(declared => declared.id === "readings")!.ios_route = { id: "readings-reader", path: "/reader" };
      surface.composer_actions.find(declared => declared.id === "readings")!.ios_route = { id: "readings-reader", path: "/reader/other" };
      list(surface, "readings-reader");
    }],
    ["is declared on only one of a parent's two placements", (surface: Surface) => {
      surface.composer_actions.find(declared => declared.id === "readings")!.ios_route = { id: "readings-reader", path: "/reader" };
      list(surface, "readings-reader");
    }],
    ["carries an extra key", (surface: Surface) => {
      readerOf(surface, "readings", { id: "readings-reader", path: "/reader", label_en: "Reader" } as never);
      list(surface, "readings-reader");
    }],
    ["has a query string in its path", (surface: Surface) => {
      readerOf(surface, "readings", { id: "readings-reader", path: "/reader?mode=reader" });
      list(surface, "readings-reader");
    }],
  ])("rejects a variant that %s", (_name, edit) => {
    expect(parses(withSurface(edit))).toBe(false);
  });

  it("refuses to review a parent that its own variant replaces", () => {
    expect(issues(withSurface(surface => {
      readerOf(surface, "readings", { id: "readings-reader", path: "/reader" });
      list(surface, "readings-reader", "readings");
    })).map(issue => issue.message)).toEqual(["readings is replaced by its ios_route on iOS and cannot itself be reviewed"]);
  });

  describe("iOS commerce classification (mirrors LinkPolicy.isCommerceRoute)", () => {
    it.each(["top-up", "top_up", "TOP_UP", "TopUp", "topup", "Pricing", "wallet", "CheckOut", "payments", "PURCHASES"])("%s is commerce", id => {
      expect(isIosCommerceRoute(id)).toBe(true);
    });
    it.each(["top--up", "top up", "credits", "nhan-duyen", "wallets", "", "top-up/"])("%s is not commerce", id => {
      expect(isIosCommerceRoute(id)).toBe(false);
    });
    it("names the iOS client's commerce deny-list in one constant", () => {
      expect([...IOS_COMMERCE_ROUTE_IDS].sort()).toEqual(["billing", "buy", "checkout", "payment", "payments", "plans", "pricing",
        "purchase", "purchases", "subscribe", "subscription", "top-up", "topup", "upgrade", "wallet"]);
    });
    it.each([
      ["a variant named top_up", (surface: Surface) => { readerOf(surface, "readings", { id: "top_up", path: "/reader" }); list(surface, "top_up"); }],
      ["a variant named wallet", (surface: Surface) => { readerOf(surface, "readings", { id: "wallet", path: "/reader" }); list(surface, "wallet"); }],
      ["a variant whose path has a commerce segment", (surface: Surface) => {
        readerOf(surface, "readings", { id: "readings-reader", path: "/reader/Top_Up" }); list(surface, "readings-reader");
      }],
      ["a listed parent named top_up", (surface: Surface) => { surface.composer_actions.push(item("top_up", "/credits")); list(surface, "top_up"); }],
      ["a listed parent whose path has a commerce segment", (surface: Surface) => {
        surface.panel_menu.push(item("credits", "/credits/checkout")); list(surface, "credits");
      }],
    ])("rejects %s as reviewed", (_name, edit) => {
      expect(parses(withSurface(edit))).toBe(false);
    });
  });

  describe("reviewed and unreviewed paths are disjoint", () => {
    const reviewedAt = (path: string, extra?: (surface: Surface) => void) => withSurface(surface => {
      surface.panel_menu.push(item("reviewed", path));
      list(surface, "reviewed");
      extra?.(surface);
    });
    it.each([
      ["equal to an unreviewed path", "/tarot"],
      ["under an unreviewed path", "/tarot/daily"],
      ["above an unreviewed path", "/birth-time-explorer"],
      ["equal after an insignificant trailing slash", "/tarot/"],
      ["equal ignoring case (iOS compares lowercased)", "/Tarot"],
      ["under a commerce route's path", "/pricing/compare"],
      ["the root while any unreviewed route exists", "/"],
    ])("rejects a reviewed path %s", (_name, path) => {
      expect(issues(reviewedAt(path)).some(issue => /must not share or nest paths/u.test(issue.message))).toBe(true);
    });
    it.each(["/tarots", "/tar", "/reviewed", "/nhan-duyen/today", "/nhan-duyen"])("accepts reviewed path %s", path => {
      expect(issues(reviewedAt(path))).toEqual([]);
    });
    it("rejects an unreviewed root route beside any reviewed route", () => {
      expect(parses(withSurface(surface => { surface.panel_menu.push(item("landing", "/")); }))).toBe(false);
    });
    it("rejects a variant on or under its own parent's path, and allows one beside it", () => {
      for (const path of ["/readings", "/readings/reader", "/readings/"]) {
        expect(parses(withSurface(surface => {
          readerOf(surface, "readings", { id: "readings-reader", path }); list(surface, "readings-reader");
        }))).toBe(false);
      }
      expect(parses(withSurface(surface => {
        readerOf(surface, "readings", { id: "readings-reader", path: "/readings-reader" }); list(surface, "readings-reader");
      }))).toBe(true);
    });
    it("lets reviewed routes and variants nest with each other", () => {
      expect(issues(withSurface(surface => {
        readerOf(surface, "readings", { id: "readings-reader", path: "/nhan-duyen/readings" });
        readerOf(surface, "tarot", { id: "tarot-reader", path: "/nhan-duyen/readings/tarot" });
        list(surface, "readings-reader", "tarot-reader");
      }))).toEqual([]);
    });
    it("applies only when a reviewed list is declared", () => {
      expect(parses(withSurface(surface => {
        delete surface.ios_non_commerce_route_ids;
        surface.starter_chips = surface.starter_chips!.filter(chip => chip.action.kind !== "route");
        surface.panel_menu.push(item("nested", "/tarot/nested"), item("landing", "/"));
      }))).toBe(true);
    });
  });
});

describe("presentation.about and surface.manage declarations", () => {
  type Registration = ReturnType<typeof fixture>["registration"];
  const item = (id: string, path: string) => ({ id, label_vi: id, label_en: id, icon: "user-circle", path });

  it("keeps every legacy bundled registration digest unchanged with no parser defaults", () => {
    for (const entry of appRegistrations({})) {
      const parsed = AppRegistrationSchema.parse(entry);
      if (entry.specialist.id === "taylor" || entry.specialist.id === "nobitax") {
        expect(parsed.presentation?.about).toBeDefined();
        expect(parsed.surface?.manage).toEqual({ account_route_id: "account", settings_route_id: "settings" });
      } else {
        expect(parsed.presentation?.about).toBeUndefined();
        expect(parsed.surface?.manage).toBeUndefined();
      }
      expect(appRegistrationDigest(parsed)).toBe(appRegistrationDigest(entry));
    }
  });

  it("accepts valid presentation.about and binds it to the approval digest", async () => {
    const state = fixture();
    const beforeDigest = appRegistrationDigest(state.registration);
    const about = {
      developer_name: "River Studio",
      website_url: "https://river.example/",
      privacy_url: "https://river.example/legal/privacy",
      terms_url: "https://river.example/legal/terms",
      support_url: "https://support.river.example/help",
    };
    const changed: Registration = { ...state.registration, presentation: { about } };
    expect(appRegistrationDigest(changed)).not.toBe(beforeDigest);
    state.environment.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify([changed]);
    expect(await state.resolve()).toEqual({ status: "feature_unavailable" });
    state.version.manifest_digest = appRegistrationDigest(changed);
    expect(await state.resolve()).toMatchObject({ status: "ready", registration: { presentation: { about } } });
  });

  it("refuses empty about blocks, unknown about fields, and URLs outside AppPublicUrlSchema at parse (hard)", () => {
    const { registration } = fixture();
    for (const badAbout of [
      {},
      { developer_name: "   " },
      { developer_name: "a".repeat(121) },
      { support_email: "help@river.example" },
      { website_url: "https://river.example" },
      { privacy_url: "http://river.example/privacy" },
      { terms_url: "https://river.example/terms?lang=en" },
      { support_url: "https://river.example/support#top" },
      { website_url: "https://user@river.example/" },
      { privacy_url: "https://river.example/a/../privacy" },
    ]) {
      const candidate = { ...registration, presentation: { about: badAbout } };
      expect(AppRegistrationSchema.safeParse(candidate).success, JSON.stringify(badAbout)).toBe(false);
      expect(() => appRegistrations({ ATUM_APP_REGISTRATIONS_JSON: JSON.stringify([candidate]) })).toThrow();
    }
  });

  it("accepts valid surface.manage (both roles or single role, with or without ios_route variant) and binds it to the digest", async () => {
    const state = fixture();
    const surface = state.registration.surface!;
    surface.panel_menu.push(
      { ...item("account", "/account"), ios_route: { id: "account-reader", path: "/reader/account" } },
      item("settings", "/settings"),
    );
    surface.ios_non_commerce_route_ids = [...(surface.ios_non_commerce_route_ids ?? []), "account-reader", "settings"];
    const withoutManage = appRegistrationDigest(state.registration);

    surface.manage = { account_route_id: "account", settings_route_id: "settings" };
    expect(AppRegistrationSchema.safeParse(state.registration).success).toBe(true);
    expect(appRegistrationDigest(state.registration)).not.toBe(withoutManage);
    state.environment.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify([state.registration]);
    state.version.manifest_digest = appRegistrationDigest(state.registration);
    expect(await state.resolve()).toMatchObject({
      status: "ready",
      registration: { surface: { manage: { account_route_id: "account", settings_route_id: "settings" } } },
    });

    surface.manage = { account_route_id: "account" };
    expect(AppRegistrationSchema.safeParse(state.registration).success).toBe(true);
    surface.manage = { settings_route_id: "settings" };
    expect(AppRegistrationSchema.safeParse(state.registration).success).toBe(true);
  });

  it("refuses invalid surface.manage declarations: empty, unknown, composer-only, variant id, equal ids, or commerce id", () => {
    const makeSurface = (manage: unknown) => {
      const { registration } = fixture();
      const surface = registration.surface!;
      surface.panel_menu.push(
        { ...item("account", "/account"), ios_route: { id: "account-reader", path: "/reader/account" } },
        item("settings", "/settings"),
        item("wallet", "/wallet"),
        item("top_up", "/credits"),
      );
      surface.ios_non_commerce_route_ids = [...(surface.ios_non_commerce_route_ids ?? []), "account-reader", "settings"];
      surface.manage = manage as never;
      return registration;
    };

    for (const [label, manage] of [
      ["empty block", {}],
      ["unknown route", { account_route_id: "does-not-exist" }],
      ["composer-only route", { settings_route_id: "top-up" }],
      ["ios_route variant id instead of parent panel_menu id", { account_route_id: "account-reader" }],
      ["equal route ids", { account_route_id: "account", settings_route_id: "account" }],
      ["iOS commerce id wallet", { account_route_id: "wallet" }],
      ["iOS commerce id top_up", { settings_route_id: "top_up" }],
      ["extra field", { account_route_id: "account", extra: "x" }],
    ] as const) {
      expect(AppRegistrationSchema.safeParse(makeSurface(manage)).success, label).toBe(false);
    }
  });
});
