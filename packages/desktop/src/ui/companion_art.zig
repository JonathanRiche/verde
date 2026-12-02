//! Companions v2 avatar art for the desktop: every look (Cubby with all 14 shapes, Sprout, Moss,
//! Wren, Cap, Bloom, Bolt, Leo, Pup) in every state, with the mockup's colours and motion.
//!
//! API (see the contract, companions-v2-contract.md §3 and §6):
//! - `parseLook`, `parseShape`, `parseColor`, `parseState` turn the stored strings into enums;
//!   unknown values fall back to `cubby` / `cube` / `auto` / `idle`.
//! - `drawAvatar(state, rect, avatar, theme_colors, time_ms, reduce_motion)` queues the avatar
//!   into `state.palette_overlay_batch`. `rect` is the avatar box in device pixels (the mockup's
//!   `.ava` box; the art is fitted into it like an SVG viewBox and may overhang it slightly, as in
//!   the mockup). Pass `ThemeColors.fromActive()` for the active theme, a monotonic `time_ms`
//!   shared by every avatar in the frame, and the `companions.reduce_motion` preference (or the OS
//!   setting). `Avatar.match_theme_colors = false` renders `color = auto` as `original`.
//!   `drawAvatarOptions` adds a clip rect and turns the status badge off.
//! - Frame scheduling: while an animated avatar is on screen, `animationActive(now_ms)` stays true;
//!   fold it into the main loop's continuous-frame pacing (the ~30fps pip tier). Animation frames
//!   are quantized to that rate, so static avatars (blocked, reduce motion, still looks) cost one
//!   rasterization and are then reused from the texture cache.
//!
//! Rendering: the art is generated from the canonical JS (`companion_art_data.zig`, regenerate
//! with scripts/dev/gen-companion-art.mjs) and rasterized on the CPU with `palette.vector`
//! (exact-area anti-aliasing, curves flattened at the target pixel size) into one RGBA texture per
//! avatar, drawn 1:1 on whole device pixels. See `palette/src/vector.zig` for why not GPU triangles.

const std = @import("std");
const palette = @import("palette");
const runtime = @import("runtime.zig");
const theme = @import("theme.zig");
const data = @import("companion_art_data.zig");

const vector = palette.vector;
const log = std.log.scoped(.companion_art);

// ---- enums and parsers ------------------------------------------------------

/// Looks in picker order; Cubby is first and the default.
pub const Look = enum(u8) {
    cubby,
    sprout,
    moss,
    wren,
    cap,
    bloom,
    bolt,
    leo,
    pup,

    pub fn label(self: Look) []const u8 {
        return switch (self) {
            .cubby => "Cubby",
            .sprout => "Sprout",
            .moss => "Moss",
            .wren => "Wren",
            .cap => "Cap",
            .bloom => "Bloom",
            .bolt => "Bolt",
            .leo => "Leo",
            .pup => "Pup",
        };
    }

    /// Theme role a `#rrggbb` colour override replaces.
    pub fn keyRole(self: Look) Role {
        return switch (self) {
            .cubby, .sprout, .moss, .wren => .accent,
            .cap => .danger,
            .bloom, .bolt, .leo, .pup => .warning,
        };
    }
};

/// Cubby shapes in picker order (only meaningful when look = cubby).
pub const Shape = enum(u8) {
    cube,
    circle,
    blob,
    square,
    sparkle,
    clover,
    heart,
    flower,
    drop,
    pill,
    triangle,
    house,
    cog,
    hexagon,

    pub fn label(self: Shape) []const u8 {
        return switch (self) {
            .cube => "Cube",
            .circle => "Circle",
            .blob => "Blob",
            .square => "Square",
            .sparkle => "Sparkle",
            .clover => "Clover",
            .heart => "Heart",
            .flower => "Flower",
            .drop => "Drop",
            .pill => "Pill",
            .triangle => "Triangle",
            .house => "Pentagon",
            .cog => "Cog",
            .hexagon => "Hexagon",
        };
    }
};

/// Per-avatar colour: follow the theme, pin the Verde Legacy palette, or pin the look's key colour.
pub const ColorChoice = union(enum) {
    auto,
    original,
    custom: [3]u8,
};

/// Avatar states (exact contract strings).
pub const State = enum(u8) {
    idle,
    thinking,
    working,
    waiting,
    blocked,
    done,

    pub fn pose(self: State) Pose {
        return switch (self) {
            .waiting => .approval,
            .blocked => .paused,
            else => .idle,
        };
    }
};

/// Art variants; states map onto these as in the mockup's `POSE`.
pub const Pose = enum(u8) { idle, approval, paused };

pub const Role = data.Role;

pub fn parseLook(value: []const u8) Look {
    return std.meta.stringToEnum(Look, value) orelse .cubby;
}

pub fn parseShape(value: []const u8) Shape {
    return std.meta.stringToEnum(Shape, value) orelse .cube;
}

pub fn parseState(value: []const u8) State {
    return std.meta.stringToEnum(State, value) orelse .idle;
}

/// `auto`, `original` or `#rrggbb` (either case); anything else is `auto`.
pub fn parseColor(value: []const u8) ColorChoice {
    if (std.mem.eql(u8, value, "original")) return .original;
    if (value.len == 7 and value[0] == '#') {
        var rgb: [3]u8 = undefined;
        for (0..3) |i| rgb[i] = std.fmt.parseInt(u8, value[1 + i * 2 ..][0..2], 16) catch return .auto;
        return .{ .custom = rgb };
    }
    return .auto;
}

// ---- colours ----------------------------------------------------------------

/// The theme roles the art and badges read. `fromActive` takes them from the active palette.
pub const ThemeColors = struct {
    background: [4]f32,
    text: [4]f32,
    text_muted: [4]f32,
    panel_muted: [4]f32,
    border: [4]f32,
    accent: [4]f32,
    warning: [4]f32,
    danger: [4]f32,
    light: bool,

    pub fn fromActive() ThemeColors {
        const active = theme.current_colors;
        return .{
            .background = active.background,
            .text = active.text,
            .text_muted = active.text_muted,
            .panel_muted = active.panel_muted,
            .border = active.border,
            .accent = active.accent,
            .warning = active.warning,
            .danger = active.diff_remove,
            .light = theme.isLightPalette(),
        };
    }
};

/// The seven colours the art is painted from (`--cmp-dark/light/muted/border` + accent/warning/danger).
pub const Poles = struct {
    roles: [7][4]f32,

    pub fn get(self: Poles, role: Role) [4]f32 {
        return self.roles[@intFromEnum(role)];
    }

    fn set(self: *Poles, role: Role, value: [4]f32) void {
        self.roles[@intFromEnum(role)] = value;
    }
};

/// The mockup's `ORIGINAL` palette (Verde Legacy), pinned by `color = original`.
pub const original_poles: Poles = blk: {
    var p: Poles = undefined;
    p.set(.dark, hex(0x0d1213));
    p.set(.light, hex(0xf0f0f5));
    p.set(.muted, hex(0x38393e));
    p.set(.border, hex(0x375846));
    p.set(.accent, hex(0x50c878));
    p.set(.warning, hex(0xfbbf24));
    p.set(.danger, hex(0xff6464));
    break :blk p;
};

