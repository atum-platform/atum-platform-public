import "server-only";
import { providerFetch } from "@/lib/provider-http";

import { ArtifactListingResponseSchema } from "@atum/protocol";
import { NextResponse } from "next/server";

import { negotiateSpecialistCapabilities } from "@/lib/specialists/capabilities";
import { sanitizeArtifactEmbeds } from "@/lib/specialists/embed";
import { resolveLinkedSpecialistSubject } from "@/lib/specialists/linked-subject";
import { getSpecialistServiceConfig, specialistEndpoint } from "@/lib/specialists/server";
import { createClient } from "@/lib/supabase/server";

export const runtime = "nodejs";

export async function GET(_request: Request, context: { params: Promise<{ specialist: string }> }) {
  const { specialist: rawSpecialist } = await context.params;
  const specialistId = rawSpecialist.toLowerCase();
  let service;
  try { service = await getSpecialistServiceConfig(specialistId); }
  catch { return NextResponse.json({ error: "temporarily_unavailable" }, { status: 503 }); }
  if (!service || service.kind !== "remote") {
    return NextResponse.json({ error: "specialist_not_configured" }, { status: 404 });
  }
  const capabilities = negotiateSpecialistCapabilities(service.specialist);
  if (!capabilities.enabled.includes("panel.artifact")) {
    return NextResponse.json({ error: "capability_not_negotiated" }, { status: 403 });
  }

  const auth = await createClient();
  if (!auth) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const subject = await resolveLinkedSpecialistSubject(user.id, specialistId);
  if (!subject.ok) return NextResponse.json({ error: subject.error }, { status: 503 });

  try {
    const url = specialistEndpoint(service.baseUrl, "/api/atum/artifacts");
    url.searchParams.set("user_id", subject.subjectId);
    const response = await providerFetch(url, {
      headers: { authorization: `Bearer ${service.token}`, "atum-protocol-version": "0" },
      cache: "no-store",
      signal: AbortSignal.timeout(15_000),
    });
    if (!response.ok || response.headers.get("atum-protocol-version") !== "0") {
      return NextResponse.json({ error: "artifacts_unavailable" }, { status: 502 });
    }
    const parsed = ArtifactListingResponseSchema.safeParse(await response.json().catch(() => null));
    if (!parsed.success) return NextResponse.json({ error: "specialist_invalid_response" }, { status: 502 });
    return NextResponse.json({
      artifacts: sanitizeArtifactEmbeds(
        parsed.data.artifacts,
        service.baseUrl,
        capabilities.enabled.includes("panel.embed"),
      ),
    }, { headers: { "cache-control": "private, no-store" } });
  } catch {
    return NextResponse.json({ error: "artifacts_unavailable" }, { status: 502 });
  }
}
