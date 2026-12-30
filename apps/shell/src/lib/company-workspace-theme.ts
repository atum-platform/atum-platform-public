/*
 * OKLCH gamut mapping and contrast math adapted from atum-work/apps/web/src/themePalette.ts.
 * MIT License
 *
 * Copyright (c) 2026 T3 Tools Inc.
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */
import { z } from "zod";

const revision = z.number().int().nonnegative();
const common = {
  requestId: z.string().regex(/^[A-Za-z0-9_-]{1,128}$/),
  expectedAvatarRevision: revision,
  expectedThemeRevision: revision,
};
const swatch = z.object({
  l: z.number().finite().min(0).max(1),
  c: z.number().finite().min(0).max(0.4),
  h: z.number().finite().min(0).max(360),
}).strict();
export const themeInput = z.discriminatedUnion("action", [
  z.object({ ...common, action: z.literal("reset") }).strict(),
  z.object({ ...common, action: z.literal("set"), swatches: z.array(swatch).max(4),
    selection: z.number().int().min(0).max(3) }).strict(),
]).refine(v => v.action === "reset" || !v.swatches.length || v.selection < v.swatches.length);

const hex = z.string().regex(/^#[0-9a-fA-F]{6}$/);
const mode = z.object({ accent: hex, onAccent: hex, accentText: hex, accentSoft: hex,
  focusRing: hex, sidebarWash: hex }).strict();
const revisions = { avatarRevision: revision, themeRevision: revision };
export const themeSummary = z.discriminatedUnion("state", [
  z.object({ ...revisions, state: z.literal("derived"), tokens: z.object({ light: mode, dark: mode }).strict() }).strict(),
  z.object({ ...revisions, state: z.enum(["off", "neutral"]), tokens: z.null() }).strict(),
]);
export const themeConflict = z.object({ error: z.literal("matrix_409"), ...revisions }).strict();

type Seed = z.infer<typeof swatch>;
type RGB = [number, number, number];

function linear(l: number, c: number, h: number): RGB {
  const a = c * Math.cos(h * Math.PI / 180), b = c * Math.sin(h * Math.PI / 180);
  const x = (l + 0.3963377774 * a + 0.2158037573 * b) ** 3;
  const y = (l - 0.1055613458 * a - 0.0638541728 * b) ** 3;
  const z = (l - 0.0894841775 * a - 1.291485548 * b) ** 3;
  return [4.0767416621*x - 3.3077115913*y + 0.2309699292*z,
    -1.2684380046*x + 2.6097574011*y - 0.3413193965*z,
    -0.0041960863*x - 0.7034186147*y + 1.707614701*z];
}

// Preserve hue and lightness by reducing only out-of-gamut chroma.
function paint(l: number, c: number, h: number): string {
  let low = 0, high = c;
  const fits = (chroma: number) => linear(l, chroma, h).every(v => v >= -0.0001 && v <= 1.0001);
  if (fits(c)) low = c;
  while (high - low > 1e-6) {
    const mid = (low + high) / 2;
    if (fits(mid)) low = mid;
    else high = mid;
  }
  return "#" + linear(l, low, h).map(v => {
    const channel = v <= 0.0031308 ? v * 12.92 : 1.055 * v ** (1 / 2.4) - 0.055;
    return Math.round(Math.max(0, Math.min(1, channel)) * 255).toString(16).padStart(2, "0");
  }).join("");
}

function luminance(hex: string) {
  function channel(i: number) {
    const c = Number.parseInt(hex.slice(i, i + 2), 16) / 255;
    return c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4;
  }
  return 0.2126 * channel(1) + 0.7152 * channel(3) + 0.0722 * channel(5);
}

// Every opaque ground a client may paint these tokens on: the contract surface/ground plus the
// canonical atum-app desktop --atum-bg-high / --atum-bg / --atum-bg-low for each mode.
export const THEME_GROUNDS: Readonly<Record<"light" | "dark", readonly string[]>> = {
  light: ["#ffffff", "#f6f7f9", "#fbfbfc", "#f4f5f7", "#eef0f3"],
  dark: ["#18191d", "#101114", "#1e2025", "#17181c", "#121316"],
};

function palette(seed: Seed, dark: boolean) {
  const grounds = THEME_GROUNDS[dark ? "dark" : "light"], surface = grounds[0]!;
  const tint = (l: number, cap = 0.22) => paint(l, Math.min(seed.c, cap), seed.h);
  // Search toward the opposite pole. Keep the actual passing 8-bit sample.
  function readable(start: number, backgrounds: string[], ratio: number) {
    const against = backgrounds.map(luminance);
    let from = start, to = dark ? 1 : 0;
    for (let i = 0; i < 16; i++) {
      const mid = i === 0 ? start : (from + to) / 2;
      const y = luminance(tint(mid));
      if (against.every(b => (Math.max(y, b) + 0.05) / (Math.min(y, b) + 0.05) >= ratio)) {
        if (!i) return tint(mid);
        to = mid;
      } else from = mid;
    }
    return tint(to);
  }
  const accentSoft = tint(dark ? 0.27 : 0.95, 0.035);
  const focusRing = readable(dark ? 0.4 : 0.8, [...grounds], 3);
  const accent = readable(seed.l, [focusRing, ...grounds], 3);
  return { accent, onAccent: surface, accentText: readable(seed.l, [...grounds, accentSoft], 4.5),
    accentSoft, focusRing, sidebarWash: tint(dark ? 0.22 : 0.98, 0.016) };
}

export function themePalette(seed: Seed | null) {
  const color = seed ?? { l: 0.55, c: 0, h: 0 };
  return { light: palette(color, false), dark: palette(color, true) };
}

// Only Shell produces this positional RGB vector. No client-supplied token names cross the RPC.
export function themeRgb(input: z.infer<typeof themeInput>) {
  const seed = input.action === "set" && input.swatches[input.selection];
  if (!seed || !input.expectedAvatarRevision || seed.c < 0.04 || seed.l < 0.15 || seed.l > 0.93) return null;
  const tokens = themePalette(seed);
  return [tokens.light, tokens.dark].flatMap(m =>
    [m.accent, m.onAccent, m.accentText, m.accentSoft, m.focusRing, m.sidebarWash]
      .map(value => Number.parseInt(value.slice(1), 16)));
}
