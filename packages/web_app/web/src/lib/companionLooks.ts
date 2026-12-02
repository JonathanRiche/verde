/// Companion looks (Companions v2): the canonical art, ported faithfully from
/// the design reference `mockups/companion-looks.js` (cubby + 14 shapes,
/// sprout, moss, wren, cap, bloom, bolt, leo, pup). Every look is drawn on the
/// same 46-unit grid as an SVG fragment whose colors are CSS color-mix()
/// expressions over the theme roles (`--accent`, `--warning`, `--danger`) and
/// the companion poles (`--cmp-dark`, `--cmp-light`, `--cmp-muted`,
/// `--cmp-border`, set by lib/theme.ts). Recoloring a companion is therefore
/// only a matter of overriding those variables on its <svg>.
///
/// Pure string building, no DOM: unit-testable and shared by every view.

export type CompanionLook = 'cubby' | 'sprout' | 'moss' | 'wren' | 'cap' | 'bloom' | 'bolt' | 'leo' | 'pup'
export type CubbyShape =
  | 'cube' | 'circle' | 'blob' | 'square' | 'sparkle' | 'clover' | 'heart'
  | 'flower' | 'drop' | 'pill' | 'triangle' | 'house' | 'cog' | 'hexagon'
export type CompanionState = 'idle' | 'thinking' | 'working' | 'waiting' | 'blocked' | 'done'
/// Drawing pose; several states share one (see POSE).
export type Pose = 'idle' | 'approval' | 'paused'

/// Picker order everywhere: Cubby first (the default).
export const COMPANION_LOOKS: readonly CompanionLook[] = ['cubby', 'sprout', 'moss', 'wren', 'cap', 'bloom', 'bolt', 'leo', 'pup']
export const CUBBY_SHAPES: readonly CubbyShape[] = [
  'cube', 'circle', 'blob', 'square', 'sparkle', 'clover', 'heart', 'flower', 'drop', 'pill', 'triangle', 'house', 'cog', 'hexagon',
]
export const COMPANION_STATES: readonly CompanionState[] = ['idle', 'thinking', 'working', 'waiting', 'blocked', 'done']
export const DEFAULT_LOOK: CompanionLook = 'cubby'
export const DEFAULT_SHAPE: CubbyShape = 'cube'

export const LOOK_LABELS: Record<CompanionLook, string> = {
  cubby: 'Cubby', sprout: 'Sprout', moss: 'Moss', wren: 'Wren', cap: 'Cap', bloom: 'Bloom', bolt: 'Bolt', leo: 'Leo', pup: 'Pup',
}
export const SHAPE_LABELS: Record<CubbyShape, string> = {
  cube: 'Cube', circle: 'Circle', blob: 'Blob', square: 'Square', sparkle: 'Sparkle', clover: 'Clover', heart: 'Heart',
  flower: 'Flower', drop: 'Drop', pill: 'Pill', triangle: 'Triangle', house: 'Pentagon', cog: 'Cog', hexagon: 'Hexagon',
}

/// The 12 color swatches offered by the Appearance sheet, in order.
export const COLOR_SWATCHES: readonly string[] = [
  '#f4f4f4', '#8b5a2b', '#ff3b3b', '#ff6a00', '#ff9f0a', '#ffd60a', '#00c46a', '#00b8a9', '#0a84ff', '#8e5cf7', '#ff3ea5', '#8e8e93',
]

export const isCompanionLook = (value: unknown): value is CompanionLook =>
  typeof value === 'string' && (COMPANION_LOOKS as readonly string[]).includes(value)
export const isCubbyShape = (value: unknown): value is CubbyShape =>
  typeof value === 'string' && (CUBBY_SHAPES as readonly string[]).includes(value)

/// Unknown looks (a newer peer) render as the default, never crash.
export const parseLook = (value: unknown): CompanionLook => (isCompanionLook(value) ? value : DEFAULT_LOOK)
export const parseShape = (value: unknown): CubbyShape => (isCubbyShape(value) ? value : DEFAULT_SHAPE)
export const parseState = (value: unknown): CompanionState =>
  typeof value === 'string' && (COMPANION_STATES as readonly string[]).includes(value) ? value as CompanionState : 'idle'

const HEX_COLOR = /^#[0-9a-f]{6}$/i

/// Stored color: 'auto' | 'original' | '#rrggbb' (lowercase). Anything else is 'auto'.
export function parseColor(value: unknown): string {
  if (value === 'auto' || value === 'original') return value
  if (typeof value === 'string' && HEX_COLOR.test(value)) return value.toLowerCase()
  return 'auto'
}

/// What a stored color renders as: with theme matching off, 'auto' pins the
/// Original palette; pinned colors are unaffected.
export function effectiveColor(color: unknown, matchThemeColors: boolean): string {
  const parsed = parseColor(color)
  return parsed === 'auto' && !matchThemeColors ? 'original' : parsed
}

/// The variable a hex pins: the look's key color, the one it is mostly painted from.
export const KEY_VAR: Record<CompanionLook, '--accent' | '--warning' | '--danger'> = {
  cubby: '--accent', sprout: '--accent', moss: '--accent', wren: '--accent',
  cap: '--danger', bloom: '--warning', bolt: '--warning', leo: '--warning', pup: '--warning',
}
/// Verde Legacy roles and poles, pinned whatever the theme.
export const ORIGINAL_VARS: Readonly<Record<string, string>> = {
  '--accent': '#50c878', '--warning': '#fbbf24', '--danger': '#ff6464',
  '--cmp-dark': '#0d1213', '--cmp-light': '#f0f0f5', '--cmp-muted': '#38393e', '--cmp-border': '#375846',
}

/// Per-avatar CSS variable overrides for a stored color.
export function colorVars(look: CompanionLook, color: unknown, matchThemeColors: boolean): Record<string, string> {
  const effective = effectiveColor(color, matchThemeColors)
  if (effective === 'auto') return {}
  if (effective === 'original') return { ...ORIGINAL_VARS }
  return { [KEY_VAR[look]]: effective }
}

/// Avatar state → drawing pose (the mockup's POSE).
export const POSE: Record<CompanionState, Pose> = {
  idle: 'idle', thinking: 'idle', working: 'idle', waiting: 'approval', blocked: 'paused', done: 'idle',
}

// ---- Art (ported from mockups/companion-looks.js) ---------------------------
const mix = (a: string, b: string, t: number): string => `color-mix(in srgb, ${a} ${Math.round((1 - t) * 1000) / 10}%, ${b})`;
const alpha = (c: string, s: number): string => `color-mix(in srgb, ${c} ${s}%, transparent)`;
const BG = 'var(--cmp-dark, var(--chat-black))', TEXT = 'var(--cmp-light, var(--text))', ACCENT = 'var(--accent)', WARNING = 'var(--warning)',
  DANGER = 'var(--danger)', BORDER = 'var(--cmp-border, var(--border))', MUTED = 'var(--cmp-muted, var(--panel-muted))', SHADOW = alpha('#000', 16);
const box = (x: number, y: number, w: number, h: number, r: number, f: string, s?: string | null): string =>
  `<rect x="${x}" y="${y}" width="${w}" height="${h}" rx="${r}" style="fill:${f};${s ? `stroke:${s};stroke-width:1` : ''}"/>`;

const ell = (cx: number, cy: number, rx: number, ry: number, f: string, s?: string | null): string =>
  `<ellipse cx="${cx}" cy="${cy}" rx="${rx}" ry="${ry}" style="fill:${f};${s ? `stroke:${s};stroke-width:1` : ''}"/>`;
const path = (d: string, f?: string | null, s?: string | null, w?: number): string =>
  `<path d="${d}" style="fill:${f || 'none'};${s ? `stroke:${s};stroke-width:${w || 1};stroke-linecap:round;stroke-linejoin:round` : ''}"/>`;
/* Glossy round eye: dark ball with two highlights. Paused gives a sleepy closed curve; approval shifts the gaze. */
function cuteEye(cx: number, cy: number, rx: number, ry: number, dark: string, p: Pose, gaze?: number): string {
  if (p === 'paused') return path(`M${cx - rx} ${cy + .5} Q ${cx} ${cy + ry * .9} ${cx + rx} ${cy + .5}`, null, dark, 1.4);
  const g = p === 'approval' ? (gaze ?? 1) : 0;
  return ell(cx + g * .4, cy, rx, ry, dark) + ell(cx - rx * .32 + g, cy - ry * .34, rx * .4, ry * .36, TEXT) +
    ell(cx + rx * .38 + g, cy + ry * .38, rx * .18, ry * .16, alpha(TEXT, 80));
}

function puffs(list: number[][], fill: string, outline: string): string {
  return list.map(([x, y, r]) => ell(x, y, r + .9, r + .9, outline)).join('') + list.map(([x, y, r]) => ell(x, y, r, r, fill)).join('');
}

function forestGreens(): { deep: string; mid: string; lit: string } {
  return { deep: mix(ACCENT, BG, .28), mid: mix(ACCENT, mix(BG, MUTED, .55), .12), lit: mix(mix(ACCENT, TEXT, .28), ACCENT, .42) };
}

/* ---------------- Sprout v4: seedling hatching from its seed ----------------
   A bright green seedling peeking out of a cracked, speckled seed shell, little leaf hands gripping the rim, two big
   veined leaves on top (sway; droop when blocked), roots poking out underneath, and the broken shell top lying beside
   it. Sinks into the shell when blocked; a hand waves when it needs you. */
