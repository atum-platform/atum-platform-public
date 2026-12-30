import { z } from "zod";

/**
 * Presentation-only roster state shared by app descriptors and official-account
 * rows. It never grants executable availability: `availability` and the
 * identity/trust/launch fields remain their own authorities. An older producer
 * omits it and an older parser strips it.
 */
export const RosterStateSchema = z.enum(["available", "coming_soon"]);
export type RosterState = z.infer<typeof RosterStateSchema>;