/// Theme poles as in mockups/themes.js `apply()`: dark themes paint dark areas from the background
/// and light areas from the text; light themes flip so the art keeps its light/dark structure.
pub fn themePoles(colors: ThemeColors) Poles {
    var p: Poles = undefined;
    const black: [4]f32 = .{ 0, 0, 0, 1 };
    if (colors.light) {
        p.set(.dark, mixRgb(colors.text, black, 0.25));
        p.set(.light, .{ 1, 1, 1, 1 });
        p.set(.muted, mixRgb(colors.text, colors.background, 0.55));
        p.set(.border, mixRgb(colors.accent, colors.text, 0.5));
    } else {
        p.set(.dark, colors.background);
        p.set(.light, colors.text);
        p.set(.muted, colors.panel_muted);
        p.set(.border, colors.border);
    }
    p.set(.accent, colors.accent);
    p.set(.warning, colors.warning);
    p.set(.danger, colors.danger);
    for (&p.roles) |*c| c[3] = 1;
    return p;
}

/// Poles for one avatar after its colour choice and the global match-theme setting.
pub fn resolvePoles(look: Look, choice: ColorChoice, match_theme_colors: bool, colors: ThemeColors) Poles {
    return switch (choice) {
        .original => original_poles,
        .auto => if (match_theme_colors) themePoles(colors) else original_poles,
        .custom => |rgb| blk: {
            var p = themePoles(colors);
            p.set(look.keyRole(), .{ channel(rgb[0]), channel(rgb[1]), channel(rgb[2]), 1 });
            break :blk p;
        },
    };
}

/// Evaluates every colour node of the art (CSS `color-mix(in srgb, ...)`, which interpolates
/// premultiplied colours) for the given poles. Children always precede parents in the table.
fn evalColors(poles: Poles, out: *[data.colors.len][4]f32) void {
    for (data.colors, 0..) |node, i| {
        out[i] = switch (node) {
            .role => |role| poles.get(role),
            .literal => |rgba| rgba,
            .mix => |m| colorMix(out[m.a], out[m.b], m.p),
        };
    }
}

/// `color-mix(in srgb, a p, b)`: weight `p` on `a`, premultiplied interpolation.
pub fn colorMix(a: [4]f32, b: [4]f32, p: f32) [4]f32 {
    const alpha = a[3] * p + b[3] * (1 - p);
    if (alpha <= 0) return .{ 0, 0, 0, 0 };
    var out: [4]f32 = undefined;
    for (0..3) |k| out[k] = (a[k] * a[3] * p + b[k] * b[3] * (1 - p)) / alpha;
    out[3] = alpha;
    return out;
}

/// themes.js `mix(a, b, t)`: straight interpolation toward `b`.
fn mixRgb(a: [4]f32, b: [4]f32, t: f32) [4]f32 {
    return .{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t, 1 };
}

fn hex(comptime v: u24) [4]f32 {
    return .{ channel(@truncate(v >> 16)), channel(@truncate(v >> 8)), channel(@truncate(v)), 1 };
}

fn channel(v: u8) f32 {
    return @as(f32, @floatFromInt(v)) / 255.0;
}

// ---- motion -----------------------------------------------------------------

const Ease = enum { ease, ease_in_out, ease_out, linear, steps4 };

/// One keyframe: translate (`tx`,`ty`), then rotate (`rot` degrees), then scale; plus opacity.
const Key = struct { at: f32, tx: f32 = 0, ty: f32 = 0, rot: f32 = 0, sx: f32 = 1, sy: f32 = 1, opacity: f32 = 1 };

const Motion = struct {
    keys: []const Key,
    dur_ms: i64,
    ease: Ease = .ease_in_out,
    delay_ms: i64 = 0,
};

const Frame = struct { tx: f32 = 0, ty: f32 = 0, rot: f32 = 0, sx: f32 = 1, sy: f32 = 1, opacity: f32 = 1 };

// Whole-avatar keyframes (the CSS "Per-character motion" block). Outer translations are
// fractions of the avatar box, as CSS percentages on the svg element.
const k_breathe = [_]Key{ .{ .at = 0 }, .{ .at = 0.5, .sx = 1.012, .sy = 1.028 }, .{ .at = 1 } };
const k_proud = [_]Key{ .{ .at = 0 }, .{ .at = 0.5, .sx = 1.018, .sy = 1.034 }, .{ .at = 1 } };
const k_tilt = [_]Key{ .{ .at = 0 }, .{ .at = 0.3, .rot = -6 }, .{ .at = 0.7, .rot = -6 }, .{ .at = 1 } };
const k_dogtilt = [_]Key{ .{ .at = 0 }, .{ .at = 0.2, .rot = -10 }, .{ .at = 0.55, .rot = -10 }, .{ .at = 0.65, .rot = 6 }, .{ .at = 0.9, .rot = 6 }, .{ .at = 1 } };
const k_cock = [_]Key{ .{ .at = 0 }, .{ .at = 0.15, .rot = -9 }, .{ .at = 0.45, .rot = -9 }, .{ .at = 0.55, .rot = 7 }, .{ .at = 0.85, .rot = 7 }, .{ .at = 1 } };
const k_peck = [_]Key{ .{ .at = 0 }, .{ .at = 0.08, .rot = 5 }, .{ .at = 0.16, .rot = -2 }, .{ .at = 0.22, .rot = 3 }, .{ .at = 0.3 }, .{ .at = 1 } };
const k_hop = [_]Key{ .{ .at = 0 }, .{ .at = 0.4, .ty = -0.07 }, .{ .at = 0.6, .ty = -0.07 }, .{ .at = 1 } };
const k_hop2 = [_]Key{ .{ .at = 0 }, .{ .at = 0.12, .ty = -0.10 }, .{ .at = 0.24 }, .{ .at = 0.34, .ty = -0.06 }, .{ .at = 0.45 }, .{ .at = 1 } };
const k_shimmy = [_]Key{ .{ .at = 0, .rot = -2.5 }, .{ .at = 0.5, .rot = 2.5 }, .{ .at = 1, .rot = -2.5 } };
const k_pop = [_]Key{ .{ .at = 0 }, .{ .at = 0.25, .ty = -0.05, .sx = 1.02, .sy = 1.04 }, .{ .at = 0.6 }, .{ .at = 1 } };
const k_lean = [_]Key{ .{ .at = 0 }, .{ .at = 0.5, .rot = -2 }, .{ .at = 1 } };
const k_heavy = [_]Key{ .{ .at = 0, .rot = -1.4 }, .{ .at = 0.5, .rot = 1.4 }, .{ .at = 1, .rot = -1.4 } };
const k_nod = [_]Key{ .{ .at = 0 }, .{ .at = 0.3, .ty = 0.016 }, .{ .at = 0.6, .ty = -0.01 }, .{ .at = 1 } };
const k_wobble = [_]Key{ .{ .at = 0, .rot = -2.2 }, .{ .at = 0.5, .rot = 2.2 }, .{ .at = 1, .rot = -2.2 } };
const k_squash = [_]Key{ .{ .at = 0 }, .{ .at = 0.35, .sx = 1.07, .sy = 0.9 }, .{ .at = 0.65, .sx = 0.96, .sy = 1.06 }, .{ .at = 1 } };
const k_breeze = [_]Key{ .{ .at = 0, .rot = -3.5 }, .{ .at = 0.5, .rot = 3.5 }, .{ .at = 1, .rot = -3.5 } };
const k_swell = [_]Key{ .{ .at = 0 }, .{ .at = 0.4, .sx = 1.06, .sy = 1.06 }, .{ .at = 1 } };
const k_hum = [_]Key{ .{ .at = 0 }, .{ .at = 0.9 }, .{ .at = 0.92, .tx = 0.006, .ty = -0.006 }, .{ .at = 0.94, .tx = -0.006 }, .{ .at = 0.96, .tx = 0.004, .ty = -0.004 }, .{ .at = 1 } };
const k_scan = [_]Key{ .{ .at = 0, .rot = -3 }, .{ .at = 0.5, .rot = 3 }, .{ .at = 1, .rot = -3 } };
const k_roll = [_]Key{ .{ .at = 0, .tx = -0.04 }, .{ .at = 0.5, .tx = 0.04 }, .{ .at = 1, .tx = -0.04 } };
const k_wiggle = [_]Key{ .{ .at = 0 }, .{ .at = 0.25, .rot = -5 }, .{ .at = 0.75, .rot = 5 }, .{ .at = 1 } };
const k_patter = [_]Key{ .{ .at = 0 }, .{ .at = 0.5, .ty = -0.03 }, .{ .at = 1 } };
const k_jump = [_]Key{ .{ .at = 0 }, .{ .at = 0.15, .sx = 1.06, .sy = 0.93 }, .{ .at = 0.45, .ty = -0.11, .sx = 0.97, .sy = 1.05 }, .{ .at = 0.75, .sx = 1.03, .sy = 0.97 }, .{ .at = 1 } };
const k_look = [_]Key{ .{ .at = 0 }, .{ .at = 0.25, .rot = -2.5 }, .{ .at = 0.75, .rot = 2.5 }, .{ .at = 1 } };
const k_chin = [_]Key{ .{ .at = 0 }, .{ .at = 0.5, .ty = -0.02, .rot = -2 }, .{ .at = 1 } };
const k_flip = [_]Key{ .{ .at = 0 }, .{ .at = 0.35, .ty = -0.12, .rot = -12 }, .{ .at = 0.65, .rot = 5 }, .{ .at = 0.8 }, .{ .at = 1 } };