function sprout(p: Pose): string {
  const pa = p === 'paused', ap = p === 'approval', d = pa ? 2.2 : 0;
  const body = mix(ACCENT, TEXT, .16), bodyHi = mix(ACCENT, TEXT, .4), bodyOut = mix(ACCENT, BG, .45), dark = mix(BG, MUTED, .06);
  const leafA = mix(ACCENT, BG, .08), leafB = mix(ACCENT, TEXT, .12), vein = alpha(mix(ACCENT, BG, .55), 80), stem = mix(ACCENT, BG, .25);
  const shell = mix(mix(WARNING, DANGER, .18), mix(TEXT, MUTED, .5), .45), shellDk = mix(shell, BG, .35), shellHi = mix(shell, TEXT, .4), shellOut = mix(shell, BG, .5);
  const root = mix(shell, BG, .2);
  let s = ell(23, 48.4, 16, 2, alpha('#000', 26));
  // roots
  s += path('M15 45.6 Q 11 47 8.6 46 M31 45.6 Q 35 47.2 37.6 45.8 M20 47 Q 19 49 17.2 49.2', null, root, 1.1);
  // broken shell top lying beside it
  s += path('M37.6 46.6 C 37.4 42.6, 44.6 41.8, 46 45.6 L 44.6 44.8 L 43.2 46.4 L 41.6 45.2 L 40 46.8 Z', shell, shellOut) + path('M38.8 44.4 Q 40.6 42.8 43 43', null, alpha(shellHi, 80), .7);
  // leaves on top (behind the body), sway
  const lr = pa ? -40 : 0, rr = pa ? 40 : 0, ty = 11 + d;
  s += path(`M23 ${ty + 3} Q 22.4 ${ty - 1} 23 ${ty - 4}`, null, stem, 2);
  s += `<g class="sproutLeaves" style="transform-origin:23px ${ty - 4}px">` +
    `<g transform="rotate(${lr} 23 ${ty - 4})">${path(`M23 ${ty - 4} C 17.6 ${ty - 2.4}, 10.4 ${ty - 4.4}, 8.6 ${ty - 10.6} C 15.4 ${ty - 12.6}, 21.6 ${ty - 10}, 23 ${ty - 4} Z`, leafA, bodyOut)}` +
    `${path(`M22.4 ${ty - 4.6} Q 16.4 ${ty - 6.6} 10.4 ${ty - 9.8}`, null, vein, .8)}${path(`M18.6 ${ty - 6.2} L 17.2 ${ty - 4.2} M15.2 ${ty - 7.6} L 13.4 ${ty - 6} M18.6 ${ty - 6.2} L 18.4 ${ty - 8.8} M15.2 ${ty - 7.6} L 15.4 ${ty - 10}`, null, alpha(vein, 60), .55)}` +
    `${ell(13.4, ty - 9.4, 2, .7, alpha('#fff', 24))}</g>` +
    `<g transform="rotate(${rr} 23 ${ty - 4})">${path(`M23 ${ty - 4} C 28 ${ty - 4.6}, 35.4 ${ty - 8}, 37 ${ty - 14} C 30.4 ${ty - 15}, 24.6 ${ty - 11}, 23 ${ty - 4} Z`, leafB, bodyOut)}` +
    `${path(`M23.6 ${ty - 4.6} Q 29.4 ${ty - 8.6} 35.4 ${ty - 13.2}`, null, vein, .8)}${path(`M27.8 ${ty - 7.4} L 29.4 ${ty - 5.8} M31.2 ${ty - 10} L 33 ${ty - 9} M27.8 ${ty - 7.4} L 27.4 ${ty - 9.8} M31.2 ${ty - 10} L 30.8 ${ty - 12.4}`, null, alpha(vein, 60), .55)}</g></g>`;
  // body
  s += path(`M23 ${ty} C 33.4 ${ty}, 37.6 ${ty + 9}, 37.4 ${ty + 18} L 37.4 40 L 8.6 40 L 8.6 ${ty + 18} C 8.4 ${ty + 9}, 12.6 ${ty}, 23 ${ty} Z`, body, bodyOut);
  s += path(`M11.4 ${ty + 12} C 12 ${ty + 5}, 16 ${ty + 2}, 21 ${ty + 1.6}`, null, alpha(bodyHi, 80), 1.8) + ell(12.6, ty + 15, .8, .8, alpha('#fff', 40));
  // face
  const fy = ty + 12;
  s += cuteEye(17.4, fy, 3, 3.6, dark, p) + cuteEye(28.6, fy, 3, 3.6, dark, p);
  s += ell(13, fy + 4.6, 2.3, 1.3, alpha(DANGER, 40)) + ell(33, fy + 4.6, 2.3, 1.3, alpha(DANGER, 40));
  s += pa ? path(`M21.2 ${fy + 6} Q 23 ${fy + 4.9} 24.8 ${fy + 6}`, null, dark, 1.1) : path(`M20.8 ${fy + 4.6} Q 23 ${fy + 7.2} 25.2 ${fy + 4.6} Q 23 ${fy + 5.6} 20.8 ${fy + 4.6} Z`, dark, dark, .8);
  // seed shell (lower half) with a cracked rim, speckles and a sheen
  s += path('M5.6 33.4 L 8.6 30.6 L 11.6 33.8 L 15 30.4 L 18.8 33.6 L 23 30.2 L 27.2 33.6 L 31 30.4 L 34.4 33.8 L 37.4 30.6 L 40.4 33.4 C 41.6 41.4, 35.6 47.4, 23 47.4 C 10.4 47.4, 4.4 41.4, 5.6 33.4 Z', shell, shellOut);
  s += path('M7.4 38 C 8.4 43.4, 13.6 46, 19 46.4', null, alpha(shellHi, 70), 1.4) + path('M36.6 37 C 36 42, 32.4 45, 28 46', null, alpha(shellDk, 70), 1.6);
  for (const [x, y, r] of [[12.6, 37.6, .7], [17.6, 40.4, .55], [26.6, 38.4, .65], [31.8, 41.2, .7], [21.6, 44, .5], [35, 36.6, .5], [10.6, 42, .5]]) s += ell(x, y, r, r * .8, alpha(shellDk, 80));
  // leaf hands gripping the rim (right one waves when it needs you)
  s += path('M9.4 32.4 C 6.4 31.2, 5 33.2, 6.6 35.2 C 8.4 36, 10.6 35, 11.4 33.4 Z', leafB, bodyOut);
  s += ap ? `<g class="cubbyWave" style="transform-origin:35px 31px">${path('M35.6 30 C 37.4 26.4, 40.6 25.6, 41.8 27.6 C 41.4 30, 38.4 31.6, 35.6 31.2 Z', leafB, bodyOut)}</g>`
          : path('M36.6 32.4 C 39.6 31.2, 41 33.2, 39.4 35.2 C 37.6 36, 35.4 35, 34.6 33.4 Z', leafB, bodyOut);
  return s;
}

/* ---------------- Wren v3: wren on a leafy twig ----------------
   Round body with a cocked-up barred tail (a real wren trait), pale eyebrow stripes, scalloped chest feathers,
   barred wings that flap while working, little toes gripping a twig with leaves and berries. */
