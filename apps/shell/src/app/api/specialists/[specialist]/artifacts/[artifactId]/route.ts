import "server-only";
import { providerFetch } from "@/lib/provider-http";

import { ArtifactResponseSchema } from "@atum/protocol";
import { NextResponse } from "next/server";

import { resolveActionResourceAuthority } from "@/lib/actions/resource-authority";
import { negotiateSpecialistCapabilities } from "@/lib/specialists/capabilities";
import { sanitizeArtifactEmbeds } from "@/lib/specialists/embed";
import { resolveLinkedSpecialistSubject } from "@/lib/specialists/linked-subject";
import { getSpecialistServiceConfig, specialistEndpoint } from "@/lib/specialists/server";
import { createClient } from "@/lib/supabase/server";

export const runtime = "nodejs";

function isValidResourceId(value: string): boolean {
  return value.length >= 1 && value.length <= 200 && !value.includes("/") && !value.includes("\\");
}

export async function GET(
  _request: Request,
  context: { params: Promise<{ specialist: string; artifactId: string }> },
) {
  const { specialist: rawSpecialist, artifactId } = await context.params;
  if (!isValidResourceId(artifactId)) {
    return NextResponse.json({ error: "invalid_artifact_id" }, { status: 400 });
  }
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

  try {
    const url = specialistEndpoint(
      service.baseUrl,
      `/api/atum/artifacts/${encodeURIComponent(artifactId)}`,
    );
    const headers = new Headers({ authorization: `Bearer ${service.token}`, "atum-protocol-version": "0" });
    if (service.registration.artifactAccess === "action_resource") {
      const authority = await resolveActionResourceAuthority(user.id, specialistId, artifactId);
      if (!authority) return NextResponse.json({ error: "artifact_not_found" }, { status: 404 });
      headers.set("atum-subject-id", authority.subjectId);
      headers.set("atum-installation-id", authority.installationId);
    } else {
      // Moon's deployed v0 artifact API uses an owner lookup. Project settled
      // links into the pairwise subject instead of leaking the Atum UUID.
      const subject = await resolveLinkedSpecialistSubject(user.id, specialistId);
      if (!subject.ok) return NextResponse.json({ error: subject.error }, { status: 503 });
      url.searchParams.set("user_id", subject.subjectId);
    }
    const response = await providerFetch(url, {
      headers,
      cache: "no-store",
      signal: AbortSignal.timeout(15_000),
    });
    if (response.status === 404) {
      return NextResponse.json({ error: "artifact_not_found" }, { status: 404 });
    }
    if (!response.ok || response.headers.get("atum-protocol-version") !== "0") {
      return NextResponse.json({ error: "artifact_unavailable" }, { status: 502 });
    }
    const parsed = ArtifactResponseSchema.safeParse(await response.json().catch(() => null));
    if (!parsed.success || parsed.data.artifact.artifact_id !== artifactId) {
      return NextResponse.json({ error: "specialist_invalid_response" }, { status: 502 });
    }
    const artifact = sanitizeArtifactEmbeds(
      [parsed.data.artifact],
      service.baseUrl,
      capabilities.enabled.includes("panel.embed"),
    )[0];
    return NextResponse.json({ artifact }, { headers: { "cache-control": "private, no-store" } });
  } catch {
    return NextResponse.json({ error: "artifact_unavailable" }, { status: 502 });
  }
}
