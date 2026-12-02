#!/usr/bin/env node
// Generates packages/desktop/src/ui/companion_art_data.zig from the canonical companion art
// (the mockups' companion-looks.js). The JS draws each look as an SVG string; this script runs
// it for every look, pose and Cubby shape, parses the SVG and writes a compact display list:
// paths (M/L/Q/C/Z, ellipses and rounded rects converted to cubics), colour expressions over
// the theme roles (color-mix trees), groups with static transforms, and the animated part
// classes. companion_art.zig rasterizes it.
//
// Usage: node scripts/dev/gen-companion-art.mjs <path/to/companion-looks.js> [out.zig]   (needs `zig` on PATH)
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import { execFileSync } from 'node:child_process';

const src = process.argv[2];
if (!src) {
  console.error('usage: gen-companion-art.mjs <companion-looks.js> [out.zig]');
  process.exit(2);
}
const out = process.argv[3] || path.join(path.dirname(new URL(import.meta.url).pathname), '../../packages/desktop/src/ui/companion_art_data.zig');

// ---- Run the art script in a minimal DOM stub ----
const stubEl = () => ({ style: {}, dataset: {}, classList: { add() {}, toggle() {} }, appendChild() {}, querySelector() { return null; }, addEventListener() {} });
const sandbox = {
  document: { readyState: 'complete', head: stubEl(), body: stubEl(), createElement: stubEl, querySelectorAll: () => [], addEventListener() {}, documentElement: stubEl() },
  Math, Array, Object, String, Number, JSON,
};
sandbox.window = sandbox;
vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(src, 'utf8'), sandbox);
const LOOKS = sandbox.VERDE_LOOKS;
const SHAPES = Object.keys(sandbox.CUBBY_SHAPES);

const LOOK_ORDER = ['cubby', 'sprout', 'moss', 'wren', 'cap', 'bloom', 'bolt', 'leo', 'pup'];
const POSES = ['idle', 'approval', 'paused'];
const SHAPE_ORDER = ['cube', 'circle', 'blob', 'square', 'sparkle', 'clover', 'heart', 'flower', 'drop', 'pill', 'triangle', 'house', 'cog', 'hexagon'];
if (SHAPE_ORDER.join() !== SHAPES.join()) throw new Error(`shape list changed: ${SHAPES.join()}`);
const ANIMS = ['none', 'wag', 'flapL', 'flapR', 'toolL', 'toolR', 'sproutLeaves', 'cubbyHover', 'cubbyFlow', 'cubbyWave', 'mossGlow', 'bloomPetals', 'capBob'];