function wren(p: Pose): string {
  const { deep, mid, lit } = forestGreens();
  const body = mix(mix(ACCENT, WARNING, .5), TEXT, .22), bodyDk = mix(body, BG, .28), outline = mix(BORDER, ACCENT, .4);
  const belly = mix(TEXT, WARNING, .1), scallop = alpha(mix(belly, WARNING, .5), 70), wing = mix(body, BG, .2), bar = alpha(mix(BG, body, .4), 55);
  const beak = mix(WARNING, DANGER, .22), dark = mix(BG, MUTED, .08), bark = mix(mix(WARNING, DANGER, .3), BG, .55), berry = mix(DANGER, WARNING, .1);
  const pa = p === 'paused', d = pa ? 1.5 : 0;
  let s = ell(23, 49, 17, 1.6, alpha('#000', 22));
  // cocked tail behind the body, with bars
  s += `<g transform="rotate(${pa ? 18 : 0} 36 34)">${path('M34 31 C 38 24, 42 15.4, 46.6 11.6 C 48.8 14.6, 47 22.4, 41 33 Z', bodyDk, outline)}${path('M41.6 22.4 L 46 23.6 M43.4 18 L 47.2 19 M39.8 26.6 L 44.2 28', null, bar, .9)}</g>`;
  // crest tuft
  s += path(`M22.5 ${10 + d} C 18.5 ${6 + d}, 19.5 ${1 + d}, 23.5 ${2.5 + d} C 25.2 ${5 + d}, 24.8 ${7.8 + d}, 22.5 ${10 + d} Z`, mix(body, ACCENT, .4));
  s += path(`M24 ${10 + d} C 26 ${5 + d}, 30.5 ${4 + d}, 31 ${6.8 + d} C 29.5 ${9.2 + d}, 26.8 ${10.4 + d}, 24 ${10 + d} Z`, mix(body, ACCENT, .25));
  // twig with leaves and berries
  s += path('M1 45.6 Q 14 43.6 23 45 Q 34 46.6 45 44.2', null, bark, 2.4) + path('M37 45.4 Q 40 48 42.6 48.2', null, bark, 1.2);
  s += path('M5 45 C 3.6 41.4, 5.4 38.4, 9 38 C 9.4 41.6, 7.6 44.4, 5 45 Z', mid, mix(mid, BG, .35)) + path('M5.4 44.6 Q 6.8 41.4 8.6 38.6', null, alpha(deep, 70), .5);
  s += path('M40.6 44.8 C 43.6 42.6, 46.6 43.4, 47.2 46 C 44.6 47.6, 42 47.2, 40.6 44.8 Z', lit, mix(lit, BG, .35));
  s += ell(11.4, 47, 1.3, 1.3, berry) + ell(13.6, 47.6, 1.1, 1.1, mix(berry, BG, .15)) + ell(11, 46.6, .4, .4, alpha('#fff', 70)) + path('M12.4 45.2 L 12.4 46', null, bark, .5);
  // body
  s += ell(23, 28.5, 19, 18, body, outline);
  s += path('M8 20 C 10 12.6, 16 10.6, 23 10.5', null, alpha(TEXT, 22), 1.8);
  s += ell(23, 37, 11.5, 8.2, belly);
  for (const [x, y] of [[18, 33.4], [23, 32.6], [28, 33.4], [15.6, 37.6], [20.4, 37], [25.6, 37], [30.4, 37.6], [18, 41.2], [23, 41], [28, 41.2]])
    s += path(`M${x - 1.4} ${y} Q ${x} ${y + 1.3} ${x + 1.4} ${y}`, null, scallop, .6);
  // wings with bars, flap while working
  s += `<g class="flapL" style="transform-origin:8px 28px">${path('M8 27 Q 0.5 33 4.5 41 Q 10.5 39.5 10.8 32 Q 10.5 28 8 27 Z', wing, outline)}${path('M4.4 33.6 L 9.4 33 M3.8 36.6 L 9.6 36 M5 39.4 L 9.6 38.6', null, bar, .7)}</g>`;
  s += `<g class="flapR" style="transform-origin:38px 28px">${path('M38 27 Q 45.5 33 41.5 41 Q 35.5 39.5 35.2 32 Q 35.5 28 38 27 Z', wing, outline)}${path('M41.6 33.6 L 36.6 33 M42.2 36.6 L 36.4 36 M41 39.4 L 36.4 38.6', null, bar, .7)}</g>`;
  // toes gripping the twig
  for (const x of [18.4, 27.6]) s += path(`M${x - 1.6} 46.8 Q ${x - 1.4} 44.4 ${x} 44.6 Q ${x + 1.4} 44.4 ${x + 1.6} 46.8 M${x} 44.6 L ${x} 47`, null, beak, 1);
  // pale eyebrow stripes, eyes, blush, beak
  s += path(`M10.8 ${19.6 + d * .4} Q 15.6 ${16.8 + d * .4} 20.2 ${19.4 + d * .4}`, null, alpha(belly, 80), 1.2) + path(`M25.8 ${19.4 + d * .4} Q 30.4 ${16.8 + d * .4} 35.2 ${19.6 + d * .4}`, null, alpha(belly, 80), 1.2);
  s += cuteEye(15.8, 25 + d * .4, 4, 4.6, dark, p) + cuteEye(30.2, 25 + d * .4, 4, 4.6, dark, p);
  s += ell(10.8, 31.5, 3, 1.7, alpha(DANGER, 42)) + ell(35.2, 31.5, 3, 1.7, alpha(DANGER, 42));
  s += path('M20.4 29.3 Q 23 28.1 25.6 29.3 Q 24 32.8 23 32.8 Q 22 32.8 20.4 29.3 Z', beak, mix(BG, WARNING, .5)) + ell(22, 29.4, .8, .35, alpha('#fff', 45));
  return s;
}

/* ---------------- Cubby shapes (Cubby look only) ----------------
   For people who'd rather not pick an animal: Cubby can take a simple shape instead of the jade cube. Every shape
   keeps Cubby's jelly finish (a darker rim underneath for thickness, a gloss highlight), its face, feet and motion. */
const RP = (pts: number[][], f: string, w: number): string => `<polygon points="${pts.map((q) => q.join(',')).join(' ')}" style="fill:${f};stroke:${f};stroke-width:${w};stroke-linejoin:round"/>`;
const starPts = (n: number, r1: number, r2: number, cx: number, cy: number, rot: number): number[][] => Array.from({ length: n * 2 }, (_, i) => { const a = rot + Math.PI * i / n, r = i % 2 ? r2 : r1; return [+(cx + Math.cos(a) * r).toFixed(2), +(cy + Math.sin(a) * r).toFixed(2)]; });
const ngon = (n: number, r: number, cx: number, cy: number, rot: number): number[][] => Array.from({ length: n }, (_, i) => { const a = rot + Math.PI * 2 * i / n; return [+(cx + Math.cos(a) * r).toFixed(2), +(cy + Math.sin(a) * r).toFixed(2)]; });
interface ShapeDef { label: string; gl?: [number, number]; fy?: number; g?: (f: string) => string }
const CUBBY_SHAPE_DEFS: Record<CubbyShape, ShapeDef> = {
  cube: { label: 'Cube' },
  circle: { gl: [15.6, 13.6], label: 'Circle', g: (f: string) => ell(23, 24, 17, 17, f) },
  blob: { label: 'Blob', g: (f: string) => path('M12 13 C 16 5.6, 28.6 5.4, 32.4 10.6 C 40.4 9.6, 43.6 19.6, 38.6 25 C 42.4 32.4, 36.4 41.6, 28.4 38.4 C 24.4 44.6, 12.4 42.6, 11.2 35.4 C 4 33.4, 3.6 22.4, 9.8 19.8 C 8 16.6, 9.2 14.4, 12 13 Z', f) },
  square: { label: 'Square', g: (f: string) => `<g transform="rotate(-9 23 24)">${RP([[10, 11], [36, 11], [36, 37], [10, 37]], f, 7)}</g>` },
  sparkle: { gl: [20, 17.6], label: 'Sparkle', g: (f: string) => path('M23 5 Q 26.4 20.6 42 24 Q 26.4 27.4 23 43 Q 19.6 27.4 4 24 Q 19.6 20.6 23 5 Z', f, f, 5) },
  clover: { label: 'Clover', g: (f: string) => [[16.4, 17.4], [29.6, 17.4], [16.4, 30.6], [29.6, 30.6]].map(([x, y]) => ell(x, y, 8.6, 8.6, f)).join('') + ell(23, 24, 9, 9, f) },
  heart: { gl: [14, 15], label: 'Heart', fy: -1.4, g: (f: string) => path('M23 41.6 C 10 33.6, 4.6 25.6, 5.6 17.4 C 6.6 10, 15.4 6.8, 23 13.8 C 30.6 6.8, 39.4 10, 40.4 17.4 C 41.4 25.6, 36 33.6, 23 41.6 Z', f) },
  flower: { label: 'Flower', g: (f: string) => ngon(6, 10.4, 23, 24, -Math.PI / 2).map(([x, y]) => ell(x, y, 8, 8, f)).join('') + ell(23, 24, 11, 11, f) },
  drop: { gl: [18.4, 18.6], label: 'Drop', fy: 3, g: (f: string) => path('M23 5.6 C 30.4 14.6, 39.6 22, 39.6 30.4 C 39.6 38.4, 32.4 43.4, 23 43.4 C 13.6 43.4, 6.4 38.4, 6.4 30.4 C 6.4 22, 15.6 14.6, 23 5.6 Z', f) },
  pill: { gl: [13, 18.4], label: 'Pill', g: (f: string) => box(4.6, 13.4, 36.8, 22.6, 11.3, f) },
  triangle: { gl: [19.4, 21], label: 'Triangle', fy: 5, g: (f: string) => RP([[23, 9], [39.6, 38.4], [6.4, 38.4]], f, 8) },
  house: { gl: [16, 16], label: 'Pentagon', fy: 1.6, g: (f: string) => RP([[23, 8], [39.4, 19.6], [34.2, 38.6], [11.8, 38.6], [6.6, 19.6]], f, 7) },
  cog: { gl: [16, 14.6], label: 'Cog', g: (f: string) => RP(starPts(8, 18.4, 13.4, 23, 24, -Math.PI / 2), f, 4) },
  hexagon: { gl: [15.6, 14], label: 'Hexagon', g: (f: string) => RP(ngon(6, 16.6, 23, 24, 0), f, 7) },
};
function cubbyShape(p: Pose, shape: CubbyShape): string {
  const sh = CUBBY_SHAPE_DEFS[shape], g = sh.g ?? ((f: string) => ell(23, 24, 17, 17, f)), pa = p === 'paused', ap = p === 'approval', fy = sh.fy || 0;
  const body = mix(ACCENT, TEXT, .08), rim = mix(ACCENT, BG, .42), feet = mix(ACCENT, BG, .3), dark = mix(BG, MUTED, .06);
  let s = ell(23, 48.4, 14, 2, alpha('#000', 28));
  s += `<g transform="rotate(${ap ? 5 : 0} 23 44)"><g class="cubbyHover"><g transform="translate(0 ${pa ? 1.6 : 0}) scale(1 ${pa ? .94 : 1})" style="transform-origin:23px 44px">`;
  s += ell(17, 45.2, 3.2, 2, feet) + ell(29, 45.2, 3.2, 2, feet);
  s += `<g transform="translate(0 1.8)">${g(rim)}</g>` + g(body);
  const [gx, gy] = sh.gl || [15, 13];
  s += `<g transform="rotate(-28 ${gx} ${gy})">${ell(gx, gy, 4, 1.6, alpha('#fff', 34))}</g>` + ell(gx + 5, gy - 1.6, .8, .8, alpha('#fff', 45));
  const ey = 22.6 + fy;
  s += cuteEye(18.4, ey, 3.1, 3.6, dark, p, ap ? .8 : 0) + cuteEye(27.6, ey, 3.1, 3.6, dark, p, ap ? .8 : 0);
  s += ell(13.6, ey + 5.4, 2.2, 1.2, alpha(DANGER, 40)) + ell(32.4, ey + 5.4, 2.2, 1.2, alpha(DANGER, 40));
  s += pa ? path(`M21.2 ${ey + 7} Q 23 ${ey + 5.9} 24.8 ${ey + 7}`, null, dark, 1.1) : path(`M20.8 ${ey + 5.4} Q 23 ${ey + 8.2} 25.2 ${ey + 5.4} Q 23 ${ey + 6.3} 20.8 ${ey + 5.4} Z`, dark, dark, .8);
  s += `</g></g></g>`;
  return s;
}