// Part keyframes (translations in art units).
const v_wag = [_]Key{ .{ .at = 0, .rot = -14 }, .{ .at = 0.5, .rot = 14 }, .{ .at = 1, .rot = -14 } };
const v_flap_l = [_]Key{ .{ .at = 0 }, .{ .at = 0.5, .rot = 18 }, .{ .at = 1 } };
const v_flap_r = [_]Key{ .{ .at = 0 }, .{ .at = 0.5, .rot = -18 }, .{ .at = 1 } };
const v_tool = [_]Key{ .{ .at = 0, .rot = -10 }, .{ .at = 0.5, .rot = 10 }, .{ .at = 1, .rot = -10 } };
const v_sway = [_]Key{ .{ .at = 0, .rot = -6 }, .{ .at = 0.5, .rot = 6 }, .{ .at = 1, .rot = -6 } };
const v_hover = [_]Key{ .{ .at = 0 }, .{ .at = 0.5, .ty = -1.2 }, .{ .at = 1 } };
const v_wave = [_]Key{ .{ .at = 0, .rot = -12 }, .{ .at = 0.5, .rot = 12 }, .{ .at = 1, .rot = -12 } };
const v_spin = [_]Key{ .{ .at = 0 }, .{ .at = 1, .rot = 360 } };
const v_glow = [_]Key{ .{ .at = 0 }, .{ .at = 0.5, .opacity = 0.55 }, .{ .at = 1 } };
const v_blink = [_]Key{ .{ .at = 0, .opacity = 0.2 }, .{ .at = 0.5 }, .{ .at = 1, .opacity = 0.2 } };

fn motionOf(keys: []const Key, dur_ms: i64) Motion {
    return .{ .keys = keys, .dur_ms = dur_ms };
}

/// Whole-avatar motion per look and state; blocked is always still, and waiting has none.
fn lookMotion(look: Look, state: State) ?Motion {
    return switch (state) {
        .waiting, .blocked => null,
        .idle => switch (look) {
            .sprout => motionOf(&k_breathe, 3600),
            .moss => motionOf(&k_breathe, 5500),
            .wren => motionOf(&k_peck, 2800),
            .cap => motionOf(&k_wobble, 3400),
            .bloom => motionOf(&k_breeze, 4200),
            .bolt => .{ .keys = &k_hum, .dur_ms = 3000, .ease = .linear },
            .pup => motionOf(&k_breathe, 3000),
            .leo => motionOf(&k_proud, 4800),
            .cubby => null,
        },
        .thinking => switch (look) {
            .sprout => motionOf(&k_tilt, 3000),
            .moss => motionOf(&k_lean, 5000),
            .wren => motionOf(&k_cock, 2600),
            .cap => motionOf(&k_tilt, 3200),
            .bloom => motionOf(&k_tilt, 3600),
            .bolt => .{ .keys = &k_scan, .dur_ms = 2000, .ease = .steps4 },
            .pup => motionOf(&k_dogtilt, 3000),
            .leo => motionOf(&k_look, 4400),
            .cubby => motionOf(&k_tilt, 2800),
        },
        .working => switch (look) {
            .sprout => motionOf(&k_shimmy, 600),
            .moss => motionOf(&k_heavy, 2800),
            .wren => motionOf(&k_hop, 700),
            .cap => motionOf(&k_squash, 700),
            .bloom => motionOf(&k_breeze, 2200),
            .bolt => motionOf(&k_roll, 1600),
            .pup => motionOf(&k_patter, 360),
            .leo => motionOf(&k_proud, 2400),
            .cubby => null,
        },
        .done => switch (look) {
            .sprout => motionOf(&k_pop, 1600),
            .moss => motionOf(&k_nod, 2600),
            .wren => .{ .keys = &k_hop2, .dur_ms = 1600, .ease = .ease_out },
            .cap => motionOf(&k_squash, 1300),
            .bloom => motionOf(&k_swell, 1800),
            .bolt => motionOf(&k_wiggle, 900),
            .pup => motionOf(&k_jump, 1000),
            .leo => motionOf(&k_chin, 2400),
            .cubby => motionOf(&k_flip, 1400),
        },
    };
}

/// Part animation for a state, or null when the part rests (blocked always rests).
fn partMotion(anim: data.Anim, state: State) ?Motion {
    if (state == .blocked) return null;
    return switch (anim) {
        .none, .cap_bob, .cubby_flow => null,
        .wag => motionOf(&v_wag, if (state == .working or state == .done) 450 else 1600),
        .flap_l => if (state == .working) motionOf(&v_flap_l, 500) else null,
        .flap_r => if (state == .working) motionOf(&v_flap_r, 500) else null,
        // toolR runs `reverse`; the keyframes are symmetric, so it matches toolL.
        .tool_l, .tool_r => if (state == .working) motionOf(&v_tool, 600) else null,
        .sprout_leaves => switch (state) {
            .idle, .thinking => motionOf(&v_sway, 3200),
            .working, .done => motionOf(&v_sway, 700),
            else => null,
        },
        .cubby_hover => motionOf(&v_hover, if (state == .working) 1000 else 2600),
        .cubby_wave => if (state == .waiting) motionOf(&v_wave, 1000) else null,
        .moss_glow => if (state == .working) motionOf(&v_glow, 1100) else null,
        .bloom_petals => if (state == .working) .{ .keys = &v_spin, .dur_ms = 6000, .ease = .linear } else null,
    };
}

