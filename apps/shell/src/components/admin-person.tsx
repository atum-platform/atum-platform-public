import type { ReactNode } from "react";
import { MasNotice, PersonFlags, personName, When } from "@/components/admin-people";
import { AdminConsole, Badge, Bars, Card, fmt, Stat, Stats, Table, type Tone } from "@/components/admin-ui";
import {
  ADMIN_TIME_ZONE,
  formatLocalDay,
  formatLocalTime,
  formatProtons,
  localDay,
  relativeTime,
  type AdminPersonDetail,
  type PersonEvent,
} from "@/lib/admin-people";
import type { MasSession } from "@/lib/admin-people-mas";
import { managedSelectionName, managedServingModelName } from "@/lib/managed-model-display";

type Detail = Extract<AdminPersonDetail, { ok: true }>;

const KIND_LABELS: Record<string, string> = {
  signup: "Sign-up", handle: "Handle", assistant: "Assistant", move: "Move", cloud: "Cloud", trial: "Trial",
  turn: "Turn", routine: "Routine", sweep: "Sweep", nudge: "Nudge", app_start: "App", app_message: "App",
  money: "Money", team_space: "Team Space", device: "Mac", google: "Google", verification: "Verification",
};

function outcomeTone(outcome: string | undefined): Tone {
  if (!outcome) return "muted";
  if (/^(failed|uncertain|aborted|refused|undeliverable|revoked|expired|cancelled)/u.test(outcome)) return "bad";
  if (/^(stopped|skipped|superseded|pending|creating|provisioning|awaiting|claimed|dispatched|invited)/u.test(outcome)) return "warn";
  if (/^(answered|completed|committed|active|ready|paid|published|assigned|admin|member)/u.test(outcome)) return "good";
  return "muted";
}

function Fact({ label, children }: { label: string; children: ReactNode }) {
  return (
    <div className="min-w-0">
      <dt className="text-xs text-ink-muted">{label}</dt>
      <dd className="mt-0.5 break-words text-sm">{children}</dd>
    </div>
  );
}

function Mono({ children }: { children: ReactNode }) {
  return <span className="break-all font-mono text-xs">{children}</span>;
}

const none = <span className="text-ink-faint">—</span>;

function signedProtons(micro: number) {
  return `${micro > 0 ? "+" : micro < 0 ? "−" : ""}${formatProtons(Math.abs(micro))} Protons`;
}

function EventMeta({ event }: { event: PersonEvent }) {
  const parts: ReactNode[] = [];
  if (event.assistant) parts.push(<span key="a">{event.assistant}</span>);
  if (event.model || event.provider_model) {
    parts.push(<span key="m" className="text-xs">{managedServingModelName(event.provider_model)}</span>);
  }
  if (event.place) parts.push(<span key="p">{event.place === "mac" ? "Mac" : event.place}</span>);
  if (event.duration_seconds !== undefined) parts.push(<span key="d" className="tabular-nums">{fmt(event.duration_seconds)} s</span>);
  if (event.charged_micro_protons !== undefined) parts.push(<span key="c" className="tabular-nums">charged {formatProtons(event.charged_micro_protons)} Protons</span>);
  if (event.amount_micro_protons !== undefined) parts.push(<span key="x" className="tabular-nums">{signedProtons(event.amount_micro_protons)}</span>);
  if (event.amount_vnd !== undefined) parts.push(<span key="v" className="tabular-nums">{fmt(event.amount_vnd)} VND</span>);
  if (parts.length === 0) return null;
  return <p className="mt-0.5 flex flex-wrap gap-x-2 text-xs text-ink-muted">{parts.flatMap((part, i) => i ? [<span key={`s${i}`} aria-hidden>·</span>, part] : [part])}</p>;
}

