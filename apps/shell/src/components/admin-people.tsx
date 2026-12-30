// Small pieces shared by the person detail page (/admin/people/[id]).
import type { ReactNode } from "react";
import { Badge } from "@/components/admin-ui";
import { formatLocal, formatUtc, type AdminPersonRow, type MasState } from "@/lib/admin-people";

export function When({ iso, children }: { iso: string; children?: ReactNode }) {
  return <time dateTime={iso} title={formatUtc(iso)}>{children ?? formatLocal(iso)}</time>;
}

export function PersonFlags({ person }: { person: Pick<AdminPersonRow, "state" | "masStatus"> }) {
  return (
    <>
      {person.state !== "active" ? <Badge tone="bad">{person.state}</Badge> : null}
      {person.masStatus && person.masStatus !== "active" ? <Badge tone="bad" title="MAS account status">{person.masStatus}</Badge> : null}
    </>
  );
}

export function personName(person: Pick<AdminPersonRow, "display_name" | "handle" | "id">) {
  return person.display_name ?? (person.handle ? `@${person.handle}` : `Unnamed · ${person.id.slice(0, 8)}`);
}

export function MasNotice({ state }: { state: MasState }) {
  if (state === "ok") return null;
  return (
    <p role="status" className="rounded-xl border border-progress/30 bg-progress/10 px-3 py-2 text-sm text-ink">
      {state === "unavailable"
        ? "Emails, MAS usernames and sign-in methods are unavailable right now (MAS did not answer). Everything else is current; pinned Google emails still show."
        : "MAS is not configured on this server, so account emails and sign-in methods are not shown. Pinned Google emails still show."}
    </p>
  );
}