/// Samples `motion` at `time_ms` (all animations share one epoch, as on a freshly loaded page).
fn sample(motion: Motion, time_ms: i64) Frame {
    const local = time_ms - motion.delay_ms;
    const phase = @as(f32, @floatFromInt(@mod(local, motion.dur_ms))) / @as(f32, @floatFromInt(motion.dur_ms));
    const keys = motion.keys;
    var i: usize = 0;
    while (i + 2 < keys.len and phase >= keys[i + 1].at) : (i += 1) {}
    const a = keys[i];
    const b = keys[@min(i + 1, keys.len - 1)];
    const span = b.at - a.at;
    const raw = if (span > 0) std.math.clamp((phase - a.at) / span, 0, 1) else 0;
    const t = ease(motion.ease, raw);
    return .{
        .tx = lerp(a.tx, b.tx, t),
        .ty = lerp(a.ty, b.ty, t),
        .rot = lerp(a.rot, b.rot, t),
        .sx = lerp(a.sx, b.sx, t),
        .sy = lerp(a.sy, b.sy, t),
        .opacity = lerp(a.opacity, b.opacity, t),
    };
}

fn lerp(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

fn ease(kind: Ease, x: f32) f32 {
    return switch (kind) {
        .linear => x,
        .steps4 => @floor(x * 4) / 4,
        .ease => cubicBezier(0.25, 0.1, 0.25, 1, x),
        .ease_in_out => cubicBezier(0.42, 0, 0.58, 1, x),
        .ease_out => cubicBezier(0, 0, 0.58, 1, x),
    };
}

/// CSS cubic-bezier timing: solves x(t) = `x` by bisection, returns y(t).
fn cubicBezier(x1: f32, y1: f32, x2: f32, y2: f32, x: f32) f32 {
    if (x <= 0) return 0;
    if (x >= 1) return 1;
    var lo: f32 = 0;
    var hi: f32 = 1;
    var t: f32 = x;
    for (0..24) |_| {
        const cx = bez(x1, x2, t);
        if (@abs(cx - x) < 1e-5) break;
        if (cx < x) lo = t else hi = t;
        t = (lo + hi) * 0.5;
    }
    return bez(y1, y2, t);
}

fn bez(p1: f32, p2: f32, t: f32) f32 {
    const mt = 1 - t;
    return 3 * mt * mt * t * p1 + 3 * mt * t * t * p2 + t * t * t;
}

fn frameMatrix(f: Frame, unit_x: f32, unit_y: f32) vector.Affine {
    return vector.Affine.translate(f.tx * unit_x, f.ty * unit_y)
        .mul(vector.Affine.rotate(std.math.degreesToRadians(f.rot)))
        .mul(vector.Affine.scale(f.sx, f.sy));
}

// ---- avatar description and rendering ---------------------------------------

pub const Avatar = struct {
    look: Look = .cubby,
    shape: Shape = .cube,
    color: ColorChoice = .auto,
    state: State = .idle,
    /// The global `companions.match_theme_colors` preference.
    match_theme_colors: bool = true,
};

pub const Options = struct {
    clip: ?palette.Rect = null,
    /// The mockup's status cue: a badge for blocked (!), done (check) and waiting (dot), and
    /// blinking thought dots while thinking.
    status_badge: bool = true,
};

fn displayList(look: Look, shape: Shape, pose: Pose) []const data.Op {
    const p = @intFromEnum(pose);
    if (look == .cubby and shape != .cube) return data.cubby_shapes[@intFromEnum(shape) - 1][p];
    return data.looks[@intFromEnum(look)][p];
}

/// True when the avatar moves in this state (drives redraw scheduling and cache reuse).
pub fn isAnimated(avatar: Avatar, reduce_motion: bool, status_badge: bool) bool {
    if (reduce_motion or avatar.state == .blocked) return false;
    if (status_badge and avatar.state == .thinking) return true;
    if (lookMotion(avatar.look, avatar.state) != null) return true;
    for (displayList(avatar.look, avatar.shape, avatar.state.pose())) |op| {
        const anim = switch (op) {
            .push => |g| g.anim,
            .fill => |f| f.anim,
            .stroke => |s| s.anim,
            .pop => continue,
        };
        if (anim == .cubby_flow and avatar.state == .working) return true;
        if (partMotion(anim, avatar.state) != null) return true;
    }
    return false;
}

/// Rasterizes the avatar into `canvas`, fitted into `box` (canvas pixels) like the mockup's
/// `<svg viewBox>` in its `.ava` box. Pure apart from the canvas; used by `drawAvatar` and tests.
pub fn render(
    canvas: *vector.Canvas,
    gpa: std.mem.Allocator,
    box: palette.Rect,
    avatar: Avatar,
    colors: ThemeColors,
    time_ms: i64,
    reduce_motion: bool,
    status_badge: bool,
) !void {
    const poles = resolvePoles(avatar.look, avatar.color, avatar.match_theme_colors, colors);
    var palette_colors: [data.colors.len][4]f32 = undefined;
    evalColors(poles, &palette_colors);

    const vb = data.view_boxes[@intFromEnum(avatar.look)];
    const fit = @min(box.w / vb[2], box.h / vb[3]);
    const view = vector.Affine.translate(box.x + (box.w - vb[2] * fit) * 0.5 - vb[0] * fit, box.y + (box.h - vb[3] * fit) * 0.5 - vb[1] * fit)
        .mul(vector.Affine.scale(fit, fit));
    const still = reduce_motion or avatar.state == .blocked;
    var root = view;
    if (!still) {
        if (lookMotion(avatar.look, avatar.state)) |motion| {
            // transform-origin: 50% 96% of the box; percentages are of the box size.
            const outer = frameMatrix(sample(motion, time_ms), box.w, box.h).around(box.x + box.w * 0.5, box.y + box.h * 0.96);
            root = outer.mul(view);
        }
    }

    var stack: [32]vector.Affine = undefined;
    var layered: [32]?f32 = undefined;
    var depth: usize = 0;
    var xf = root;
    for (displayList(avatar.look, avatar.shape, avatar.state.pose())) |op| {
        switch (op) {
            .push => |g| {
                if (depth >= stack.len) return error.ArtTooDeep;
                stack[depth] = xf;
                layered[depth] = null;
                xf = xf.mul(vector.Affine.fromArray(data.matrices[g.matrix]));
                if (!still) if (partMotion(g.anim, avatar.state)) |motion| {
                    const f = sample(motion, time_ms);
                    xf = xf.mul(frameMatrix(f, 1, 1).around(g.ox, g.oy));
                    if (f.opacity < 0.999) {
                        try canvas.pushLayer(gpa);
                        layered[depth] = f.opacity;
                    }
                };
                depth += 1;
            },
            .pop => {
                if (depth == 0) return error.UnbalancedArt;
                depth -= 1;
                xf = stack[depth];
                if (layered[depth]) |opacity| canvas.popLayer(gpa, opacity);
            },
            .fill => |f| {
                if (f.anim == .cubby_flow and avatar.state != .working) continue;
                try canvas.fill(gpa, pathAt(f.path), xf, palette_colors[f.color]);
            },
            .stroke => |s| {
                // The data-flow dashes only show while working (CSS opacity 0 otherwise).
                if (s.anim == .cubby_flow and avatar.state != .working) continue;
                var dash: ?vector.Dash = null;
                if (s.dash_on > 0) {
                    const offset: f32 = if (s.anim == .cubby_flow and !still) blk: {
                        const phase = @as(f32, @floatFromInt(@mod(time_ms, 800))) / 800.0;
                        break :blk -4.6 * phase;
                    } else 0;
                    // SVG dashoffset shifts the pattern backward along the path.
                    dash = .{ .on = s.dash_on, .off = s.dash_off, .offset = -offset };
                }
                try canvas.stroke(gpa, pathAt(s.path), xf, s.width, palette_colors[s.color], dash);
            },
        }
    }
    if (status_badge) try renderStatus(canvas, gpa, box, avatar.state, colors, time_ms, reduce_motion);
}

fn pathAt(index: u16) vector.Path {
    const ref = data.paths[index];
    return .{ .verbs = data.verbs[ref[0]..][0..ref[1]], .coords = data.coords[ref[2]..] };
}

const circle_verbs = "MCCCCZ";

fn circlePath(buf: *[26]f32, cx: f32, cy: f32, r: f32) vector.Path {
    const k = r * 0.5522847498;
    buf.* = .{ cx + r, cy, cx + r, cy + k, cx + k, cy + r, cx, cy + r, cx - k, cy + r, cx - r, cy + k, cx - r, cy, cx - r, cy - k, cx - k, cy - r, cx, cy - r, cx + k, cy - r, cx + r, cy - k, cx + r, cy };
    return .{ .verbs = circle_verbs, .coords = buf };
}

/// The mockup's `.bdg` (bottom right, theme-coloured, ringed in the background colour) and the
/// thinking dots (top right, blinking).
fn renderStatus(canvas: *vector.Canvas, gpa: std.mem.Allocator, box: palette.Rect, state: State, colors: ThemeColors, time_ms: i64, reduce_motion: bool) !void {
    const size = @min(box.w, box.h);
    var buf: [26]f32 = undefined;
    const glyph: [4]f32 = .{ 17.0 / 255.0, 17.0 / 255.0, 17.0 / 255.0, 1 };
    if (state == .thinking) {
        const d = @max(size * 0.075, 2.0);
        const gap = d * 0.5;
        const right = box.x + box.w + size * 0.1;
        const top = box.y - size * 0.067;
        for (0..3) |i| {
            const fi: f32 = @floatFromInt(i);
            const cx = right - (2 - fi) * (d + gap) - d * 0.5;
            const opacity: f32 = if (reduce_motion) 1 else sample(.{ .keys = &v_blink, .dur_ms = 1200, .ease = .ease, .delay_ms = @as(i64, @intCast(i)) * 200 }, time_ms).opacity;
            var c = colors.text_muted;
            c[3] *= opacity;
            try canvas.fill(gpa, circlePath(&buf, cx, top + d * 0.5, d * 0.5), .identity, c);
        }
        return;
    }
    const fill = switch (state) {
        .blocked => colors.danger,
        .done => colors.accent,
        .waiting => colors.warning,
        else => return,
    };
    const r = @max(size * 0.36, 12.0) * 0.5;
    // CSS: a 2px background ring, 3px/2px past the box's right/bottom edge (at the 60px design size).
    const ring = std.math.clamp(size / 30.0, 1.0, 2.5);
    const cx = box.x + box.w + @min(size * 0.05, 4.0) - r;
    const cy = box.y + box.h + @min(size * 0.033, 3.0) - r;
    try canvas.fill(gpa, circlePath(&buf, cx, cy, r + ring), .identity, colors.background);
    try canvas.fill(gpa, circlePath(&buf, cx, cy, r), .identity, fill);
    switch (state) {
        .blocked => {
            try canvas.stroke(gpa, .{ .verbs = "ML", .coords = &.{ cx, cy - r * 0.48, cx, cy + r * 0.12 } }, .identity, r * 0.24, glyph, null);
            try canvas.fill(gpa, circlePath(&buf, cx, cy + r * 0.48, r * 0.14), .identity, glyph);
        },
        .done => try canvas.stroke(gpa, .{ .verbs = "MLL", .coords = &.{ cx - r * 0.42, cy + r * 0.02, cx - r * 0.12, cy + r * 0.32, cx + r * 0.42, cy - r * 0.3 } }, .identity, r * 0.22, glyph, null),
        else => try canvas.fill(gpa, circlePath(&buf, cx, cy, r * 0.22), .identity, glyph),
    }
}

// ---- texture cache and drawing ------------------------------------------------

/// Texture upload/release hooks (AppState in the app, a fake in tests).
pub const Host = struct {
    context: ?*anyopaque,
    upload: *const fn (context: ?*anyopaque, width: u32, height: u32, rgba: []const u8) ?u32,
    release: *const fn (context: ?*anyopaque, texture_id: u32) void,

    fn forState(state: *runtime.AppState) Host {
        return .{ .context = state, .upload = stateUpload, .release = stateRelease };
    }

    fn stateUpload(context: ?*anyopaque, width: u32, height: u32, rgba: []const u8) ?u32 {
        const state: *runtime.AppState = @ptrCast(@alignCast(context.?));
        const texture = state.uploadRgbaTexture(width, height, rgba) orelse return null;
        if (!texture.valid or texture.texture_id == 0) return null;
        return texture.texture_id;
    }

    fn stateRelease(context: ?*anyopaque, texture_id: u32) void {
        const state: *runtime.AppState = @ptrCast(@alignCast(context.?));
        state.releaseTexture(texture_id);
    }
};

/// Animation frames step at the main loop's ~30fps pip tier.
const FRAME_MS: i64 = 33;
/// The art overhangs its box (leaves, tails, hops, badges): the texture adds this much per side.
const PAD_RATIO: f32 = 0.25;
const MAX_BOX_PX: f32 = 512;
/// How long after the last animated draw `animationActive` keeps frames coming.
const ANIMATION_GRACE_MS: i64 = 250;

const Entry = struct {
    identity: u64 = 0,
    frame: i64 = 0,
    texture: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    last_ms: i64 = std.math.minInt(i64),
};

const Retired = struct { texture: u32, at_ms: i64 };

const Cache = struct {
    entries: [24]Entry = [_]Entry{.{}} ** 24,
    /// Replaced textures stay alive until a later frame, since this frame's batch may use them.
    retired: [32]Retired = undefined,
    retired_len: usize = 0,
    canvas: ?vector.Canvas = null,
    rgba: std.ArrayList(u8) = .empty,
    last_animated_ms: i64 = std.math.minInt(i64) / 2,

    fn retire(self: *Cache, host: Host, texture: u32, now_ms: i64) void {
        if (texture == 0) return;
        if (self.retired_len == self.retired.len) {
            host.release(host.context, self.retired[0].texture);
            std.mem.copyForwards(Retired, self.retired[0 .. self.retired_len - 1], self.retired[1..self.retired_len]);
            self.retired_len -= 1;
        }
        self.retired[self.retired_len] = .{ .texture = texture, .at_ms = now_ms };
        self.retired_len += 1;
    }

    fn collect(self: *Cache, host: Host, now_ms: i64) void {
        var w: usize = 0;
        for (self.retired[0..self.retired_len]) |item| {
            if (item.at_ms < now_ms) host.release(host.context, item.texture) else {
                self.retired[w] = item;
                w += 1;
            }
        }
        self.retired_len = w;
    }

    fn deinit(self: *Cache, gpa: std.mem.Allocator, host: ?Host) void {
        if (host) |h| {
            for (&self.entries) |*e| if (e.texture != 0) h.release(h.context, e.texture);
            for (self.retired[0..self.retired_len]) |item| h.release(h.context, item.texture);
        }
        if (self.canvas) |*c| c.deinit(gpa);
        self.rgba.deinit(gpa);
        self.* = .{};
    }
};

var cache: Cache = .{};

/// True while an animated avatar was drawn within the last few frames (`now_ms` on the same
/// monotonic clock as `drawAvatar`'s `time_ms`). Use it to keep continuous frames scheduled.
pub fn animationActive(now_ms: i64) bool {
    return now_ms - cache.last_animated_ms <= ANIMATION_GRACE_MS;
}

/// Releases every cached avatar texture and scratch buffer (window teardown).
pub fn releaseAll(state: *runtime.AppState) void {
    cache.deinit(state.allocator, Host.forState(state));
}

/// Queues `avatar` into `state.palette_overlay_batch`, fitted into `rect` (device pixels).
pub fn drawAvatar(state: *runtime.AppState, rect: palette.Rect, avatar: Avatar, colors: ThemeColors, time_ms: i64, reduce_motion: bool) void {
    drawAvatarOptions(state, rect, avatar, colors, time_ms, reduce_motion, .{});
}

pub fn drawAvatarOptions(state: *runtime.AppState, rect: palette.Rect, avatar: Avatar, colors: ThemeColors, time_ms: i64, reduce_motion: bool, options: Options) void {
    const placed = prepare(&cache, Host.forState(state), state.allocator, rect, avatar, colors, time_ms, reduce_motion, options.status_badge) catch |err| {
        log.warn("failed to draw companion avatar: {s}", .{@errorName(err)});
        return;
    } orelse return;
    state.palette_overlay_batch.image(state.allocator, placed.rect, palette.TextureId.init(placed.texture), .{ .x = 0, .y = 0, .w = 1, .h = 1 }, palette.Color.white, options.clip) catch |err| {
        log.warn("failed to queue companion avatar: {s}", .{@errorName(err)});
    };
}

const Placed = struct { rect: palette.Rect, texture: u32 };

/// Snaps the box to whole device pixels, then returns a cached texture for this avatar and
/// animation frame, rasterizing and uploading only when it changed.
fn prepare(c: *Cache, host: Host, gpa: std.mem.Allocator, rect: palette.Rect, avatar: Avatar, colors: ThemeColors, time_ms: i64, reduce_motion: bool, status_badge: bool) !?Placed {
    const x0 = @round(rect.x);
    const y0 = @round(rect.y);
    const bw = @min(@round(rect.x + rect.w) - x0, MAX_BOX_PX);
    const bh = @min(@round(rect.y + rect.h) - y0, MAX_BOX_PX);
    if (!(bw >= 1 and bh >= 1)) return null;
    const pad = @ceil(@max(bw, bh) * PAD_RATIO);
    const width: u32 = @intFromFloat(bw + pad * 2);
    const height: u32 = @intFromFloat(bh + pad * 2);
    const placed_rect: palette.Rect = .{ .x = x0 - pad, .y = y0 - pad, .w = @floatFromInt(width), .h = @floatFromInt(height) };

    c.collect(host, time_ms);
    const animated = isAnimated(avatar, reduce_motion, status_badge);
    if (animated) c.last_animated_ms = time_ms;
    const frame: i64 = if (animated) @divFloor(time_ms, FRAME_MS) else 0;
    const identity = identityHash(avatar, colors, bw, bh, reduce_motion, status_badge);

    var slot: ?*Entry = null;
    for (&c.entries) |*e| if (e.texture != 0 and e.identity == identity) {
        slot = e;
        break;
    };
    if (slot) |e| if (e.frame == frame) {
        e.last_ms = time_ms;
        return .{ .rect = placed_rect, .texture = e.texture };
    };
    if (slot == null) {
        // Least recently used, never one already drawn this frame (its texture is in the batch).
        for (&c.entries) |*e| {
            if (e.texture != 0 and e.last_ms >= time_ms) continue;
            if (slot == null or e.last_ms < slot.?.last_ms) slot = e;
        }
    }
    const e = slot orelse return null;

    // Rasterize at the frame's start time so every frame in a quantum looks the same.
    if (c.canvas) |*canvas| {
        if (canvas.width != width or canvas.height != height) {
            canvas.deinit(gpa);
            c.canvas = null;
        }
    }
    if (c.canvas == null) c.canvas = try vector.Canvas.init(gpa, width, height);
    const canvas = &c.canvas.?;
    canvas.clear();
    try render(canvas, gpa, .{ .x = pad, .y = pad, .w = bw, .h = bh }, avatar, colors, frame * FRAME_MS, reduce_motion, status_badge);
    try c.rgba.resize(gpa, @as(usize, width) * height * 4);
    canvas.toRgba8(c.rgba.items);
    const texture = host.upload(host.context, width, height, c.rgba.items) orelse return null;
    c.retire(host, e.texture, time_ms);
    e.* = .{ .identity = identity, .frame = frame, .texture = texture, .width = width, .height = height, .last_ms = time_ms };
    return .{ .rect = placed_rect, .texture = texture };
}

fn identityHash(avatar: Avatar, colors: ThemeColors, bw: f32, bh: f32, reduce_motion: bool, status_badge: bool) u64 {
    var h = std.hash.Wyhash.init(0x636f6d70);
    h.update(&.{ @intFromEnum(avatar.look), @intFromEnum(avatar.shape), @intFromEnum(avatar.state), @intFromBool(avatar.match_theme_colors), @intFromBool(reduce_motion), @intFromBool(status_badge) });
    switch (avatar.color) {
        .auto => h.update("a"),
        .original => h.update("o"),
        .custom => |rgb| h.update(&rgb),
    }
    h.update(std.mem.asBytes(&colors));
    h.update(std.mem.asBytes(&[2]f32{ bw, bh }));
    return h.final();
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

const legacy_theme: ThemeColors = .{
    .background = hex(0x0d1213),
    .text = hex(0xf0f0f5),
    .text_muted = hex(0xb9bbc3),
    .panel_muted = hex(0x38393e),
    .border = hex(0x375846),
    .accent = hex(0x50c878),
    .warning = hex(0xfbbf24),
    .danger = hex(0xff6464),
    .light = false,
};

const verde_light_theme: ThemeColors = .{
    .background = hex(0xedf1ef),
    .text = hex(0x0f1715),
    .text_muted = hex(0x3b4743),
    .panel_muted = hex(0xdce2df),
    .border = hex(0xa6d4b8),
    .accent = hex(0x15803d),
    .warning = hex(0xb45309),
    .danger = hex(0xc4302b),
    .light = true,
};

fn expectColor(expected: [4]f32, actual: [4]f32) !void {
    for (0..4) |i| try testing.expectApproxEqAbs(expected[i], actual[i], 0.002);
}

test "companion art drawing API compiles against AppState" {
    // Forces semantic analysis of the AppState texture path (nothing else references it in tests).
    _ = &drawAvatar;
    _ = &drawAvatarOptions;
    _ = &releaseAll;
}

test "companion art parsers fall back to the contract defaults" {
    try testing.expectEqual(Look.leo, parseLook("leo"));
    try testing.expectEqual(Look.cubby, parseLook("vireo"));
    try testing.expectEqual(Look.cubby, parseLook(""));
    try testing.expectEqual(Shape.house, parseShape("house"));
    try testing.expectEqual(Shape.cube, parseShape("pentagon"));
    try testing.expectEqual(State.blocked, parseState("blocked"));
    try testing.expectEqual(State.idle, parseState("sleeping"));
    try testing.expectEqual(ColorChoice.auto, parseColor("auto"));
    try testing.expectEqual(ColorChoice.original, parseColor("original"));
    try testing.expectEqual(ColorChoice{ .custom = .{ 0x12, 0xab, 0xef } }, parseColor("#12abef"));
    try testing.expectEqual(ColorChoice{ .custom = .{ 0x12, 0xab, 0xef } }, parseColor("#12ABEF"));
    try testing.expectEqual(ColorChoice.auto, parseColor("#12abe"));
    try testing.expectEqual(ColorChoice.auto, parseColor("#12abeg"));
    try testing.expectEqual(ColorChoice.auto, parseColor("red"));
    // Contract order: Cubby first; shapes in picker order.
    try testing.expectEqual(@as(usize, 9), std.enums.values(Look).len);
    try testing.expectEqual(@as(usize, 14), std.enums.values(Shape).len);
    try testing.expectEqualStrings("Pentagon", Shape.house.label());
    try testing.expectEqual(@as(usize, 13), data.cubby_shapes.len);
}

test "companion art poles follow themes.js and flip on light themes" {
    const dark = themePoles(legacy_theme);
    try expectColor(legacy_theme.background, dark.get(.dark));
    try expectColor(legacy_theme.text, dark.get(.light));
    try expectColor(legacy_theme.panel_muted, dark.get(.muted));
    try expectColor(legacy_theme.border, dark.get(.border));

    const light = themePoles(verde_light_theme);
    // --cmp-dark = mix(text, #000, .25); --cmp-light = #fff; --cmp-muted = mix(text, bg, .55);
    // --cmp-border = mix(accent, text, .5).
    try expectColor(.{ 0x0f * 0.75 / 255.0, 0x17 * 0.75 / 255.0, 0x15 * 0.75 / 255.0, 1 }, light.get(.dark));
    try expectColor(.{ 1, 1, 1, 1 }, light.get(.light));
    try expectColor(mixRgb(verde_light_theme.text, verde_light_theme.background, 0.55), light.get(.muted));
    try expectColor(mixRgb(verde_light_theme.accent, verde_light_theme.text, 0.5), light.get(.border));
    try expectColor(verde_light_theme.accent, light.get(.accent));
    // Light poles stay lighter than dark poles, so the art keeps its structure.
    try testing.expect(light.get(.light)[0] > light.get(.dark)[0]);
}

test "companion art colour choices resolve per avatar" {
    const original = resolvePoles(.moss, .original, true, verde_light_theme);
    try expectColor(hex(0x50c878), original.get(.accent));
    try expectColor(hex(0x0d1213), original.get(.dark));
    // match_theme_colors=false: auto renders as original.
    try testing.expectEqual(original_poles, resolvePoles(.pup, .auto, false, verde_light_theme));
    try testing.expectEqual(themePoles(verde_light_theme), resolvePoles(.pup, .auto, true, verde_light_theme));
    // A hex pins only the look's key role.
    const pinned = resolvePoles(.cap, .{ .custom = .{ 0, 0, 255 } }, true, legacy_theme);
    try expectColor(.{ 0, 0, 1, 1 }, pinned.get(.danger));
    try expectColor(legacy_theme.accent, pinned.get(.accent));
    try expectColor(.{ 0, 0, 1, 1 }, resolvePoles(.leo, .{ .custom = .{ 0, 0, 255 } }, true, legacy_theme).get(.warning));
    try expectColor(.{ 0, 0, 1, 1 }, resolvePoles(.wren, .{ .custom = .{ 0, 0, 255 } }, false, legacy_theme).get(.accent));
}

test "companion art color-mix matches CSS premultiplied interpolation" {
    const white: [4]f32 = .{ 1, 1, 1, 1 };
    const clear: [4]f32 = .{ 0, 0, 0, 0 };
    // alpha('#fff', 34) = color-mix(#fff 34%, transparent): white at 34%.
    try expectColor(.{ 1, 1, 1, 0.34 }, colorMix(white, clear, 0.34));
    try expectColor(.{ 0.5, 0.5, 0.5, 1 }, colorMix(white, .{ 0, 0, 0, 1 }, 0.5));
    // Mixing a translucent colour with an opaque one weights by alpha.
    try expectColor(.{ 1.0 / 3.0, 0, 2.0 / 3.0, 0.75 }, colorMix(.{ 1, 0, 0, 0.5 }, .{ 0, 0, 1, 1 }, 0.5));
}

test "companion art motion samples the CSS keyframes" {
    const hover = partMotion(.cubby_hover, .idle).?;
    try testing.expectApproxEqAbs(@as(f32, -1.2), sample(hover, 1300).ty, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0), sample(hover, 0).ty, 1e-4);
    // Blocked is always still; waiting only waves.
    for (std.enums.values(data.Anim)) |anim| try testing.expect(partMotion(anim, .blocked) == null);
    try testing.expect(partMotion(.cubby_wave, .waiting) != null);
    try testing.expect(partMotion(.flap_l, .idle) == null);
    // steps(4): Bolt's scan holds discrete angles.
    const scan = lookMotion(.bolt, .thinking).?;
    try testing.expectApproxEqAbs(@as(f32, -3), sample(scan, 100).rot, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, -1.5), sample(scan, 300).rot, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.5), ease(.ease_in_out, 0.5), 1e-3);

    try testing.expect(isAnimated(.{ .look = .cubby }, false, true));
    try testing.expect(!isAnimated(.{ .look = .cubby }, true, true));
    try testing.expect(!isAnimated(.{ .look = .pup, .state = .blocked }, false, true));
    try testing.expect(!isAnimated(.{ .look = .moss, .state = .waiting }, false, true));
    try testing.expect(isAnimated(.{ .look = .pup, .state = .waiting }, false, true));
    try testing.expect(isAnimated(.{ .look = .sprout, .state = .waiting }, false, true));
}

