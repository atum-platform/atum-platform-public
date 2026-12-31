import { pickAtumIdLocale, type Locale } from "./copy/index.js";
import { hostedCopy } from "./ui-contracts.js";
import type { IncomingMessage, ServerResponse } from "node:http";
import type Provider from "oidc-provider";
import { active, b64, check, Refusal, now, random, sha256, type Runtime } from "./config.js";
import { sameVersions, validateApproval, type Presentation } from "./authority.js";
import { form, navigation, parameters, redirect } from "./http.js";
import { cookies } from "./provider.js";
import type { MasTransaction, UpstreamMas } from "./upstream-mas.js";

interface UpstreamState {
  interaction: string;
  uid: string;
  client: string;
  tx: MasTransaction;
  locale: Locale;
}
interface Screen {
  interaction: string;
  subject: Presentation;
  csrf: string;
  copy: string;
  locale: Locale;
  client: string;
}

// The provider signs its internal names. Map only this tab's root-scoped cookie pair
// back to those names, before the provider authenticates the signature.
const suffixId = (uid: string) => sha256(uid).slice(0, 40);
export function selectCookies(req: IncomingMessage, jar: Map<string, string>, uid: string) {
  const values: string[] = [];
  for (const name of [cookies.interaction, cookies.resume]) {
    for (const suffix of ["", ".sig"]) {
      const value = jar.get(name + "-" + suffixId(uid) + suffix);
      check(value && (suffix || uid === value), 400, "interaction_expired");
      values.push(name + suffix + "=" + value);
    }
  }
  req.headers.cookie = values.join("; ");
}
export function normalizeCookies(res: ServerResponse, uid: string) {
  const out = res.getHeader("set-cookie");
  if (!out) return;
  const headers = (Array.isArray(out) ? out : [String(out)]).map((line) => {
    const [item, ...attrs] = line.split(";");
    check(item);
    const name = item.split("=")[0]!;
    const primary = name.replace(/\.sig$/, "");
    check(Object.values(cookies).includes(primary));
    if (primary !== cookies.session) check(b64.test(uid));
    const expiry = attrs.filter((x) => /^\s*(?:expires|max-age)=/i.test(x));
    const mapped = primary === cookies.session ? item : item.replace(primary, primary + "-" + suffixId(uid));
    if (item.endsWith("=")) expiry.push(" Max-Age=0");
    return [mapped, ...expiry, " Path=/", " Secure", " HttpOnly", " SameSite=Lax"].join(";");
  });
  if (headers.some((h) => h.startsWith(cookies.resume + "-" + suffixId(uid) + "=;"))) {
    for (const suffix of ["", ".sig"]) {
      headers.push(
        cookies.interaction +
          "-" +
          suffixId(uid) +
          suffix +
          "=; Max-Age=0; Path=/; Secure; HttpOnly; SameSite=Lax",
      );
    }
  }
  res.setHeader("set-cookie", headers);
}