/* ---------------- Cubby v3: a solid jade block built from the Verde logo ----------------
   The logo's cube becomes a chunky, glossy green block with soft rounded edges: a light top, a bright left face and a
   shaded right face. The three logo traces are engraved into it as glowing grooves that run to the eyes and the mouth.
   Same glossy eyes as the rest of the cast, stubby arms and feet. Bobs while working (the grooves light up), leans and
   looks up when it needs you, squishes down when blocked. */
function cubby(p: Pose, o?: { shape?: string }): string {
  if (o && o.shape && o.shape !== 'cube' && isCubbyShape(o.shape)) return cubbyShape(p, o.shape);
  const pa = p === 'paused', ap = p === 'approval';
  const sq = pa ? 1.6 : 0;
  const T = [23, 5.4 + sq * 1.6], UR = [39.6, 14.8 + sq], LR = [39.6, 34], B = [23, 43.4], LL = [6.4, 34], UL = [6.4, 14.8 + sq], C = [23, 24.2 + sq];
  const top = mix(ACCENT, TEXT, .38), left = mix(ACCENT, TEXT, .06), right = mix(ACCENT, BG, .32);
  const edge = mix(ACCENT, BG, .55), groove = mix(ACCENT, BG, .5), glowc = mix(ACCENT, TEXT, .62), dark = mix(BG, MUTED, .06);
  const face = (pts: number[][], f: string): string => `<polygon points="${pts.map((q) => q.join(',')).join(' ')}" style="fill:${f};stroke:${f};stroke-width:3.2;stroke-linejoin:round"/>`;
  let s = ell(23, 48.4, 15, 2, alpha('#000', 28));
  s += `<g transform="rotate(${ap ? 5 : 0} 23 44)"><g class="cubbyHover">`;
  // feet + arms (behind the block)
  s += ell(16.6, 45.6, 3.2, 2, mix(right, BG, .15), edge) + ell(29.4, 45.6, 3.2, 2, mix(right, BG, .15), edge);
  s += ell(4.4, 30.6, 2.4, 3.4, left, edge);
  s += ap ? `<g class="cubbyWave" style="transform-origin:40px 26px">${ell(43.2, 20.4, 2.4, 3.4, right, edge)}</g>` : ell(41.6, 30.6, 2.4, 3.4, right, edge);
  // the block: dark rim, then the three faces with rounded edges
  s += `<polygon points="${[T, UR, LR, B, LL, UL].map((q) => q.join(',')).join(' ')}" style="fill:${edge};stroke:${edge};stroke-width:5;stroke-linejoin:round"/>`;
  s += face([T, UR, C, UL], top) + face([UL, C, B, LL], left) + face([UR, LR, B, C], right);
  // bevels and gloss
  s += path(`M${UL[0] + 1} ${UL[1] + .4} L ${C[0]} ${C[1] - .4} L ${UR[0] - 1} ${UR[1] + .4}`, null, alpha('#fff', 34), 1);
  s += path(`M${C[0]} ${C[1] + .6} L ${B[0]} ${B[1] - 1.4}`, null, alpha('#fff', 18), .8);
  s += `<g transform="rotate(-30 16 10.6)">${ell(16, 10.6 + sq, 4.6, 1.5, alpha('#fff', 34))}</g>` + ell(23.6, 8.4 + sq, 1, .6, alpha('#fff', 45));
  s += path(`M8.6 18.4 L 8.6 28`, null, alpha('#fff', 22), 1.4);
  // engraved logo traces running to the eyes and the mouth
  const eL = [16.4, 24 + sq], eR = [29.6, 24 + sq], m = [23, 37.4];
  const dL = [UL[0] + 4.6, UL[1] + 2.66], dR = [UR[0] - 4.6, UR[1] + 2.66];
  const tr = `M${UL[0] + 1.2} ${UL[1] + .7} L ${dL[0]} ${dL[1]} M${UR[0] - 1.2} ${UR[1] + .7} L ${dR[0]} ${dR[1]} M${B[0]} ${B[1] - 1.6} L ${m[0]} ${m[1] + 1.2}`;
  s += path(tr, null, groove, 2) + path(tr, null, alpha(glowc, pa ? 20 : 55), .8);
  if (!pa) s += `<path class="cubbyFlow" d="${tr}" style="fill:none;stroke:${TEXT};stroke-width:.9;stroke-linecap:round;stroke-dasharray:1.2 2.8;opacity:0"/>`;
  for (const [x, y] of [dL, dR, m]) s += ell(x, y, 1.5, 1.5, groove) + ell(x, y, .8, .8, pa ? alpha(glowc, 30) : glowc);
  // face: glossy eyes in soft sockets, blush, smile
  for (const [x, y] of [eL, eR]) s += ell(x, y + .3, 4.2, 4.7, alpha(edge, 45));
  s += cuteEye(eL[0], eL[1], 3.4, 3.9, dark, p, ap ? .8 : 0) + cuteEye(eR[0], eR[1], 3.4, 3.9, dark, p, ap ? .8 : 0);
  s += ell(11.6, 29.6 + sq * .5, 2.4, 1.3, alpha(DANGER, 42)) + ell(34.4, 29.6 + sq * .5, 2.4, 1.3, alpha(DANGER, 42));
  s += pa ? path(`M21 ${31.6 + sq * .4} Q 23 ${30.4 + sq * .4} 25 ${31.6 + sq * .4}`, null, dark, 1.1)
          : path('M20.4 29.8 Q 23 33.2 25.6 29.8 Q 23 30.8 20.4 29.8 Z', dark, dark, .8);
  s += `</g></g>`;
  return s;
}

/* ---------------- Moss v2: a gentle mossy giant (inspired by classic 50s robot giants, not a copy) ----------------
   Bullet-dome head with a brow ridge and a jutting jaw, round headlamp eyes with a warm glow (pulses while working),
   ear bolts, big shoulder caps with rivets, heavy forearms and fists, a moss blanket with drips, a sprout,
   a daisy and a little mushroom growing on it. */
