/*
 * Shared identity primitives: avatar, verification mark, assistant face.
 *
 * Extracted so the shell and the gates render identity identically. Before
 * this, the verified badge existed in two places with two different golds,
 * and the avatar circle in eight places with three different conventions.
 */

/*
 * Specialist colour never fills a surface — it is always laid over the
 * neutral shell as a low-alpha tint, with the solid colour reserved for the
 * glyph on top. Reproduces the design document's own `tint(hex, alpha)`.
 */
export function tint(hex: string | null | undefined, alpha: number) {
  if (!hex) return undefined;
  const value = Number.parseInt(hex.replace("#", ""), 16);
  if (Number.isNaN(value)) return undefined;
  return `rgba(${(value >> 16) & 255},${(value >> 8) & 255},${value & 255},${alpha})`;
}

export function CheckIcon({ className }: { className?: string }) {
  return <svg aria-hidden viewBox="0 0 16 16" className={className} fill="none" stroke="currentColor" strokeWidth="2.1" strokeLinecap="round" strokeLinejoin="round"><path d="m4 8.4 2.7 2.6L12 5.4" /></svg>;
}

/*
 * D9's verification mark, as a corner overlay on the avatar — the platform
 * verification idiom, not a glyph floating beside the name.
 *
 * The design document renders no verification badge anywhere and defines no
 * gold in the shell palette, so the craft is derived from its icon language
 * rather than invented: a drawn check (not the "✓" glyph), on the document's
 * single gold #a9701c (token --verify, NOT the unsourced #b99232 the previous
 * pass used). The ring is painted in whatever surface the avatar sits on, so
 * the badge reads as cut out of the avatar edge.
 */
// Sits top-right: the platform verification position, and it keeps clear of
// the presence dot, which sits bottom-right on human avatars.
export function VerifiedBadge({ label, size, ringClass }: { label: string; size: number; ringClass: string }) {
  return (
    <span
      role="img"
      aria-label={label}
      title={label}
      className={`absolute -right-px -top-px z-[1] grid place-items-center rounded-full bg-verify text-card ring-2 ${ringClass}`}
      style={{ height: size, width: size }}
    >
      <CheckIcon className="h-[68%] w-[68%]" />
    </span>
  );
}

/*
 * Trợ lý's default face. D9 keeps the assistant colourless — no accent, no
 * logo — so this is line work in ink on the neutral avatar fill, drawn in the
 * same 1.4-stroke language as the rest of the shell. User-replaceable from
 * the naming modal.
 */
export function AssistantMark({ className }: { className?: string }) {
  return (
    <svg aria-hidden viewBox="0 0 24 24" className={className} fill="none" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" strokeLinejoin="round">
      <circle cx="12" cy="3.3" r="1.05" fill="currentColor" stroke="none" />
      <path d="M12 4.5v2.1" />
      <rect x="4.5" y="6.7" width="15" height="11.8" rx="4.2" />
      <circle cx="9.4" cy="12.2" r="1.2" fill="currentColor" stroke="none" />
      <circle cx="14.6" cy="12.2" r="1.2" fill="currentColor" stroke="none" />
      <path d="M10.1 15.4h3.8" />
      <path d="M2.6 11v3.2M21.4 11v3.2" />
    </svg>
  );
}

/*
 * One avatar, every site.
 *
 * Humans get a circle and a presence dot; specialists get the design
 * document's squircle. `ringClass` must name the surface the avatar sits on
 * so the overlays read as cut into the edge.
 */
export function Avatar({
  size,
  round = false,
  accent = null,
  src = null,
  glyph = null,
  initials = "",
  assistant = false,
  verifiedLabel = null,
  presence = false,
  ringClass = "ring-panel",
  className = "",
}: {
  size: number;
  round?: boolean;
  accent?: string | null;
  src?: string | null;
  glyph?: string | null;
  initials?: string;
  assistant?: boolean;
  verifiedLabel?: string | null;
  presence?: boolean;
  ringClass?: string;
  className?: string;
}) {
  const radius = round ? 999 : Math.round(size * 0.32);
  const badge = Math.max(12, Math.round(size * 0.4));
  return (
    <span className={`relative grid shrink-0 place-items-center ${className}`} style={{ height: size, width: size }}>
      <span
        className="grid h-full w-full place-items-center overflow-hidden bg-avatar font-semibold text-ink-soft"
        style={{ borderRadius: radius, fontSize: Math.max(9, Math.round(size * 0.32)), ...(accent ? { background: tint(accent, 0.12), color: accent } : null) }}
      >
        {src ? <img src={src} alt="" className="h-full w-full object-cover" />
          : assistant ? <AssistantMark className="h-[62%] w-[62%] text-ink-muted" />
            : (glyph ?? initials)}
      </span>
      {presence ? <span aria-hidden className={`absolute bottom-0 right-0 rounded-full bg-online ring-2 ${ringClass}`} style={{ height: Math.round(badge * 0.8), width: Math.round(badge * 0.8) }} /> : null}
      {verifiedLabel ? <VerifiedBadge label={verifiedLabel} size={badge} ringClass={ringClass} /> : null}
    </span>
  );
}
