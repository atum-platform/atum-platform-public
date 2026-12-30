import type { Metadata } from "next";
import { headers } from "next/headers";

import { publicSiteOrigin } from "@/lib/hostnames";
import { pickInviteLanguage } from "@/lib/invite-landing-copy";

import { JoinHandoff } from "./join-handoff";

export const metadata: Metadata = {
  title: "Team invite · Atum",
  robots: { index: false, follow: false, noarchive: true },
};

/**
 * Public join page. The invite bearer is in the URL fragment (`/j#<token>`), so it never reaches this
 * server or any access log; the page cannot know it. The client reads it, asks the content-free
 * `POST /j/lookup`, and renders. Nothing here logs, stores or renders the token.
 */
export default async function TeamInvitePage({ searchParams }: { searchParams?: Promise<{ lang?: string | string[] }> }) {
  const query = (await searchParams)?.lang;
  const language = pickInviteLanguage(typeof query === "string" ? query : undefined, (await headers()).get("accept-language"));
  return <JoinHandoff initialLanguage={language} origin={publicSiteOrigin(process.env)} />;
}