export function interactions(c: Runtime, op: Provider, mas: UpstreamMas) {
  const v = c.vault;
  const details = async (
    req: IncomingMessage,
    res: ServerResponse,
    jar: Map<string, string>,
    uid: string,
  ) => {
    selectCookies(req, jar, uid);
    const detail = await op.interactionDetails(req, res).catch(() => undefined);
    normalizeCookies(res, uid);
    check(detail && detail.uid === uid && !detail.result && detail.exp! > now(), 400, "interaction_expired");
    const d = await active(c, detail.params.client_id);
    return { client: d.client_id, registration: d, exp: detail.exp! };
  };
  async function start(res: ServerResponse, uid: string, client: string, exp: number, switching: boolean, locale: Locale) {
    const { tx, url } = await mas.start(switching);
    const interaction = switching ? random() : uid;
    check(await v.put("Mas", tx.state, { uid, client, tx, interaction, locale }, exp, { unique: true }));
    redirect(res, url);
  }
  return async (
    req: IncomingMessage,
    res: ServerResponse,
    url: URL,
    jar: Map<string, string>,
    setLocale: (locale: Locale) => void,
    clientIp: string,
  ) => {
    if (url.pathname === "/upstream/callback") {
      navigation(req);
      const p = parameters(url.searchParams, [
        "code",
        "state",
        "iss",
        "error",
        "error_description",
        "error_uri",
      ]);
      check(p.state && b64.test(p.state));
      const data = await v.get<UpstreamState>("Mas", p.state);
      check(data, 400, "interaction_expired");
      const { uid, tx, interaction, locale } = data;
      setLocale(locale);
      const bundle = hostedCopy[locale];
      const { client, registration, exp } = await details(req, res, jar, uid);
      check(client === data.client && (await v.take("Mas", p.state)));
      try {
        check(!!p.code !== !!p.error && (!p.iss || p.iss === mas.issuer) && (!c.mas.requireIss || p.iss));
        if (p.error) throw new Refusal(403, p.error === "access_denied" ? "access_denied" : "server_error");
        check(!p.error_description && !p.error_uri);
        const verified = await mas.exchange(url, tx);
        const subject = await c.authority.begin({
          interaction,
          client,
          ...verified,
          ip_bucket: sha256(clientIp),
        });
        check(
          subject.principal &&
            (subject.app_id === undefined || subject.app_id === registration.app_id) &&
            (subject.app_version_id === undefined || subject.app_version_id === registration.version) &&
            subject.account_label &&
            subject.app_label &&
            sameVersions(subject.versions, bundle.versions),
        );
        const screen: Screen = {
          interaction,
          subject,
          client,
          csrf: random(),
          copy: bundle.digest,
          locale: bundle.locale,
        };
        check(await v.put("Screen", uid, screen, exp, { unique: true }));
        return redirect(res, c.issuer + "interaction/" + uid + "/consent");
      } catch (e) {
        if (e instanceof Refusal && e.status === 429) throw e;
        const error =
          e instanceof Refusal && ["access_denied", "temporarily_unavailable"].includes(e.code)
            ? e.code
            : "server_error";
        const location = await op.interactionResult(req, res, { error }, { mergeWithLastSubmission: false });
        check(location === c.issuer + "authorize/" + uid);
        check(await v.put("Resume", uid, { client }, exp, { unique: true }));
        return redirect(res, location);
      }
    }
    const match = /^\/interaction\/([\w-]{43})(?:\/(consent|decision|switch))?$/.exec(url.pathname);
    check(match, 404);
    const lang = url.searchParams.get("lang");
    check(!url.search || (req.method === "GET" && (!match[2] || match[2] === "consent") &&
      url.searchParams.size === 1 && (lang === "vi" || lang === "en")));
    const uid = match[1]!;
    const { client, exp, registration } = await details(req, res, jar, uid);
    if (!match[2]) {
      navigation(req);
      if (await v.get("Screen", uid)) return redirect(res, c.issuer + "interaction/" + uid + "/consent" + url.search);
      check(await v.put("Started", uid, {}, exp, { unique: true }));
      return start(res, uid, client, exp, false, pickAtumIdLocale(lang, req.headers["accept-language"]));
    }
    const screen = await v.get<Screen>("Screen", uid);
    check(screen, 400, "interaction_expired");
    setLocale(screen.locale);
    let bundle = hostedCopy[screen.locale];
    check(
      screen.client === client &&
        screen.copy === bundle.digest &&
        screen.locale === bundle.locale &&
        sameVersions(screen.subject.versions, bundle.versions),
    );
    if (match[2] === "consent") {
      navigation(req);
      if (lang && lang !== screen.locale) {
        // Rotate the CSRF binding with the displayed locale. Never revive a spent screen.
        check((await v.take<Screen>("Screen", uid))?.csrf === screen.csrf, 409, "consent_stale");
        bundle = hostedCopy[pickAtumIdLocale(lang)];
        Object.assign(screen, { locale: bundle.locale, copy: bundle.digest, csrf: random() });
        check(await v.put("Screen", uid, screen, exp, { unique: true }));
        setLocale(bundle.locale);
      }
      res.setHeader("content-security-policy",
        res.getHeader("content-security-policy") + " " + new URL(registration.redirect_uri).origin + " " + new URL(mas.issuer).origin);
      res.setHeader("referrer-policy", "same-origin");
      res.setHeader("content-type", "text/html; charset=utf-8");
      const { account_label, app_label, needs_ack, link_state, connection_confirmed } = screen.subject;
      return res.end(
        c.views.consent(
          {
            action: "/interaction/" + uid + "/decision",
            switchAction: "/interaction/" + uid + "/switch",
            csrf: screen.csrf,
            account_label,
            app_label,
            needs_ack,
            link_state,
            connection_confirmed,
          },
          bundle,
        ),
      );
    }
    check(req.headers.origin === url.origin, 403, "csrf_failed");
    const switching = match[2] === "switch";
    const f = await form(
      req,
      switching
        ? ["csrf"]
        : ["csrf", "copy_digest", "locale", "decision", "account_terms_version", "app_connection_version"],
    );
    check(f.csrf === screen.csrf, 403, "csrf_failed");
    if (switching) {
      check((await v.take<Screen>("Screen", uid))?.csrf === screen.csrf, 403, "csrf_failed");
      return start(res, uid, client, exp, true, screen.locale);
    }
    const decision = f.decision;
    check(decision === "approve" || decision === "deny");
    const acknowledged = f.account_terms_version !== undefined;
    const versions = screen.subject.versions;
    check(
      f.copy_digest === screen.copy &&
        f.locale === screen.locale &&
        (!acknowledged || (screen.subject.needs_ack && f.account_terms_version === String(versions.account_terms))) &&
        (f.app_connection_version === undefined ||
          f.app_connection_version === String(versions.app_connection)),
      409,
      "consent_stale",
    );
    if (decision === "approve")
      check(f.app_connection_version && (!screen.subject.needs_ack || acknowledged), 403);
    const spent = await v.take<Screen>("Screen", uid);
    check(
      spent && spent.csrf === screen.csrf && spent.subject.principal === screen.subject.principal,
      403,
      "csrf_failed",
    );
    const approval = await c.authority.authorize({
      interaction: screen.interaction,
      client,
      decision,
      versions,
      locale: screen.locale,
      copy_digest: screen.copy,
      acknowledged,
    });
    let result: import("oidc-provider").InteractionResults;
    if (decision === "approve") {
      validateApproval(approval, client);
      const ref = approval.grant;
      check(await v.put("Approval", ref, approval, now() + 600, { grantId: ref, unique: true }));
      const props = { clientId: client, accountId: ref, jti: ref };
      const grant = new op.Grant(props);
      grant.addOIDCScope("openid");
      check((await grant.save()) === ref);
      result = { login: { accountId: ref, remember: false }, consent: { grantId: ref } };
    } else result = { error: "access_denied" };
    const location = await op.interactionResult(req, res, result, { mergeWithLastSubmission: false });
    check(location === c.issuer + "authorize/" + uid);
    check(await v.put("Resume", uid, { client }, exp, { unique: true }));
    redirect(res, location);
  };
}