function moss(p: Pose): string {
  const tone = mix(ACCENT, WARNING, .3), body = mix(MUTED, tone, .16), outline = mix(BORDER, tone, .22), panel = mix(BG, MUTED, .55);
  const deep = mix(ACCENT, BG, .28), mid = mix(ACCENT, panel, .12), lit = mix(mix(ACCENT, TEXT, .28), ACCENT, .42);
  const seam = mix(body, BG, .45), hi = alpha('#fff', 9), rivet = mix(body, TEXT, .22), metalDk = mix(body, BG, .22);
  const pa = p === 'paused', ap = p === 'approval', d = pa ? 1.2 : 0, gaze = ap ? 1.1 : 0, tilt = ap ? 4 : pa ? -3 : 0;
  const glow = mix(WARNING, TEXT, .35), core = mix(WARNING, TEXT, .72);
  let s = ell(23, 48.4, 22, 2.2, alpha('#000', 24));
  // torso: broad barrel chest, slightly narrower at the hips
  s += path('M4 28 Q 4 22.6 10 22.2 L 36 22.2 Q 42 22.6 42 28 L 40 43 Q 39.4 47 35 47 L 11 47 Q 6.6 47 6 43 Z', body, outline);
  s += path('M9 25 Q 23 23.6 37 25', null, hi, 1.4);
  s += path('M11 38 Q 23 39.6 35 38', null, seam, .8) + ell(23, 32, 3.2, 3.2, metalDk, outline) + ell(23, 32, 1.5, 1.5, alpha(WARNING, 55));
  for (const x of [14, 32]) s += ell(x, 40.8, 1, 1, rivet);
  // chest moss patches + a drip
  s += puffs([[33.4, 42.4, 1.9], [35.8, 41.4, 1.5]], deep, mix(deep, BG, .3));
  // arms: shoulder caps, heavy forearms, fists
  for (const [sx, dir] of [[3.6, -1], [42.4, 1]]) {
    s += box(sx - 4.2, 28, 8.4, 13, 3.6, metalDk, outline);
    s += path(`M${sx - 3.4} 34.5 L ${sx + 3.4} 34.5`, null, seam, .8);
    s += ell(sx, 43.2, 5, 4.2, body, outline) + path(`M${sx - 1.4} 41.8 L ${sx - 1.4} 45.2 M${sx + 1.4} 41.8 L ${sx + 1.4} 45.2`, null, seam, .7);
    s += ell(sx + dir * .4, 26.2, 6.2, 5, body, outline) + path(`M${sx - 4} 24.2 Q ${sx} 22 ${sx + 4} 24.2`, null, hi, 1.2);
    for (const a of [-2.8, 0, 2.8]) s += ell(sx + a, 29.6, .7, .7, rivet);
  }
  // moss blanket over the shoulders with drips
  s += puffs([[3, 22.6, 3.4], [7.6, 22.4, 3.2], [12.4, 23, 3.4], [33.6, 23, 3.4], [38.4, 22.4, 3.2], [43, 22.6, 3.4], [17, 24, 2.6], [29, 24, 2.6]], mid, mix(mid, BG, .35));
  s += ell(6, 21.4, 2.2, 1.3, lit) + ell(39.6, 21.4, 2.4, 1.3, lit) + ell(12.6, 22.6, 1.6, 1, deep) + ell(34, 23.2, 1.8, 1.1, deep);
  for (const [x, y, l] of [[1.4, 25, 3.4], [9.6, 25.4, 4.6], [14.6, 26, 2.6], [36.6, 25.4, 3], [44.2, 25, 4.2], [30.4, 26, 3.4]])
    s += path(`M${x - 1} ${y} L ${x - .6} ${y + l - 1} Q ${x} ${y + l + .6} ${x + .6} ${y + l - 1} L ${x + 1} ${y} Z`, mid);
  // sprout on the left shoulder, daisy on the right
  s += path('M6.6 20 Q 6.2 16.6 7 14.6', null, deep, 1.1) + path('M7 15.6 C 4.6 15.8, 2.6 14.4, 2.4 12.4 C 4.8 12, 6.6 13.4, 7 15.6 Z', lit) + path('M7 15.2 C 8.6 14.2, 10.6 13.6, 11.6 14.6 C 10.4 16.4, 8.4 16.4, 7 15.2 Z', mid);
  for (let i = 0; i < 6; i++) { const a = i * Math.PI / 3; s += ell(+(39.4 + Math.cos(a) * 1.7).toFixed(2), +(18.6 + Math.sin(a) * 1.7).toFixed(2), 1.1, 1.1, mix(TEXT, WARNING, .1)); }
  s += ell(39.4, 18.6, 1.1, 1.1, WARNING) + path('M39.4 20.2 L 39.6 21.6', null, deep, .8);
  // head: bullet dome + jutting jaw, tilts a little when it needs you
  s += `<g transform="rotate(${tilt} 23 22)"><g transform="translate(0 ${d})">`;
  s += box(19, 19, 8, 5, 2, metalDk);
  s += ell(12.6, 12.6, 2.3, 2.6, metalDk, outline) + ell(33.4, 12.6, 2.3, 2.6, metalDk, outline) + ell(12.4, 12.6, .8, .8, rivet) + ell(33.6, 12.6, .8, .8, rivet);
  s += path('M13.6 11.6 C 13.6 -2.2, 32.4 -2.2, 32.4 11.6 L 33.4 18.4 Q 33.6 22.6, 29.6 22.8 L 16.4 22.8 Q 12.4 22.6 12.6 18.4 Z', body, outline);
  s += path('M27 2.4 Q 29.6 4 30.6 7', null, hi, 1.6);
  // moss tuft on the left of the dome with drips, mushroom on the right
  s += puffs([[15.4, 4.6, 2.4], [18.4, 2.2, 2.8], [22.2, 1.2, 2.6], [25.4, 1.6, 1.8]], mid, mix(mid, BG, .35));
  s += ell(17.6, 1.4, 1.6, .9, lit) + ell(22, .2, 1.4, .8, lit) + ell(15, 5.4, 1.1, .8, deep);
  s += path('M14.6 6.2 L 14.9 8.6 Q 15.3 9.4 15.7 8.6 L 16 6.2 Z', mid) + path('M19.6 4.4 L 19.8 6 Q 20.2 6.6 20.6 6 L 20.8 4.4 Z', mid);
  s += box(28.3, 1.2, 1.4, 2.8, .6, mix(TEXT, WARNING, .12)) + path('M26.6 1.9 Q 29 -1.9 31.4 1.9 Z', mix(DANGER, WARNING, .35)) + ell(28.2, .5, .45, .45, alpha('#fff', 70)) + ell(29.9, 1, .35, .35, alpha('#fff', 70));
  // brow ridge
  s += box(14.2, 8.4, 17.6, 2.6, 1.3, metalDk) + path('M15.4 8.8 L 30.6 8.8', null, hi, .6);
  // headlamp eyes
  for (const x of [18.6, 27.4]) {
    s += ell(x, 13, 3.4, 3.2, mix(BG, body, .35), outline);
    if (pa) s += path(`M${x - 2.2} 13.4 Q ${x} 14.6 ${x + 2.2} 13.4`, null, mix(BG, WARNING, .45), 1.1);
    else s += `<g class="mossGlow">${ell(x, 13, 4.6, 4.4, alpha(WARNING, 14))}${ell(x + gaze, 13, 2.4, 2.3, glow)}${ell(x + gaze, 13, 1.3, 1.2, core)}</g>` + ell(x - 1 + gaze, 12, .7, .6, alpha('#fff', 75));
  }
  // jaw: seam, grille slots, chin
  s += path('M13.4 17.4 Q 23 18.8 32.6 17.4', null, seam, .8);
  for (const x of [19.4, 22.3, 25.2]) s += box(x, 19.2, 1.4, 2, .6, seam);
  s += `</g></g>`;
  return s;
}

/* ---------------- Pup v3: bichon-poo, from the owner's reference photo ----------------
   Cream-white face and legs, apricot back and plume tail curled over the back, small fluffy high-set ears with
   apricot tips, small dark wide-set eyes with soft tear-stain tint, big black button nose, fluffy mustache. */
function pup(p: Pose): string {
  const cream = mix(TEXT, WARNING, .07), apricot = mix(mix(WARNING, TEXT, .52), MUTED, .12), earc = mix(cream, apricot, .78);
  const outline = mix(MUTED, WARNING, .18), dark = mix(BG, MUTED, .06), d = p === 'paused' ? 1 : 0;
  let s = ell(23, 47.6, 14, 2, alpha('#000', 24));
  // plume tail curled up over the back (behind everything), wags
  s += `<g class="wag" style="transform-origin:33px 40px">${puffs([[35, 39, 3.8], [39.6, 36, 4.2], [42.6, 31.4, 4], [42.4, 26.2, 3.5], [39.8, 23.2, 2.8]], apricot, outline)}${ell(43, 30, 1.5, 3.4, alpha('#fff', 24))}</g>`;
  // body: apricot back with a cream chest and legs
  s += puffs([[23, 40.5, 9], [13.5, 39.5, 4], [16.5, 35.5, 4], [23, 34.5, 4.5], [29.5, 35.5, 4], [32.5, 39.5, 4], [15, 43.6, 3.6], [31, 43.6, 3.6], [23, 44.5, 4]], apricot, outline);
  s += ell(23, 41.5, 7.5, 6.8, cream) + ell(17.5, 45.2, 4, 3, cream) + ell(28.5, 45.2, 4, 3, cream);
  s += ell(17.5, 47.2, 3.4, 1.8, mix(cream, MUTED, .25)) + ell(28.5, 47.2, 3.4, 1.8, mix(cream, MUTED, .25));
  s += box(15, 36.4, 16, 2.6, 1.3, ACCENT) + ell(23, 40.2, 1.8, 1.8, WARNING, mix(BG, WARNING, .5));
  // small, high-set fluffy ears with apricot tips (under the head)
  const earL = [[9.6, 11.5 + d, 4.4], [6.6, 15.5 + d, 4.2], [7.4, 20.2 + d, 3.4]];
  s += puffs(earL.concat(earL.map(([x, y, r]) => [46 - x, y, r])), earc, outline);
  s += ell(6, 15.8 + d, 2, 2.6, alpha(apricot, 70)) + ell(40, 15.8 + d, 2, 2.6, alpha(apricot, 70));
  // rounder head, softer scallops
  s += puffs([[23, 20, 12.6], [16, 10.6, 5.2], [23, 8.6, 5.6], [30, 10.6, 5.2], [12.2, 17, 5], [33.8, 17, 5], [13.6, 25, 5], [32.4, 25, 5], [17.2, 29.2, 5], [28.8, 29.2, 5], [23, 30, 6]], cream, outline);
  s += ell(18.5, 8.6, 2.6, 1.3, alpha('#fff', 35)) + ell(25.5, 6.8, 2.2, 1.1, alpha('#fff', 30));
  // soft apricot tear-stain tint around the eyes, and a light apricot mustache under the nose
  s += ell(16.4, 21.4, 3.8, 3.4, alpha(apricot, 38)) + ell(29.6, 21.4, 3.8, 3.4, alpha(apricot, 38));
  s += ell(20.2, 29.2, 3.6, 2.6, alpha(apricot, 30)) + ell(25.8, 29.2, 3.6, 2.6, alpha(apricot, 30));
  s += cuteEye(16.4, 20.6, 2.6, 2.9, dark, p, .8) + cuteEye(29.6, 20.6, 2.6, 2.9, dark, p, .8);
  s += ell(11.8, 25.6, 2.2, 1.3, alpha(DANGER, 30)) + ell(34.2, 25.6, 2.2, 1.3, alpha(DANGER, 30));
  s += ell(23, 26.2, 3.3, 2.6, dark) + ell(22, 25.4, 1, .6, alpha(TEXT, 75));
  s += path('M21.2 29.6 Q 23 31 24.8 29.6', null, mix(dark, apricot, .35), .9);
  return s;
}