function Timeline({ events }: { events: PersonEvent[] }) {
  if (events.length === 0) return <p className="text-sm text-ink-muted">No activity in the last 30 days.</p>;
  const groups: { day: string; label: string; events: PersonEvent[] }[] = [];
  for (const event of events) {
    const day = localDay(event.at);
    if (groups.at(-1)?.day !== day) groups.push({ day, label: formatLocalDay(event.at), events: [] });
    groups.at(-1)!.events.push(event);
  }
  return (
    <div className="space-y-4">
      {groups.map((group) => (
        <section key={group.day} aria-label={group.label}>
          <h3 className="sticky top-0 z-[1] -mx-1 bg-card/95 px-1 py-1 text-xs font-semibold uppercase tracking-wider text-ink-muted">{group.label}</h3>
          <ol className="divide-y divide-line">
            {group.events.map((event) => (
              <li key={event.key} className="grid grid-cols-[3.25rem_1fr] gap-x-3 py-2 sm:grid-cols-[3.5rem_6.5rem_1fr]">
                <span className="pt-0.5 text-xs tabular-nums text-ink-soft"><When iso={event.at}>{formatLocalTime(event.at)}</When></span>
                <span className="hidden pt-0.5 sm:block"><Badge tone="info">{KIND_LABELS[event.kind] ?? event.kind}</Badge></span>
                <div className="min-w-0">
                  <p className="flex flex-wrap items-center gap-x-2 gap-y-1 text-sm">
                    <span className="sm:hidden"><Badge tone="info">{KIND_LABELS[event.kind] ?? event.kind}</Badge></span>
                    <span className="font-medium">{event.summary}</span>
                    {event.outcome ? <Badge tone={outcomeTone(event.outcome)}>{event.outcome}</Badge> : null}
                  </p>
                  <EventMeta event={event} />
                </div>
              </li>
            ))}
          </ol>
        </section>
      ))}
    </div>
  );
}

function Sessions({ sessions, state }: { sessions: MasSession[] | null; state: Detail["mas"] }) {
  if (state !== "ok" || sessions === null) return <p className="text-sm text-ink-muted">Sign-ins are not available right now.</p>;
  const kinds = { browser: "Browser sign-in", app: "App session", matrix: "Matrix session" } as const;
  return (
    <Table head={["Sign-in", "Started", "Last active", "Ended"]}
      rows={sessions.map((s) => [<span key="d">{s.device}<span className="block text-xs text-ink-muted">{kinds[s.kind]}</span></span>, <When key="c" iso={s.createdAt} />,
        s.lastActiveAt ? <When key="l" iso={s.lastActiveAt} /> : none,
        s.finishedAt ? <When key="f" iso={s.finishedAt} /> : <Badge key="f" tone="good">open</Badge>])}
      empty="No sign-ins recorded." />
  );
}