// ---- Colours: CSS colour strings -> expression DAG over theme roles ----
const ROLES = { '--cmp-dark': 0, '--cmp-light': 1, '--cmp-muted': 2, '--cmp-border': 3, '--accent': 4, '--warning': 5, '--danger': 6 };
const colorNodes = []; // { kind: 'role'|'lit'|'mix', ... }
const colorIndex = new Map();
function internColor(key, node) {
  if (colorIndex.has(key)) return colorIndex.get(key);
  colorNodes.push(node);
  colorIndex.set(key, colorNodes.length - 1);
  return colorNodes.length - 1;
}
function parseColor(s) {
  s = s.trim();
  let m;
  if ((m = /^var\((--[\w-]+)(?:,.*)?\)$/.exec(s))) {
    if (!(m[1] in ROLES)) throw new Error(`unknown role ${m[1]}`);
    return internColor(`role:${m[1]}`, { kind: 'role', role: ROLES[m[1]] });
  }
  if (s === 'transparent') return internColor('lit:transparent', { kind: 'lit', rgba: [0, 0, 0, 0] });
  if ((m = /^#([0-9a-f]{3}|[0-9a-f]{6})$/i.exec(s))) {
    let h = m[1];
    if (h.length === 3) h = h.split('').map((c) => c + c).join('');
    const rgba = [0, 2, 4].map((i) => parseInt(h.slice(i, i + 2), 16) / 255).concat([1]);
    return internColor(`lit:${h.toLowerCase()}`, { kind: 'lit', rgba });
  }
  if (s.startsWith('color-mix(in srgb,') && s.endsWith(')')) {
    const inner = s.slice('color-mix(in srgb,'.length, -1);
    const [a, b] = splitTop(inner);
    const pm = /^(.*)\s+([\d.]+)%$/.exec(a.trim());
    if (!pm) throw new Error(`bad mix arg ${a}`);
    const ia = parseColor(pm[1]);
    const ib = parseColor(b);
    const p = parseFloat(pm[2]) / 100;
    return internColor(`mix:${ia}:${ib}:${p}`, { kind: 'mix', a: ia, b: ib, p });
  }
  throw new Error(`unsupported colour ${s}`);
}
function splitTop(s) {
  let depth = 0;
  for (let i = 0; i < s.length; i++) {
    if (s[i] === '(') depth++;
    else if (s[i] === ')') depth--;
    else if (s[i] === ',' && depth === 0) return [s.slice(0, i), s.slice(i + 1)];
  }
  throw new Error(`no top-level comma in ${s}`);
}

// ---- Paths ----
const VERB = { M: 0, L: 1, Q: 2, C: 3, Z: 4 };
const verbs = [];
const coords = [];
const paths = []; // [verb_start, verb_len, coord_start]
const pathIndex = new Map();
const r3 = (v) => Math.round(v * 1000) / 1000;
function internPath(cmds) {
  const key = cmds.map((c) => c.join(' ')).join('|');
  if (pathIndex.has(key)) return pathIndex.get(key);
  const entry = [verbs.length, cmds.length, coords.length];
  for (const c of cmds) {
    verbs.push(VERB[c[0]]);
    for (const v of c.slice(1)) coords.push(r3(v));
  }
  paths.push(entry);
  pathIndex.set(key, paths.length - 1);
  return paths.length - 1;
}
function parseD(d) {
  const toks = d.match(/[MLQCZmlqczHVhvAaSsTt]|-?(?:\d+\.?\d*|\.\d+)(?:e-?\d+)?/g);
  const cmds = [];
  let i = 0;
  const num = () => parseFloat(toks[i++]);
  const arity = { M: 2, L: 2, Q: 4, C: 6, Z: 0 };
  let verb = null;
  while (i < toks.length) {
    if (/[A-Za-z]/.test(toks[i])) {
      verb = toks[i++];
      if (!(verb in arity)) throw new Error(`unsupported path verb ${verb} in ${d}`);
      if (verb === 'Z') { cmds.push(['Z']); continue; }
    } else if (verb === 'M') verb = 'L'; // implicit lineto after moveto
    const n = arity[verb];
    const c = [verb];
    for (let k = 0; k < n; k++) c.push(num());
    cmds.push(c);
  }
  return cmds;
}
const KAPPA = 0.5522847498;
function ellipseCmds(cx, cy, rx, ry) {
  const kx = rx * KAPPA, ky = ry * KAPPA;
  return [['M', cx + rx, cy], ['C', cx + rx, cy + ky, cx + kx, cy + ry, cx, cy + ry], ['C', cx - kx, cy + ry, cx - rx, cy + ky, cx - rx, cy],
    ['C', cx - rx, cy - ky, cx - kx, cy - ry, cx, cy - ry], ['C', cx + kx, cy - ry, cx + rx, cy - ky, cx + rx, cy], ['Z']];
}
function rectCmds(x, y, w, h, r) {
  r = Math.min(r, w / 2, h / 2);
  if (r <= 0) return [['M', x, y], ['L', x + w, y], ['L', x + w, y + h], ['L', x, y + h], ['Z']];
  const k = r * (1 - KAPPA);
  return [['M', x + r, y], ['L', x + w - r, y], ['C', x + w - k, y, x + w, y + k, x + w, y + r], ['L', x + w, y + h - r],
    ['C', x + w, y + h - k, x + w - k, y + h, x + w - r, y + h], ['L', x + r, y + h], ['C', x + k, y + h, x, y + h - k, x, y + h - r],
    ['L', x, y + r], ['C', x, y + k, x + k, y, x + r, y], ['Z']];
}
function pointsCmds(pts, close) {
  const p = pts.trim().split(/[\s,]+/).map(parseFloat);
  const cmds = [];
  for (let i = 0; i < p.length; i += 2) cmds.push([i ? 'L' : 'M', p[i], p[i + 1]]);
  if (close) cmds.push(['Z']);
  return cmds;
}

// ---- Transforms ----
const matrices = [[1, 0, 0, 1, 0, 0]];
const matrixIndex = new Map([['1,0,0,1,0,0', 0]]);
const mul = (m, n) => [m[0] * n[0] + m[2] * n[1], m[1] * n[0] + m[3] * n[1], m[0] * n[2] + m[2] * n[3], m[1] * n[2] + m[3] * n[3], m[0] * n[4] + m[2] * n[5] + m[4], m[1] * n[4] + m[3] * n[5] + m[5]];
const T = (x, y) => [1, 0, 0, 1, x, y];
function parseTransform(s, origin) {
  let m = [1, 0, 0, 1, 0, 0];
  const re = /(rotate|translate|scale)\(([^)]*)\)/g;
  let t;
  while ((t = re.exec(s))) {
    const a = t[2].trim().split(/[\s,]+/).map(parseFloat);
    let n;
    if (t[1] === 'translate') n = T(a[0], a[1] || 0);
    else if (t[1] === 'scale') n = [a[0], 0, 0, a.length > 1 ? a[1] : a[0], 0, 0];
    else {
      const r = (a[0] * Math.PI) / 180, c = Math.cos(r), sn = Math.sin(r);
      n = [c, sn, -sn, c, 0, 0];
      if (a.length === 3) n = mul(mul(T(a[1], a[2]), n), T(-a[1], -a[2]));
    }
    m = mul(m, n);
  }
  if (origin) m = mul(mul(T(origin[0], origin[1]), m), T(-origin[0], -origin[1]));
  return m;
}
function internMatrix(m) {
  const r = m.map((v) => Math.round(v * 1e5) / 1e5);
  const key = r.join(',');
  if (matrixIndex.has(key)) return matrixIndex.get(key);
  matrices.push(r);
  matrixIndex.set(key, matrices.length - 1);
  return matrices.length - 1;
}