fn coverageSum(canvas: *const vector.Canvas) f32 {
    var sum: f32 = 0;
    var i: usize = 3;
    while (i < canvas.pixels.len) : (i += 4) sum += canvas.pixels[i];
    return sum;
}

test "companion art draws every look, shape and state" {
    const gpa = testing.allocator;
    var canvas = try vector.Canvas.init(gpa, 40, 40);
    defer canvas.deinit(gpa);
    for (std.enums.values(Look)) |look| {
        for (std.enums.values(State)) |state| {
            for ([_]i64{ 0, 517, 1733 }) |time_ms| {
                canvas.clear();
                try render(&canvas, gpa, .{ .x = 8, .y = 8, .w = 24, .h = 24 }, .{ .look = look, .state = state }, legacy_theme, time_ms, false, true);
                // The art covers a good share of its box.
                try testing.expect(coverageSum(&canvas) > 24 * 24 * 0.3);
            }
        }
    }
    for (std.enums.values(Shape)) |shape| {
        for (std.enums.values(State)) |state| {
            canvas.clear();
            try render(&canvas, gpa, .{ .x = 8, .y = 8, .w = 24, .h = 24 }, .{ .shape = shape, .state = state, .color = .original }, verde_light_theme, 400, true, false);
            try testing.expect(coverageSum(&canvas) > 24 * 24 * 0.3);
        }
    }
}