export function AdminPersonView({ data, accountLabel, now, olderHref, newestHref, signOutAction, switchAccountAction }: {
  data: Detail;
  accountLabel: string;
  now: number;
  olderHref: string | null;
  newestHref: string | null;
  signOutAction: () => Promise<never>;
  switchAccountAction: () => Promise<never>;
}) {
  const { person, detail } = data;
  return (
    <AdminConsole wide current="people" accountLabel={accountLabel}
      title={<span className="flex flex-wrap items-center gap-2">{personName(person)} <PersonFlags person={person} /></span>}
      signOutAction={signOutAction} switchAccountAction={switchAccountAction}
      subtitle={<>
        <p className="text-base text-ink-soft">
          {person.handle ? `@${person.handle}` : "No handle yet"}{person.email ? ` · ${person.email}` : ""}
        </p>
        <p className="mt-1"><a href="/admin/people" className="underline-offset-2 hover:underline">← All people</a> · Times in {ADMIN_TIME_ZONE} (hover for UTC).</p>
      </>}>
      <MasNotice state={data.mas} />

      <Stats wide>
        <Stat label="Turns 7 d" value={fmt(person.turns_7d)} />
        <Stat label="Messages 7 d" value={fmt(person.messages_7d)} />
        <Stat label="Turns 30 d" value={fmt(person.turns_30d)} />
        <Stat label="Messages 30 d" value={fmt(person.messages_30d)} />
        <Stat label="Protons" value={formatProtons(person.protons.available)} hint={person.protons.held ? `${formatProtons(person.protons.held)} held` : undefined} />
        <Stat label="Last active" value={person.last_active_at ? relativeTime(person.last_active_at, now) : "never"}
          hint={person.last_active_at ? <When iso={person.last_active_at} /> : undefined} />
      </Stats>

      <Card title="Activity per day (30 d)">
        <div className="grid gap-4 sm:grid-cols-2">
          <Bars title="Turns" rows={detail.days.map((d) => ({ day: d.day, value: d.turns }))} />
          <Bars title="Messages" rows={detail.days.map((d) => ({ day: d.day, value: d.messages }))} />
        </div>
      </Card>

      <div className="grid grid-cols-1 gap-4 xl:grid-cols-2">
        <div className="min-w-0 space-y-4">
          <Card title="Profile">
            <dl className="grid grid-cols-1 gap-3 sm:grid-cols-2">
              <Fact label="Signed up"><When iso={person.signed_up_at} /></Fact>
              <Fact label="Sign-in">{person.signIn.length ? person.signIn.join(", ") : none}</Fact>
              <Fact label={person.emails.length > 1 ? "Emails" : "Email"}>
                {person.emails.length ? person.emails.join(", ") : person.email ?? none}
                {person.emailSource === "google" ? <span className="ml-1 text-xs text-ink-muted">(Google)</span> : null}
              </Fact>
              <Fact label="Google account">{person.google_email ? `${person.google_email}${person.google_state ? ` · ${person.google_state}` : ""}` : none}</Fact>
              <Fact label="Verification">{person.verification ?? none}</Fact>
              <Fact label="Account state">{person.state}{person.masStatus ? ` · MAS ${person.masStatus}` : ""}</Fact>
              <Fact label="MAS username">{person.masUsername ? <Mono>{person.masUsername}</Mono> : none}</Fact>
              <Fact label="Matrix ID">{person.matrix_user ? <Mono>{person.matrix_user}</Mono> : none}</Fact>
              <Fact label="Principal"><Mono>{person.id}</Mono></Fact>
              <Fact label="MAS user">{person.mas_user ? <Mono>{person.mas_user}</Mono> : none}</Fact>
            </dl>
          </Card>

          <Card title={`Assistants (${detail.assistants.length})`}>
            <Table head={["Name", "Status", "Model", "Home", "Cloud", "Turns 30 d", "Created"]}
              rows={detail.assistants.map((a) => [
                <span key="n" className="font-medium">{a.name}{a.is_default ? <span className="ml-1 text-xs text-ink-muted">default</span> : null}</span>,
                <Badge key="s" tone={a.status === "active" ? "good" : "muted"}>{a.status}</Badge>,
                a.model ? <span key="m" className="text-xs">{managedSelectionName(a.model)}{a.effort ? ` · ${a.effort}` : ""}</span> : none,
                a.home ?? none, a.cloud ?? none, fmt(a.turns_30d), <When key="c" iso={a.created_at} />,
              ])} empty="No assistants." />
          </Card>

          <Card title={`Team Spaces (${detail.companies.length})`}>
            <Table head={["Team Space", "Role", "State", "Joined"]}
              rows={detail.companies.map((c) => [c.name ?? none, c.role, <Badge key="s" tone={outcomeTone(c.state)}>{c.state}</Badge>,
                c.joined_at ? <When key="j" iso={c.joined_at} /> : <span key="j" className="text-ink-muted">invited <When iso={c.invited_at} /></span>])}
              empty="Not in any Team Space." />
          </Card>

          <Card title="Macs and sign-ins">
            <Table head={["Mac", "State", "Connected"]}
              rows={detail.devices.map((d) => [<span key="n">{d.name}<span className="block text-xs text-ink-muted">{[d.platform, d.os_version].filter(Boolean).join(" ") || "—"}</span></span>,
                <Badge key="s" tone={d.state === "active" ? "good" : "muted"}>{d.state}{d.connected ? " · online" : ""}</Badge>,
                <When key="a" iso={d.added_at} />])}
              empty="No Mac connected." />
            <Sessions sessions={data.sessions} state={data.mas} />
          </Card>
        </div>

        <div className="min-w-0"><Card title="Activity (last 30 days)" action={<span className="text-xs text-ink-muted">newest first · no message content</span>}>
          <Timeline events={detail.events} />
          {(olderHref || newestHref) ? (
            <nav aria-label="Activity pages" className="flex items-center justify-between gap-2 text-sm">
              {newestHref ? <a className="rounded-xl border border-line px-4 py-2 hover:bg-panel" href={newestHref}>← Newest</a> : <span />}
              {olderHref ? <a className="rounded-xl border border-line px-4 py-2 hover:bg-panel" href={olderHref}>Older →</a> : <span />}
            </nav>
          ) : null}
        </Card></div>
      </div>
    </AdminConsole>
  );
}

export function AdminPersonUnavailableView({ accountLabel, signOutAction, switchAccountAction }: {
  accountLabel: string;
  signOutAction: () => Promise<never>;
  switchAccountAction: () => Promise<never>;
}) {
  return (
    <AdminConsole current="people" accountLabel={accountLabel} title="Person"
      signOutAction={signOutAction} switchAccountAction={switchAccountAction}
      subtitle={<p><a href="/admin/people" className="underline-offset-2 hover:underline">← All people</a></p>}>
      <Card title="Profile"><p className="rounded-xl bg-panel p-3 text-sm text-ink-muted">This person&apos;s page is unavailable right now. Refresh in a minute.</p></Card>
    </AdminConsole>
  );
}