// ---- SVG -> ops ----
function parseAttrs(s) {
  const a = {};
  for (const m of s.matchAll(/([\w-]+)="([^"]*)"/g)) a[m[1]] = m[2];
  return a;
}
function parseStyle(s) {
  const o = {};
  for (const part of (s || '').split(';')) {
    const i = part.indexOf(':');
    if (i > 0) o[part.slice(0, i).trim()] = part.slice(i + 1).trim();
  }
  return o;
}
function parseOrigin(style) {
  if (!style['transform-origin']) return null;
  const m = /^(-?[\d.]+)px\s+(-?[\d.]+)px$/.exec(style['transform-origin']);
  if (!m) throw new Error(`bad transform-origin ${style['transform-origin']}`);
  return [parseFloat(m[1]), parseFloat(m[2])];
}
// Op kinds: 0 push, 1 pop, 2 fill, 3 stroke
function compile(svg) {
  const ops = [];
  const stack = [];
  for (const m of svg.matchAll(/<(\/?)(\w+)([^>]*?)(\/?)>/g)) {
    const [, closing, tag, rest, self] = m;
    if (closing) {
      if (tag !== 'g' || stack.pop() !== 'g') throw new Error('unbalanced g');
      ops.push({ k: 0 + 1 });
      continue;
    }
    const at = parseAttrs(rest);
    const st = parseStyle(at.style);
    const origin = parseOrigin(st);
    const cls = at.class || '';
    if (cls && !ANIMS.includes(cls)) throw new Error(`unknown anim class ${cls}`);
    if (tag === 'g') {
      if (cls && at.transform) throw new Error('animated group with a transform attribute');
      const mtx = at.transform ? internMatrix(parseTransform(at.transform, origin)) : 0;
      ops.push({ k: 0, mtx, anim: cls ? ANIMS.indexOf(cls) : 0, ox: origin ? origin[0] : 0, oy: origin ? origin[1] : 0 });
      if (!self) stack.push('g');
      else ops.push({ k: 1 });
      continue;
    }
    let cmds;
    const n = (k) => parseFloat(at[k]);
    if (tag === 'ellipse') cmds = ellipseCmds(n('cx'), n('cy'), n('rx'), n('ry'));
    else if (tag === 'rect') cmds = rectCmds(n('x'), n('y'), n('width'), n('height'), at.rx ? n('rx') : 0);
    else if (tag === 'polygon') cmds = pointsCmds(at.points, true);
    else if (tag === 'polyline') cmds = pointsCmds(at.points, false);
    else if (tag === 'path') cmds = parseD(at.d);
    else throw new Error(`unsupported element ${tag}`);
    if (at.transform) throw new Error('element transform');
    const p = internPath(cmds);
    const anim = cls ? ANIMS.indexOf(cls) : 0;
    if (st.opacity && st.opacity !== '0') throw new Error(`unsupported opacity ${st.opacity}`);
    if (st.fill && st.fill !== 'none') ops.push({ k: 2, p, c: parseColor(st.fill), anim });
    if (st.stroke) {
      const w = st['stroke-width'] ? parseFloat(st['stroke-width']) : 1;
      let dash = [0, 0];
      if (st['stroke-dasharray']) dash = st['stroke-dasharray'].split(/[\s,]+/).map(parseFloat);
      const round = (st['stroke-linejoin'] || '') === 'round' || (st['stroke-linecap'] || '') === 'round';
      // Ellipses and rounded boxes stroke with the default joins, but they are closed and have no
      // sharp corners, so round joins render identically.
      if (!round && !['ellipse', 'rect'].includes(tag)) throw new Error(`non-round stroke on ${tag}`);
      ops.push({ k: 3, p, c: parseColor(st.stroke), w, anim, dash });
    }
  }
  if (stack.length) throw new Error('unclosed g');
  return ops;
}