const FakeHost = struct {
    next: u32 = 1,
    live: u32 = 0,
    uploads: u32 = 0,

    fn host(self: *FakeHost) Host {
        return .{ .context = self, .upload = upload, .release = release };
    }

    fn upload(context: ?*anyopaque, width: u32, height: u32, rgba: []const u8) ?u32 {
        const self: *FakeHost = @ptrCast(@alignCast(context.?));
        std.debug.assert(rgba.len == @as(usize, width) * height * 4);
        self.uploads += 1;
        self.live += 1;
        self.next += 1;
        return self.next;
    }

    fn release(context: ?*anyopaque, texture_id: u32) void {
        const self: *FakeHost = @ptrCast(@alignCast(context.?));
        std.debug.assert(texture_id != 0);
        self.live -= 1;
    }
};

test "companion art caches static avatars and re-rasterizes animation frames" {
    const gpa = testing.allocator;
    var fake: FakeHost = .{};
    var c: Cache = .{};
    defer c.deinit(gpa, fake.host());
    const rect: palette.Rect = .{ .x = 10.4, .y = 20.6, .w = 23.6, .h = 24 };

    // Static (blocked) avatar: one upload, reused across frames; box snapped to whole pixels.
    const blocked: Avatar = .{ .look = .moss, .state = .blocked };
    const first = (try prepare(&c, fake.host(), gpa, rect, blocked, legacy_theme, 1000, false, true)).?;
    _ = try prepare(&c, fake.host(), gpa, rect, blocked, legacy_theme, 1100, false, true);
    try testing.expectEqual(@as(u32, 1), fake.uploads);
    try testing.expectEqual(@as(f32, 10 - 6), first.rect.x);
    try testing.expectEqual(@as(f32, 36), first.rect.w);

    // Animated avatar: a new texture per ~30fps frame; the old one is released a frame later.
    const working: Avatar = .{ .look = .cubby, .state = .working };
    _ = try prepare(&c, fake.host(), gpa, rect, working, legacy_theme, 2000, false, true);
    _ = try prepare(&c, fake.host(), gpa, rect, working, legacy_theme, 2010, false, true);
    try testing.expectEqual(@as(u32, 2), fake.uploads);
    _ = try prepare(&c, fake.host(), gpa, rect, working, legacy_theme, 2040, false, true);
    try testing.expectEqual(@as(u32, 3), fake.uploads);
    try testing.expectEqual(@as(u32, 3), fake.live);
    _ = try prepare(&c, fake.host(), gpa, rect, working, legacy_theme, 2080, false, true);
    try testing.expectEqual(@as(u32, 3), fake.live);
    try testing.expectEqual(@as(i64, 2080), c.last_animated_ms);
}

