import { GOOGLE_PERSONAL_READ, GooglePersonalScopesSchema } from "@atum/protocol";
import type { MatrixGoogleToolAction } from "./matrix-google-tools.ts";

// Positive list. A new command cannot implicitly inherit access to a service.
// This is checked before the broker refreshes and before a tool can propose,
// dispatch or retry an operation.
export function allowsPersonalRead(scopes: readonly string[], action?: MatrixGoogleToolAction): boolean {
  if (!GooglePersonalScopesSchema.safeParse(scopes).success) return false;
  switch (action) {
    case "status": return true;
    case "search_drive": case "read_file": return scopes.includes(GOOGLE_PERSONAL_READ.drive);
    case "agenda": return scopes.includes(GOOGLE_PERSONAL_READ.calendar);
    case "waiting": case "search_mail": case "read_thread": case "read_message":
    case "list_labels": case "list_drafts": case "download_attachment":
      return scopes.includes(GOOGLE_PERSONAL_READ.gmail);
    default: return false;
  }
}