/* ---------------- Cap v2: storybook toadstool ----------------
   Glossy domed cap with raised spots and a sheen, gills underneath, a frilly skirt, a soft bell-shaped stem with the
   face on it, stubby arms, a mossy base with a baby mushroom and a grass blade. Bounces while working; the cap sags
   when blocked and tilts when it needs you. */
function cap(p: Pose): string {
  const red = mix(mix(DANGER, WARNING, .28), MUTED, .12), redDk = mix(red, BG, .3), redHi = mix(red, TEXT, .35);
  const spot = mix(TEXT, WARNING, .08), spotSh = alpha(mix(BG, DANGER, .5), 35), stem = mix(TEXT, WARNING, .14), stemSh = mix(stem, MUTED, .3);
  const gill = mix(stem, WARNING, .2), outline = mix(BORDER, DANGER, .3), dark = mix(BG, MUTED, .08);
  const mid = mix(ACCENT, mix(BG, MUTED, .55), .12), lit = mix(mix(ACCENT, TEXT, .28), ACCENT, .42);
  const pa = p === 'paused', ap = p === 'approval', d = pa ? 2 : 0, tilt = ap ? 6 : pa ? -2 : 0;
  let s = ell(23, 48.4, 19, 2, alpha('#000', 24));
  // mossy base, grass blade, baby mushroom
  s += path('M3.4 46 Q 2.6 39.4 5.2 36.4 Q 4.6 40.6 6 46 Z', lit) + path('M5.6 46 Q 6.4 41.4 9.2 39.6 Q 7.6 43 8 46 Z', mid);
  s += box(39.2, 41, 2.6, 5, 1.2, stem, outline) + path('M36.6 41.6 C 36.6 37.4, 44.4 37.4, 44.4 41.6 Z', red, outline) + ell(39.2, 39.6, .8, .6, spot) + ell(41.8, 40.4, .6, .5, spot);
  s += puffs([[8, 46, 2.6], [12.6, 46.6, 2.8], [18, 47, 2.4], [28, 47, 2.4], [33.6, 46.6, 2.8], [38.4, 46.4, 2.2]], mid, mix(mid, BG, .35));
  s += ell(12, 45.2, 1.6, .9, lit) + ell(33.4, 45.2, 1.6, .9, lit);
  s += `<g class="capBob">`;
  // stem body with face
  s += path('M14 25 C 11.4 33, 11 41, 14.6 45.6 Q 16 46.8 18.4 46.8 L 27.6 46.8 Q 30 46.8 31.4 45.6 C 35 41, 34.6 33, 32 25 Z', stem, outline);
  s += path('M29.6 28 C 31.6 34, 31.8 40, 29.4 45', null, alpha(stemSh, 70), 2.2);
  s += path('M12.4 36 Q 8.6 37 9 40.4 Q 11.6 41 12.6 39', stem, outline) + path('M33.6 36 Q 37.4 37 37 40.4 Q 34.4 41 33.4 39', stem, outline);
  s += cuteEye(18.6, 34.6, 2.8, 3.3, dark, p) + cuteEye(27.4, 34.6, 2.8, 3.3, dark, p);
  s += ell(15, 39, 2.2, 1.3, alpha(DANGER, 40)) + ell(31, 39, 2.2, 1.3, alpha(DANGER, 40));
  s += pa ? path('M21.2 41.2 Q 23 40 24.8 41.2', null, dark, 1.1) : path('M20.8 39.6 Q 23 42 25.2 39.6', null, dark, 1.2);
  // cap (gills, skirt, dome, spots, sheen) tilts and sags
  s += `<g transform="translate(0 ${d}) rotate(${tilt} 23 22)">`;
  s += path('M13.2 26 Q 15 30.4 17 28.4 Q 19 31 21 28.6 Q 23 31.2 25 28.6 Q 27 31 29 28.4 Q 31 30.4 32.8 26 Z', mix(stem, TEXT, .2), outline);
  s += ell(23, 24.6, 18.4, 3.2, gill, outline);
  for (let x = 8; x <= 38; x += 3) s += path(`M${x} 23.8 L ${23 + (x - 23) * .55} 26.2`, null, alpha(mix(gill, BG, .4), 70), .6);
  s += path('M2.6 23.6 C 1.6 9.6, 12 2.6, 23 2.6 C 34 2.6, 44.4 9.6, 43.4 23.6 Q 43 25.2, 40.4 24.4 Q 23 21.2, 5.6 24.4 Q 3 25.2, 2.6 23.6 Z', red, outline);
  s += path('M5 22.6 Q 23 19.4 41 22.6', null, alpha(redDk, 80), 2);
  s += path('M8.6 12.4 Q 12.6 6.6 19.4 5.4', null, alpha(redHi, 75), 2.2) + ell(11, 9.4, 1, .8, alpha('#fff', 55));
  for (const [x, y, rx, ry] of [[15.2, 9.6, 3.2, 2.4], [26.6, 6.6, 2.6, 1.9], [34.8, 12.4, 3.4, 2.6], [8.4, 17.4, 2.2, 1.9], [22, 15.2, 2.4, 2], [38.8, 19.6, 1.6, 1.3], [29, 19.4, 1.5, 1.2], [14.6, 20.6, 1.4, 1.1]])
    s += ell(x + .3, y + .5, rx, ry, spotSh) + ell(x, y, rx, ry, spot) + ell(x - rx * .3, y - ry * .35, rx * .35, ry * .3, alpha('#fff', 60));
  s += `</g></g>`;
  return s;
}

/* ---------------- Bloom v2: potted daisy ----------------
   Two layers of long white petals with soft pink tips, a domed golden center with floret texture and the face,
   a curved stem with leaf arms (one waves when it needs you), and a little clay pot with moss on the rim.
   Petals turn slowly while working and droop when blocked. */
function bloom(p: Pose): string {
  const petal = mix(TEXT, WARNING, .04), petalB = mix(petal, MUTED, .22), tip = alpha(mix(DANGER, TEXT, .55), 28), pOut = alpha(mix(BORDER, MUTED, .4), 70);
  const gold = mix(WARNING, TEXT, .12), goldDk = mix(WARNING, DANGER, .25), dark = mix(BG, MUTED, .08);
  const deep = mix(ACCENT, BG, .28), mid = mix(ACCENT, mix(BG, MUTED, .55), .12), lit = mix(mix(ACCENT, TEXT, .28), ACCENT, .42), stemc = mix(ACCENT, BG, .22);
  const clay = mix(mix(DANGER, WARNING, .55), MUTED, .3), clayDk = mix(clay, BG, .3), outline = mix(BORDER, WARNING, .3);
  const pa = p === 'paused', ap = p === 'approval', cx = 23, cy = 16 + (pa ? 1.5 : 0), tilt = ap ? 8 : pa ? -6 : 0;
  let s = ell(23, 48.4, 13, 2, alpha('#000', 24));
  // stem + leaf arms
  s += path(`M23 ${cy + 8} Q 21 32 23 41`, null, stemc, 2.2);
  s += path('M22.2 34 C 17 30.4, 11.6 31.4, 9.4 34.2 C 13 37, 18.6 37, 22.2 34 Z', lit, mix(lit, BG, .35)) + path('M21.6 34 Q 16 33.4 11 34.2', null, alpha(deep, 70), .7);
  s += ap ? path('M23.6 31.6 C 26.4 26, 32.4 23.4, 36 24.8 C 35 29, 29.6 32.4, 23.6 31.6 Z', mid, mix(mid, BG, .35))
          : path('M23.6 32 C 28.6 28.4, 34 29.6, 36.2 32.4 C 32.6 35.2, 27 35, 23.6 32 Z', mid, mix(mid, BG, .35));
  // clay pot with moss on the rim
  s += path('M13.4 42.4 L 32.6 42.4 L 30.6 48 Q 30.2 48.8 29.2 48.8 L 16.8 48.8 Q 15.8 48.8 15.4 48 Z', clay, outline);
  s += path('M17 44.6 L 29 44.6', null, alpha(clayDk, 60), .8);
  s += box(12, 39.6, 22, 4, 1.6, mix(clay, TEXT, .12), outline);
  s += puffs([[14.6, 39.6, 1.8], [18, 39, 2], [21.8, 39.4, 1.6], [26, 39, 2], [29.6, 39.4, 1.8], [32, 40, 1.3]], mid, mix(mid, BG, .35)) + ell(18, 38.4, 1.1, .6, lit) + ell(26, 38.4, 1.1, .6, lit);
  s += path('M15.6 41.2 L 15.8 42.8 Q 16.1 43.4 16.4 42.8 L 16.6 41.2 Z', mid) + path('M28 41 L 28.2 43.2 Q 28.5 43.8 28.8 43.2 L 29 41 Z', mid);
  // flower head
  s += `<g transform="rotate(${tilt} ${cx} ${cy + 8})"><g class="bloomPetals" style="transform-origin:${cx}px ${cy}px">`;
  const N = 13, L = pa ? 7.6 : 8.6;
  for (const [off, col, len] of [[Math.PI / N, petalB, L - .6], [0, petal, L]] as Array<[number, string, number]>) {
    for (let i = 0; i < N; i++) {
      const a = off + (2 * Math.PI / N) * i, droop = pa ? Math.max(0, Math.sin(a)) * 2.4 : 0;
      const px = +(cx + Math.cos(a) * (len + 2.6)).toFixed(2), py = +(cy + Math.sin(a) * (len + 2.6) + droop).toFixed(2), deg = +((a * 180 / Math.PI) + 90).toFixed(1);
      s += `<g transform="rotate(${deg} ${px} ${py})">${ell(px, py, 2.5, len * .72, col, pOut)}${ell(px, py - len * .5, 1.5, 1.4, tip)}</g>`;
    }
  }
  s += `</g>`;
  s += ell(cx, cy + 1.2, 9.4, 9, alpha('#000', 18)) + ell(cx, cy, 9.4, 9, goldDk, outline) + ell(cx, cy - .4, 8.4, 8, gold);
  for (let i = 0; i < 16; i++) { const a = (2 * Math.PI / 16) * i; s += ell(+(cx + Math.cos(a) * 7.2).toFixed(2), +(cy + Math.sin(a) * 6.8).toFixed(2), .55, .55, alpha(goldDk, 55)); }
  s += ell(cx - 3.6, cy - 4.4, 2.4, 1.2, alpha('#fff', 45));
  s += cuteEye(cx - 3.4, cy - .4, 2.2, 2.6, dark, p) + cuteEye(cx + 3.4, cy - .4, 2.2, 2.6, dark, p);
  s += ell(cx - 6, cy + 2.8, 1.7, 1, alpha(DANGER, 45)) + ell(cx + 6, cy + 2.8, 1.7, 1, alpha(DANGER, 45));
  s += pa ? path(`M${cx - 1.6} ${cy + 4.4} Q ${cx} ${cy + 3.4} ${cx + 1.6} ${cy + 4.4}`, null, dark, 1) : path(`M${cx - 1.8} ${cy + 3.2} Q ${cx} ${cy + 5.2} ${cx + 1.8} ${cy + 3.2}`, null, dark, 1.1);
  s += `</g>`;
  return s;
}