// Writes `/tmp/verde-companion-art-<size>.png` contact sheets (every look x state, then every
// Cubby shape, on the Verde Legacy and Verde Light backgrounds) when
// VERDE_COMPANION_ART_PNG=1. Used to compare against the mockup by eye.
test "companion art contact sheet (opt-in PNG)" {
    const want = std.c.getenv("VERDE_COMPANION_ART_PNG") orelse return;
    if (want[0] != '1') return;
    const gpa = testing.allocator;
    for ([_]f32{ 24, 60, 160 }) |size| {
        const cell = size * 1.6;
        const cols: usize = 6 * 2 + 1;
        const rows: usize = 9 + 3;
        const width: u32 = @intFromFloat(cell * @as(f32, @floatFromInt(cols)));
        const height: u32 = @intFromFloat(cell * @as(f32, @floatFromInt(rows)));
        var canvas = try vector.Canvas.init(gpa, width, height);
        defer canvas.deinit(gpa);
        const half = cell * 6.5;
        try canvas.fill(gpa, .{ .verbs = "MLLLZ", .coords = &.{ 0, 0, half, 0, half, @floatFromInt(height), 0, @floatFromInt(height) } }, .identity, legacy_theme.background);
        try canvas.fill(gpa, .{ .verbs = "MLLLZ", .coords = &.{ half, 0, @floatFromInt(width), 0, @floatFromInt(width), @floatFromInt(height), half, @floatFromInt(height) } }, .identity, verde_light_theme.background);
        for (std.enums.values(Look), 0..) |look, row| {
            for (std.enums.values(State), 0..) |state, col| {
                for ([_]ThemeColors{ legacy_theme, verde_light_theme }, 0..) |colors, side| {
                    const x = (@as(f32, @floatFromInt(col)) + 0.3 + @as(f32, @floatFromInt(side)) * 6.5) * cell;
                    const y = (@as(f32, @floatFromInt(row)) + 0.3) * cell;
                    try render(&canvas, gpa, .{ .x = @round(x), .y = @round(y), .w = size, .h = size }, .{ .look = look, .state = state }, colors, 0, true, true);
                }
            }
        }
        for (std.enums.values(Shape)[1..], 0..) |shape, index| {
            const x = (@as(f32, @floatFromInt(index % 6)) + 0.3 + @as(f32, @floatFromInt(index / 6 % 2)) * 0) * cell;
            const y = (@as(f32, @floatFromInt(9 + index / 6)) + 0.3) * cell;
            try render(&canvas, gpa, .{ .x = @round(x), .y = @round(y), .w = size, .h = size }, .{ .shape = shape }, legacy_theme, 0, true, false);
            try render(&canvas, gpa, .{ .x = @round(x + half), .y = @round(y), .w = size, .h = size }, .{ .shape = shape }, verde_light_theme, 0, true, false);
        }
        const rgba = try gpa.alloc(u8, @as(usize, width) * height * 4);
        defer gpa.free(rgba);
        canvas.toRgba8(rgba);
        const png = try palette.gpu.png.encode(gpa, width, height, rgba);
        defer gpa.free(png);
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrintZ(&name_buf, "/tmp/verde-companion-art-{d}.png", .{@as(u32, @intFromFloat(size))});
        const file = std.c.fopen(name.ptr, "wb") orelse return error.CannotWritePng;
        defer _ = std.c.fclose(file);
        _ = std.c.fwrite(png.ptr, 1, png.len, file);
    }
}
