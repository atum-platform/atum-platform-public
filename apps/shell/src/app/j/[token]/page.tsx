import type { Metadata } from "next";
import { headers } from "next/headers";
import { notFound } from "next/navigation";

import { publicSiteOrigin } from "@/lib/hostnames";
import { JOIN_TOKEN } from "@/lib/invite-join";
import { pickInviteLanguage } from "@/lib/invite-landing-copy";

import { JoinHandoff } from "../join-handoff";

export const metadata: Metadata = {
  title: "Team invite · Atum",
  robots: { index: false, follow: false, noarchive: true },
};

/**
 * Legacy `/j/<token>` links (older mail and shared links). The token is already in this request's
 * path, which is unavoidable, so the server does the minimum: it checks the shape, never uses the
 * value, never logs it and never puts it in the HTML. The client lifts it out of the address bar and
 * immediately rewrites the URL to `/j#<token>`, then does the same body-only lookup as the new form.
 */
export default async function LegacyTeamInvitePage({ params, searchParams }: {
  params: Promise<{ token: string }>; searchParams?: Promise<{ lang?: string | string[] }>;
}) {
  if (!JOIN_TOKEN.test((await params).token)) notFound();
  const query = (await searchParams)?.lang;
  const language = pickInviteLanguage(typeof query === "string" ? query : undefined, (await headers()).get("accept-language"));
  return <JoinHandoff initialLanguage={language} origin={publicSiteOrigin(process.env)} />;
}