/* ---------------- Bolt v3: WALL-E inspired (not a copy), friendlier face, tool hands ----------------
   Round binocular eyes with big glossy lenses and little brow plates, a boxy rust-yellow body, tank treads,
   a wrench in the left hand and a screwdriver in the right. Tools wiggle while working. */
function bolt(p: Pose): string {
  const body = mix(mix(WARNING, DANGER, .12), MUTED, .38), bodyDark = mix(body, BG, .3), outline = mix(BORDER, WARNING, .2);
  const metal = mix(MUTED, TEXT, .32), steel = mix(MUTED, TEXT, .5), dark = mix(MUTED, BG, .35), lens = mix(BG, MUTED, .05);
  const ap = p === 'approval', pa = p === 'paused', dy = pa ? 2.5 : 0;
  let s = ell(23, 48.3, 19, 2, alpha('#000', 24));
  for (const x0 of [3, 25]) {
    s += box(x0, 38, 18, 9.5, 4.75, dark, outline) + box(x0 + 2, 39.3, 14, 1.4, .7, alpha(TEXT, 10));
    for (const k of [0, 1, 2]) s += ell(x0 + 4.5 + k * 4.5, 43.2, 2.1, 2.1, metal) + ell(x0 + 4.5 + k * 4.5, 43.2, .8, .8, dark);
  }
  // left arm + wrench (open-end head pointing up)
  s += box(3.5, 29, 6, 3.6, 1.8, metal, outline) + ell(4, 30.8, 2.4, 2.4, dark);
  s += `<g class="toolL" style="transform-origin:4px 31px">` +
    box(2.6, 19, 2.8, 12.5, 1.4, steel, outline) + box(3.2, 21, 1.6, 8, .8, alpha(BG, 18)) +
    ell(4, 17.6, 3.6, 2.8, steel, outline) + box(.3, 12.4, 2.6, 5.6, 1.3, steel, outline) + box(5.1, 12.4, 2.6, 5.6, 1.3, steel, outline) +
    ell(4, 17.6, 1.6, 1.2, steel) + `</g>`;
  // right arm + screwdriver (accent handle with grip lines)
  s += box(36.5, 29, 6, 3.6, 1.8, metal, outline) + ell(42, 30.8, 2.4, 2.4, dark);
  s += `<g class="toolR" style="transform-origin:42px 31px">` +
    box(40.3, 21.5, 3.4, 9, 1.7, ACCENT, mix(BG, ACCENT, .4)) + box(41, 23, .7, 6, .35, alpha(BG, 30)) + box(42.3, 23, .7, 6, .35, alpha(BG, 30)) +
    box(41.45, 14, 1.1, 8, .5, steel) + box(41, 12.8, 2, 1.8, .5, steel) + `</g>`;
  // body
  s += box(8, 25.5, 30, 15, 3, SHADOW) + box(8, 23.5, 30, 15, 3, body, outline) + box(9.5, 24.6, 27, 1.6, .8, alpha(TEXT, 22));
  s += box(11, 27, 12, 9, 1.6, bodyDark) + box(12.5, 28.5, 9, 2.6, 1, mix(BG, ACCENT, .12));
  s += box(13, 29.1, ap ? 3 : 6.5, 1.4, .7, ap ? WARNING : ACCENT);
  s += box(12.5, 32.6, 2.4, 2.4, 1.2, WARNING) + box(16, 32.6, 2.4, 2.4, 1.2, mix(DANGER, BG, .2)) + box(19.5, 32.6, 2.4, 2.4, 1.2, metal);
  s += ell(31, 29.5, 2.6, 2.6, mix(DANGER, BG, .15), bodyDark) + box(26.5, 33.5, 9, 1.2, .6, bodyDark) + box(26.5, 35.4, 9, 1.2, .6, bodyDark);
  // neck
  s += box(21.5, 15.5 + dy, 3, 9 - dy, 1.5, metal, outline) + ell(23, 23.6, 3.4, 1.4, dark);
  // eyes: round housings, big glossy lenses, brow plates; gentle outward tilt (more when it needs you)
  const tilt = ap ? 9 : 4;
  const eyeAt = (cx: number, rot: number, side: number): string => {
    const cy = 11 + dy;
    let e = box(cx - 7, cy - 6.4, 14, 13, 6.5, metal, outline) + box(cx - 5.6, cy - 5.4, 11.2, 1.4, .7, alpha(TEXT, 30));
    e += ell(cx, cy + .6, 5.2, 5, mix(metal, BG, .35));
    if (pa) {
      e += ell(cx, cy + .6, 4.5, 4.3, lens) + box(cx - 5.4, cy - 4.8, 10.8, 5.8, 2.6, metal) + path(`M${cx - 4} ${cy + 1.6} Q ${cx} ${cy + 3.4} ${cx + 4} ${cy + 1.6}`, null, steel, 1.1);
    } else {
      const g = ap ? .9 : 0;
      e += ell(cx, cy + .6, 4.5, 4.3, lens) + ell(cx + g, cy + .9, 2.4, 2.3, alpha(ACCENT, 28)) + ell(cx + g, cy + 1, 1.5, 1.4, lens);
      e += ell(cx - 1.6 + g, cy - 1.1, 1.7, 1.5, TEXT) + ell(cx + 1.9 + g, cy + 2.6, .7, .6, alpha(TEXT, 80));
    }
    // brow plate: inner end slightly lower = curious/earnest look
    const bi = side < 0 ? 1 : -1;
    e += path(`M${cx - 4.6} ${cy - 5.3 + (bi > 0 ? 0 : 1)} L ${cx + 4.6} ${cy - 5.3 + (bi > 0 ? 1 : 0)}`, null, mix(metal, BG, .5), 2);
    return `<g transform="rotate(${rot} ${cx} ${cy})">${e}</g>`;
  };
  s += box(19.5, 10 + dy, 7, 3, 1.5, dark);
  s += eyeAt(14.2, -tilt, -1) + eyeAt(31.8, tilt, 1);
  return s;
}

/* ---------------- Leo v3: majestic lion cub ----------------
   Upright, proud sitting pose: straight front legs and big paws, haunches, a long tail curling up behind. A big
   flowing mane in two swirling layers that sweeps down over the chest, a soft golden glow behind it (pulses while
   working), small round ears, a golden face with a cream muzzle, broad nose and confident little brows.
   Lifts its chin when it needs you; lowers its head and flattens its ears when blocked. */