const viewBoxes = {};
const lists = []; // { name, ops }
function add(name, svg) {
  lists.push({ name, ops: compile(svg) });
}
for (const look of LOOK_ORDER) {
  viewBoxes[look] = LOOKS[look].vb.split(/\s+/).map(parseFloat);
  for (const pose of POSES) add(`${look}_${pose}`, LOOKS[look].draw(pose, {}));
}
for (const shape of SHAPE_ORDER.slice(1)) {
  for (const pose of POSES) add(`cubby_${shape}_${pose}`, LOOKS.cubby.draw(pose, { shape }));
}

// ---- Emit ----
const fmt = (v) => {
  if (Number.isInteger(v)) return `${v}`;
  return `${v}`;
};
let o = '';
o += '//! GENERATED by scripts/dev/gen-companion-art.mjs from the canonical companion art\n';
o += '//! (mockups/companion-looks.js). Do not edit by hand; regenerate instead.\n';
o += '//! Display lists for every look x pose (and every Cubby shape x pose), drawn by companion_art.zig.\n\n';
o += 'pub const Role = enum(u8) { dark, light, muted, border, accent, warning, danger };\n';
o += 'pub const Anim = enum(u8) { ' + ANIMS.map((a) => (a === 'none' ? 'none' : a.replace(/[A-Z]/g, (c) => '_' + c.toLowerCase()))).join(', ') + ' };\n';
o += 'pub const ColorNode = union(enum) { role: Role, literal: [4]f32, mix: struct { a: u16, b: u16, p: f32 } };\n';
o += '/// Per path: first verb, verb count, first coordinate.\npub const PathRef = [3]u32;\n';
o += '/// `push` opens a group (`matrix` index, animated part `anim` around `ox`,`oy`); `pop` closes it.\n';
o += '/// `fill` and `stroke` paint `path` with colour node `color`; strokes are round-capped and round-joined.\n';
o += 'pub const Op = union(enum) {\n';
o += '    push: struct { matrix: u16, anim: Anim, ox: f32, oy: f32 },\n';
o += '    pop,\n';
o += '    fill: struct { path: u16, color: u16, anim: Anim },\n';
o += '    stroke: struct { path: u16, color: u16, width: f32, anim: Anim, dash_on: f32, dash_off: f32 },\n';
o += '};\n\n';
o += `pub const view_boxes = [_][4]f32{ ${LOOK_ORDER.map((l) => `.{ ${viewBoxes[l].map(fmt).join(', ')} }`).join(', ')} };\n\n`;
o += 'pub const colors = [_]ColorNode{\n';
for (const c of colorNodes) {
  if (c.kind === 'role') o += `    .{ .role = .${Object.keys(ROLES)[c.role].replace('--cmp-', '').replace('--', '')} },\n`;
  else if (c.kind === 'lit') o += `    .{ .literal = .{ ${c.rgba.map((v) => fmt(r3(v))).join(', ')} } },\n`;
  else o += `    .{ .mix = .{ .a = ${c.a}, .b = ${c.b}, .p = ${fmt(c.p)} } },\n`;
}
o += '};\n\n';
o += 'pub const matrices = [_][6]f32{\n' + matrices.map((m) => `    .{ ${m.map(fmt).join(', ')} },\n`).join('') + '};\n\n';
const wrap = (arr, per) => {
  let s = '';
  for (let i = 0; i < arr.length; i += per) s += '    ' + arr.slice(i, i + per).join(', ') + ',\n';
  return s;
};
{
  const v = verbs.map((x) => 'MLQCZ'[x]).join('');
  o += `/// Path verbs, one byte each: M move, L line, Q quadratic, C cubic, Z close.\npub const verbs = "${v}";\n\n`;
}
o += `pub const coords = [_]f32{\n${wrap(coords.map(fmt), 14)}};\n\n`;
o += `pub const paths = [_]PathRef{\n${wrap(paths.map(([a, b, c]) => `.{ ${a}, ${b}, ${c} }`), 8)}};\n\n`;
const animName = (i) => ANIMS[i] === 'none' ? 'none' : ANIMS[i].replace(/[A-Z]/g, (c) => '_' + c.toLowerCase());
o += '// Compact constructors keep the generated tables small.\n';
o += 'fn g(matrix: u16, anim: Anim, ox: f32, oy: f32) Op {\n    return .{ .push = .{ .matrix = matrix, .anim = anim, .ox = ox, .oy = oy } };\n}\n';
o += 'const e: Op = .pop;\n';
o += 'fn f(path: u16, color: u16) Op {\n    return .{ .fill = .{ .path = path, .color = color, .anim = .none } };\n}\n';
o += 'fn s(path: u16, color: u16, width: f32) Op {\n    return .{ .stroke = .{ .path = path, .color = color, .width = width, .anim = .none, .dash_on = 0, .dash_off = 0 } };\n}\n\n';
for (const l of lists) {
  o += `const ${l.name} = [_]Op{\n`;
  const parts = [];
  for (const op of l.ops) {
    if (op.k === 0) parts.push(op.anim || op.ox || op.oy ? `g(${op.mtx}, .${animName(op.anim)}, ${fmt(op.ox)}, ${fmt(op.oy)})` : `g(${op.mtx}, .none, 0, 0)`);
    else if (op.k === 1) parts.push('e');
    else if (op.k === 2) parts.push(op.anim ? `.{ .fill = .{ .path = ${op.p}, .color = ${op.c}, .anim = .${animName(op.anim)} } }` : `f(${op.p}, ${op.c})`);
    else parts.push(op.anim || op.dash[0] ? `.{ .stroke = .{ .path = ${op.p}, .color = ${op.c}, .width = ${fmt(op.w)}, .anim = .${animName(op.anim)}, .dash_on = ${fmt(op.dash[0])}, .dash_off = ${fmt(op.dash[1])} } }` : `s(${op.p}, ${op.c}, ${fmt(op.w)})`);
  }
  o += wrap(parts, 8);
  o += '};\n';
}
o += '\n/// Display lists indexed [look][pose] in contract order (pose: idle, approval, paused).\n';
o += `pub const looks = [_][3][]const Op{\n${LOOK_ORDER.map((l) => `    .{ &${l}_idle, &${l}_approval, &${l}_paused },\n`).join('')}};\n`;
o += '/// Cubby shapes after `cube` (which is `looks[0]`), indexed [shape - 1][pose].\n';
o += `pub const cubby_shapes = [_][3][]const Op{\n${SHAPE_ORDER.slice(1).map((s) => `    .{ &cubby_${s}_idle, &cubby_${s}_approval, &cubby_${s}_paused },\n`).join('')}};\n`;
fs.writeFileSync(out, o);
// zig fmt aligns the number tables; run it so a regeneration is byte-identical to the checked-in file.
execFileSync('zig', ['fmt', out], { stdio: 'inherit' });
const opCount = lists.reduce((n, l) => n + l.ops.length, 0);
console.log(`wrote ${out}: ${colorNodes.length} colours, ${paths.length} paths, ${verbs.length} verbs, ${coords.length} coords, ${matrices.length} matrices, ${opCount} ops, ${o.length} bytes`);
