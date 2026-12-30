// Stroke icons for the owner console (decorative: always aria-hidden).
import type { ReactElement } from "react";

const PATHS: Record<string, ReactElement> = {
  pulse: <path d="M2 10h3.5l2-5 3 10 2-5H18" />,
  people: <><circle cx="7.5" cy="7" r="2.8" /><path d="M2.5 16c.6-2.8 2.6-4.2 5-4.2s4.4 1.4 5 4.2" /><path d="M13 4.6a2.6 2.6 0 0 1 0 5M14.5 12.2c1.6.5 2.6 1.8 3 3.8" /></>,
  box: <><path d="M10 2.5 17 6v8l-7 3.5L3 14V6z" /><path d="M3 6l7 3.5L17 6M10 9.5v8" /></>,
  coins: <><ellipse cx="8" cy="6" rx="5" ry="2.5" /><path d="M3 6v3c0 1.4 2.2 2.5 5 2.5s5-1.1 5-2.5V6" /><path d="M7 13.4c.3 1.2 2.4 2.1 5 2.1 2.8 0 5-1.1 5-2.5v-3c0-1.2-1.6-2.2-3.8-2.4" /></>,
  server: <><rect x="3" y="3" width="14" height="6" rx="1.5" /><rect x="3" y="11" width="14" height="6" rx="1.5" /><path d="M6 6h.01M6 14h.01" /></>,
  search: <><circle cx="9" cy="9" r="5.5" /><path d="m13 13 4 4" /></>,
  sun: <><circle cx="10" cy="10" r="3.2" /><path d="M10 2v2M10 16v2M2 10h2M16 10h2M4.3 4.3l1.4 1.4M14.3 14.3l1.4 1.4M4.3 15.7l1.4-1.4M14.3 5.7l1.4-1.4" /></>,
  moon: <path d="M16 12.5A6.5 6.5 0 0 1 7.5 4a6.5 6.5 0 1 0 8.5 8.5z" />,
  monitor: <><rect x="2.5" y="3.5" width="15" height="10" rx="1.5" /><path d="M7 17h6M10 13.5V17" /></>,
  phone: <><rect x="6" y="2.5" width="8" height="15" rx="2" /><path d="M9.5 15h1" /></>,
  briefcase: <><rect x="2.5" y="6" width="15" height="10" rx="1.5" /><path d="M7 6V4.5A1.5 1.5 0 0 1 8.5 3h3A1.5 1.5 0 0 1 13 4.5V6M2.5 10.5h15" /></>,
  globe: <><circle cx="10" cy="10" r="7" /><path d="M3 10h14M10 3c2 2.2 2.8 4.5 2.8 7s-.8 4.8-2.8 7c-2-2.2-2.8-4.5-2.8-7S8 5.2 10 3z" /></>,
  failed: <><circle cx="10" cy="10" r="7" /><path d="m7.5 7.5 5 5M12.5 7.5l-5 5" /></>,
  warning: <><path d="M10 3 18 16.5H2z" /><path d="M10 8v4M10 14.2h.01" /></>,
  check: <path d="m4 10.5 4 4 8-9" />,
  checkCircle: <><circle cx="10" cy="10" r="7" /><path d="m6.8 10.2 2.2 2.2 4.3-4.6" /></>,
  clock: <><circle cx="10" cy="10" r="7" /><path d="M10 6v4l2.5 2" /></>,
  download: <><path d="M10 3v10M6 9.5l4 4 4-4" /><path d="M3.5 16.5h13" /></>,
  user: <><circle cx="10" cy="7" r="3" /><path d="M4 17c.8-3 3.2-4.5 6-4.5s5.2 1.5 6 4.5" /></>,
  userPlus: <><circle cx="8" cy="7" r="3" /><path d="M2.5 17c.8-3 3-4.5 5.5-4.5 1.3 0 2.5.4 3.4 1.1M15 10v6M12 13h6" /></>,
  chat: <path d="M4 4.5h12a1 1 0 0 1 1 1V13a1 1 0 0 1-1 1H9l-4 3v-3H4a1 1 0 0 1-1-1V5.5a1 1 0 0 1 1-1z" />,
  card: <><rect x="2.5" y="4.5" width="15" height="11" rx="1.5" /><path d="M2.5 8h15M5.5 12.5h3" /></>,
  plug: <><path d="M7 2.5v4M13 2.5v4" /><path d="M5 6.5h10v3a5 5 0 0 1-10 0z" /><path d="M10 14.5v3" /></>,
  refresh: <><path d="M16 10a6 6 0 1 1-1.8-4.3" /><path d="M16 3.5v3h-3" /></>,
  app: <><rect x="3" y="3" width="6" height="6" rx="1.5" /><rect x="11" y="3" width="6" height="6" rx="1.5" /><rect x="3" y="11" width="6" height="6" rx="1.5" /><rect x="11" y="11" width="6" height="6" rx="1.5" /></>,
  move: <><path d="M3 10h14M13 6l4 4-4 4" /></>,
  external: <><path d="M11 3.5h5.5V9" /><path d="m16.5 3.5-7 7" /><path d="M14 11.5v4a1 1 0 0 1-1 1H4.5a1 1 0 0 1-1-1V7a1 1 0 0 1 1-1h4" /></>,
  chevronRight: <path d="m8 5 5 5-5 5" />,
  arrowRight: <><path d="M4 10h12M12 6l4 4-4 4" /></>,
  database: <><ellipse cx="10" cy="5" rx="6" ry="2.5" /><path d="M4 5v10c0 1.4 2.7 2.5 6 2.5s6-1.1 6-2.5V5M4 10c0 1.4 2.7 2.5 6 2.5s6-1.1 6-2.5" /></>,
  flag: <><path d="M4.5 17.5V3" /><path d="M4.5 3.5h10l-2 3.5 2 3.5h-10" /></>,
};

export type IconName = keyof typeof PATHS;

export function Icon({ name, className }: { name: IconName; className?: string }) {
  return (
    <svg viewBox="0 0 20 20" aria-hidden="true" focusable="false" className={className}>
      {PATHS[name]}
    </svg>
  );
}

/** The Atum crescent mark (ink only). */
export function AtumMark() {
  return (
    <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false">
      <path fill="currentColor" d="M15.6 3.2A9 9 0 1 0 20.8 15 7.2 7.2 0 0 1 15.6 3.2z" />
    </svg>
  );
}