function leo(p: Pose): string {
  const pa = p === 'paused', ap = p === 'approval';
  const fur = mix(WARNING, TEXT, .38), furDk = mix(fur, mix(WARNING, DANGER, .45), .42), cream = mix(TEXT, WARNING, .1);
  const mane = mix(mix(WARNING, DANGER, .45), BG, .22), maneMid = mix(mix(WARNING, DANGER, .3), BG, .04);
  const outline = mix(mane, BG, .45), dark = mix(BG, MUTED, .06), nose = mix(mix(DANGER, WARNING, .2), BG, .38), pink = alpha(mix(DANGER, TEXT, .45), 65);
  const E = (a: number, k: number, cx: number, cy: number, rx: number, ry: number): [number, number] => [+(cx + Math.cos(a) * rx * k).toFixed(2), +(cy + Math.sin(a) * ry * k).toFixed(2)];
  const locks = (n: number, cx: number, cy: number, rx: number, ry: number, swirl: number, w: number, f: string, k0: number, st: string | null = outline): string => {
    let o = '';
    for (let i = 0; i < n; i++) {
      const a = -Math.PI / 2 + (Math.PI * 2 / n) * i;
      const b1 = E(a - w, k0, cx, cy, rx, ry), b2 = E(a + w, k0, cx, cy, rx, ry), tip = E(a + swirl, 1, cx, cy, rx, ry);
      const c1 = E(a - w * .5 + swirl * .2, .98, cx, cy, rx, ry), c2 = E(a + w * 1.1, .84, cx, cy, rx, ry);
      o += path(`M${b1[0]} ${b1[1]} Q ${c1[0]} ${c1[1]} ${tip[0]} ${tip[1]} Q ${c2[0]} ${c2[1]} ${b2[0]} ${b2[1]} Z`, f, st, .7);
    }
    return o;
  };
  let s = ell(23, 48.4, 17, 2, alpha('#000', 28));
  // tail curling up behind
  s += `<g class="wag" style="transform-origin:33px 43px">${path('M32 44 C 39 46, 43.6 41, 41.6 35.4 C 40.6 32.6, 42 30.4, 44 30.6', null, outline, 3)}` +
    `${path('M32 44 C 39 46, 43.6 41, 41.6 35.4 C 40.6 32.6, 42 30.4, 44 30.6', null, fur, 1.8)}` +
    `${locks(7, 44.4, 30.2, 2.6, 2.6, .5, .45, mane, .2)}${ell(44.4, 30.2, 1.5, 1.5, mane)}</g>`;
  // haunches, torso, chest, front legs, paws
  s += ell(12.6, 42.4, 5.8, 5, fur, outline) + ell(33.4, 42.4, 5.8, 5, fur, outline);
  s += ell(11, 46.2, 3, 1.6, fur, outline) + ell(35, 46.2, 3, 1.6, fur, outline);
  s += path('M14.4 28 C 13 34, 13.2 41, 15.4 46.4 L 30.6 46.4 C 32.8 41, 33 34, 31.6 28 Z', fur, outline);
  s += path('M18.6 30 C 19 33.4, 20.4 35.6, 23 36.2 C 25.6 35.6, 27 33.4, 27.4 30 Z', cream);
  s += path('M29.6 31 C 30.8 35, 30.8 40, 29.6 44.6', null, alpha(furDk, 65), 1.6);
  s += box(16.4, 35.6, 5, 10.8, 2.5, fur, outline) + box(24.6, 35.6, 5, 10.8, 2.5, fur, outline);
  s += path('M17.6 37 L 17.6 44', null, alpha('#fff', 18), 1) + path('M28.4 37 L 28.4 44', null, alpha(furDk, 50), 1);
  s += ell(18.9, 46.2, 3.5, 2.1, cream, outline) + ell(27.1, 46.2, 3.5, 2.1, cream, outline);
  s += path('M17.8 45.2 L 17.8 47.2 M20 45.2 L 20 47.2 M26 45.2 L 26 47.2 M28.2 45.2 L 28.2 47.2', null, alpha(outline, 70), .5);
  // head + mane
  const lift = ap ? -1 : pa ? 1.6 : 0, tilt = ap ? -5 : pa ? 4 : 0;
  s += `<g transform="translate(0 ${lift}) rotate(${tilt} 23 28)">`;
  s += ell(23, 21.4, 12.6, 13.6, mane);
  s += locks(18, 23, 21.6, 14.6, 15.8, .22, .3, mane, .6);
  s += locks(15, 23, 21, 12, 13, -.2, .34, maneMid, .55, null);
  s += locks(14, 23, 20.6, 10.4, 11.2, .18, .3, mix(maneMid, WARNING, .28), .6, null);
  for (let i = 0; i < 15; i++) { const a = -Math.PI / 2 + (Math.PI * 2 / 15) * i + .1, q = E(a, .78, 23, 21, 12, 13), r = E(a - .14, .98, 23, 21, 12, 13); s += path(`M${q[0]} ${q[1]} L ${r[0]} ${r[1]}`, null, alpha(mane, 60), .6); }
  for (const [x1, y1, x2, y2] of [[14.6, 26, 16.6, 30.6], [31.4, 26, 29.4, 30.6], [19.6, 30.4, 21, 33.6], [26.4, 30.4, 25, 33.6]]) s += path(`M${x1} ${y1} Q ${(x1 + x2) / 2 + (x1 < 23 ? -1 : 1)} ${(y1 + y2) / 2} ${x2} ${y2}`, null, alpha(mane, 80), .7);
  // ears
  for (const [x, dir] of [[16, -1], [30, 1]]) s += `<g transform="rotate(${pa ? dir * 32 : 0} ${x} 14)">${ell(x, 12.2, 2.4, 2.2, fur, outline)}${ell(x, 12.5, 1.3, 1.2, pink)}</g>`;
  // face
  s += path('M23 11.6 C 28.6 11.6, 31.4 15.2, 31.2 19.6 C 31 24.4, 27.4 27.6, 23 27.8 C 18.6 27.6, 15 24.4, 14.8 19.6 C 14.6 15.2, 17.4 11.6, 23 11.6 Z', fur, outline);
  s += path('M21 11.8 Q 23 14.8 25 11.8 Q 24.4 15.6 23 16.4 Q 21.6 15.6 21 11.8 Z', alpha(furDk, 55));
  s += ell(18.4, 14.6, 2, .8, alpha('#fff', 22));
  s += path('M17.4 16.2 L 20.6 16.8', null, furDk, .9) + path('M25.4 16.8 L 28.6 16.2', null, furDk, .9);
  s += cuteEye(19.6, 19.2, 2.3, 2.7, dark, p, ap ? -.5 : 0) + cuteEye(26.4, 19.2, 2.3, 2.7, dark, p, ap ? -.5 : 0);
  s += ell(16.6, 23, 1.9, 1, alpha(DANGER, 34)) + ell(29.4, 23, 1.9, 1, alpha(DANGER, 34));
  s += ell(21.1, 23.8, 2.5, 2, cream) + ell(24.9, 23.8, 2.5, 2, cream) + ell(23, 25.6, 2.3, 1.5, cream);
  for (const [x, y] of [[20.2, 23.6], [21, 24.8], [25.8, 23.6], [25, 24.8]]) s += ell(x, y, .26, .26, alpha(outline, 80));
  s += path('M21 21.4 Q 23 20.6 25 21.4 Q 24.4 23.4 23 23.6 Q 21.6 23.4 21 21.4 Z', nose) + ell(22.4, 21.6, .6, .3, alpha('#fff', 45));
  s += pa ? path('M21.6 25.8 Q 23 25.2 24.4 25.8', null, dark, .8) : path('M23 23.6 L 23 24.6 M21.4 24.8 Q 22.2 25.8 23 24.6 Q 23.8 25.8 24.6 24.8', null, dark, .75);
  s += `</g>`;
  return s;
}


// ---- Registry ---------------------------------------------------------------

const LOOK_ART: Record<CompanionLook, { draw: (p: Pose, o?: { shape?: string }) => string; viewBox: string }> = {
  cubby: { draw: cubby, viewBox: '-1 0 48 51' },
  sprout: { draw: sprout, viewBox: '-1 -3 49 53' },
  moss: { draw: moss, viewBox: '-3 -4 52 54' },
  wren: { draw: wren, viewBox: '-1 -1 50 51' },
  cap: { draw: cap, viewBox: '-2 -1 50 51' },
  bloom: { draw: bloom, viewBox: '-2 -3 50 53' },
  bolt: { draw: bolt, viewBox: '-1 0 48 50' },
  leo: { draw: leo, viewBox: '-1 -1 49 51' },
  pup: { draw: pup, viewBox: '-2 -1 52 51' },
}

export interface LookArt {
  look: CompanionLook
  shape: CubbyShape
  state: CompanionState
  viewBox: string
  /// Inner SVG markup. Built only from numeric geometry and constant color
  /// expressions, never from user text, so it is safe to assign as innerHTML.
  svg: string
}

/// Draws a look in a state. The shape only applies to Cubby; unknown values
/// fall back to cubby / cube / idle.
export function drawLook(look: unknown, state: unknown, shape?: unknown): LookArt {
  const l = parseLook(look)
  const st = parseState(state)
  const sh = l === 'cubby' ? parseShape(shape) : DEFAULT_SHAPE
  return { look: l, shape: sh, state: st, viewBox: LOOK_ART[l].viewBox, svg: LOOK_ART[l].draw(POSE[st], { shape: sh }) }
}
