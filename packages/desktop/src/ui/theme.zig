//! Shared native UI theme tokens and helpers.

const std = @import("std");
const builtin = @import("builtin");
const colors = @import("colors.zig");
const rgba = colors.rgba;
const rgb = colors.rgb;

const log = std.log.scoped(.ui_theme);

pub const DEFAULT_FONT_SIZE: f32 = 24.0;
pub const RESPONSIVE_BASE_FONT_SIZE: f32 = 22.0;
pub const MOTION_FAST_MS: i64 = 120;
pub const MOTION_BASE_MS: i64 = 180;
pub const MOTION_REDUCED_MS: i64 = 80;
/// Slow, low-distraction cadence shared by live-work indicators.
pub const ACTIVITY_PULSE_PERIOD_NS: i128 = 1_600_000_000;

pub const ThemeColors = struct {
    background: [4]f32 = colors.CHAT_BLACK,
    panel: [4]f32 = colors.BLACK_SECONDARY,
    panel_alt: [4]f32 = rgba(40, 41, 46, 255),
    panel_muted: [4]f32 = rgba(56, 57, 62, 255),
    text: [4]f32 = rgba(240, 240, 245, 255),
    text_muted: [4]f32 = rgba(185, 187, 195, 255),
    text_subtle: [4]f32 = rgba(120, 122, 135, 255),
    accent: [4]f32 = rgb(0x50, 0xc8, 0x78),
    accent_dim: [4]f32 = rgba(124, 221, 94, 48),
    border: [4]f32 = rgb(0x37, 0x58, 0x46),
    border_muted: [4]f32 = colors.DARK_BLUE,
    warning: [4]f32 = rgb(0xfb, 0xbf, 0x24),
    diff_add: [4]f32 = rgba(52, 224, 148, 255),
    diff_remove: [4]f32 = rgba(255, 100, 100, 255),
    selection: [4]f32 = rgba(88, 166, 255, 255),
};

/// Where the base palette comes from. `auto` follows the OS light/dark
/// appearance; `omarchy` reads the active Omarchy colors.toml and falls back
/// to `auto` when no Omarchy install is present.
pub const ThemeSource = enum {
    auto,
    verde_dark,
    verde_light,
    verde_legacy,
    omarchy,

    /// Built-in dropdown entries in display order. `omarchy` is last so it can
    /// be omitted on systems without an Omarchy install.
    pub const builtin_choices = [_]ThemeSource{ .auto, .verde_dark, .verde_light, .verde_legacy, .omarchy };

    /// Stable spelling persisted in `verde.json` and theme packages.
    pub fn configName(self: ThemeSource) []const u8 {
        return switch (self) {
            .auto => "auto",
            .verde_dark => "verde-dark",
            .verde_light => "verde-light",
            .verde_legacy => "verde-legacy",
            .omarchy => "omarchy",
        };
    }

    pub fn label(self: ThemeSource) []const u8 {
        return switch (self) {
            .auto => "Auto",
            .verde_dark => "Verde Dark",
            .verde_light => "Verde Light",
            .verde_legacy => "Verde Legacy",
            .omarchy => "Omarchy",
        };
    }

    /// Parses persisted names case-insensitively, accepting `-` or `_`.
    /// `default` and `verde` predate the named palettes and always meant the
    /// original palette, so they map to `verde_legacy`.
    pub fn parse(raw: []const u8) ?ThemeSource {
        const value = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (value.len == 0 or value.len > 32) return null;
        var buffer: [32]u8 = undefined;
        for (value, 0..) |char, index| {
            buffer[index] = if (char == '_') '-' else std.ascii.toLower(char);
        }
        const name = buffer[0..value.len];
        const aliases = [_]struct { name: []const u8, source: ThemeSource }{
            .{ .name = "auto", .source = .auto },
            .{ .name = "system", .source = .auto },
            .{ .name = "verde-dark", .source = .verde_dark },
            .{ .name = "dark", .source = .verde_dark },
            .{ .name = "verde-light", .source = .verde_light },
            .{ .name = "light", .source = .verde_light },
            .{ .name = "verde-legacy", .source = .verde_legacy },
            .{ .name = "legacy", .source = .verde_legacy },
            .{ .name = "default", .source = .verde_legacy },
            .{ .name = "verde", .source = .verde_legacy },
            .{ .name = "omarchy", .source = .omarchy },
        };
        for (aliases) |alias| {
            if (std.mem.eql(u8, name, alias.name)) return alias.source;
        }
        return null;
    }
};

/// Source used when the config does not name one: Omarchy installs keep
/// following Omarchy, everything else follows the OS appearance.
pub fn defaultThemeSource(omarchy_detected: bool) ThemeSource {
    return if (omarchy_detected) .omarchy else .auto;
}

/// Source the dropdown should show as selected. A saved `omarchy` on a system
/// without Omarchy renders the Auto palette, so it is presented as Auto.
pub fn effectiveThemeSource(source: ThemeSource, omarchy_detected: bool) ThemeSource {
    return if (source == .omarchy and !omarchy_detected) .auto else source;
}

pub const ThemeColorOverrides = struct {
    background: ?[4]f32 = null,
    panel: ?[4]f32 = null,
    panel_alt: ?[4]f32 = null,
    panel_muted: ?[4]f32 = null,
    text: ?[4]f32 = null,
    text_muted: ?[4]f32 = null,
    text_subtle: ?[4]f32 = null,
    accent: ?[4]f32 = null,
    accent_dim: ?[4]f32 = null,
    border: ?[4]f32 = null,
    border_muted: ?[4]f32 = null,
    warning: ?[4]f32 = null,
    diff_add: ?[4]f32 = null,
    diff_remove: ?[4]f32 = null,
    selection: ?[4]f32 = null,
};

pub const ThemeConfig = struct {
    source: ThemeSource = .omarchy,
    colors: ThemeColorOverrides = .{},
};

pub const default_colors: ThemeColors = .{};

/// The original Verde palette, kept selectable as "Verde Legacy".
pub const verde_legacy_colors: ThemeColors = default_colors;

/// Verde Dark `[verde]` roles, baked in from the approved colors.toml.
pub const verde_dark_colors: ThemeColors = .{
    .background = hexColor("#0B0F0E"),
    .panel = hexColor("#121917"),
    .panel_alt = hexColor("#17201D"),
    .panel_muted = hexColor("#222C29"),
    .text = hexColor("#E8EEEB"),
    .text_muted = hexColor("#C2CCC8"),
    .text_subtle = hexColor("#97A39E"),
    .accent = hexColor("#4FD18B"),
    .accent_dim = hexColor("#4FD18B29"),
    .border = hexColor("#2B5A40"),
    .border_muted = hexColor("#2A3431"),
    .warning = hexColor("#F0B450"),
    .diff_add = hexColor("#5ED49A"),
    .diff_remove = hexColor("#F07A70"),
    .selection = hexColor("#245A40"),
};

/// Verde Light `[verde]` roles: brightest white reading canvas (`background`)
/// framed by soft sage-tinted structural chrome (`panel`) and recessed code/tool
/// wells (`panel_alt`), keeping all text tiers >= 4.5:1 on every rung.
pub const verde_light_colors: ThemeColors = .{
    .background = hexColor("#FFFFFF"),
    .panel = hexColor("#F4F7F5"),
    .panel_alt = hexColor("#EDF2EF"),
    .panel_muted = hexColor("#DCE3DF"),
    .text = hexColor("#0F1715"),
    .text_muted = hexColor("#3B4743"),
    .text_subtle = hexColor("#5C6964"),
    .accent = hexColor("#15803D"),
    .accent_dim = hexColor("#15803D1F"),
    .border = hexColor("#A6D4B8"),
    .border_muted = hexColor("#CCD4D0"),
    .warning = hexColor("#B45309"),
    .diff_add = hexColor("#1A7F43"),
    .diff_remove = hexColor("#C4302B"),
    .selection = hexColor("#BFE3CD"),
};

fn hexColor(comptime value: []const u8) [4]f32 {
    comptime {
        @setEvalBranchQuota(10_000);
        return parseHexColor(value) orelse @compileError("invalid theme color " ++ value);
    }
}

pub const Appearance = enum { dark, light };

/// OS light/dark preference used by the `auto` source. Dark until the host
/// reports otherwise, which matches Verde's historical look.
var system_appearance: Appearance = .dark;

pub fn systemAppearance() Appearance {
    return system_appearance;
}

/// Records the OS appearance. Returns true when it changed so callers can
/// re-apply the theme only when `auto` would render differently.
pub fn setSystemAppearance(appearance: Appearance) bool {
    if (system_appearance == appearance) return false;
    system_appearance = appearance;
    return true;
}

pub fn autoColors(appearance: Appearance) ThemeColors {
    return switch (appearance) {
        .dark => verde_dark_colors,
        .light => verde_light_colors,
    };
}

/// Built-in palette for a source. `omarchy` resolves to Auto here; callers
/// layer the Omarchy file on top when one is available.
pub fn builtinColors(source: ThemeSource, appearance: Appearance) ThemeColors {
    return switch (source) {
        .auto, .omarchy => autoColors(appearance),
        .verde_dark => verde_dark_colors,
        .verde_light => verde_light_colors,
        .verde_legacy => verde_legacy_colors,
    };
}

/// Stateless Companion chrome derived from the active theme. Character paint
/// has its own derivation; this type owns only panel and control presentation.
pub const CompanionChrome = struct {
    surface: [4]f32,
    surface_deep: [4]f32,
    hairline: [4]f32,
    text: [4]f32,
    text_muted: [4]f32,
    text_subtle: [4]f32,
    border: [4]f32,
    menu_border: [4]f32,
    controls: [4]f32,
    accent: [4]f32,
    accent_hi: [4]f32,
    accent_fg: [4]f32,
    identity_fg: [4]f32,
    ready_fill: [4]f32,
    warning: [4]f32,
    warning_fg: [4]f32,
    danger: [4]f32,
    approval_card: [4]f32,
    approval_border: [4]f32,
    approval_title: [4]f32,
    approval_body: [4]f32,
    failure_card: [4]f32,
    failure_border: [4]f32,
    failure_fg: [4]f32,
    selection: [4]f32,
    menu_selected: [4]f32,
    menu_hover: [4]f32,
};

pub fn companionChrome() CompanionChrome {
    return companionChromeFor(current_colors);
}

pub fn companionChromeFor(active: ThemeColors) CompanionChrome {
    const surface = mix(active.background, active.text, 0.045);
    const surface_deep = mix(active.background, active.text, 0.025);
    const hairline = mix(active.background, active.text, 0.12);
    const pole_light = if (relativeLuma(active.text) >= relativeLuma(active.background)) active.text else active.background;
    const accent_hi = mix(active.accent, pole_light, 0.28);

    const guarded_border = guardedRole(active.border, active.border_muted, active.text_subtle, surface, active.text, active.background, 0.10);
    const menu_border = guardedRole(active.border_muted, active.text_subtle, active.border, surface_deep, active.text, active.background, 0.10);

    const ready_fill = withAlpha(active.accent, 26);
    const ready_composite = compositeOver(ready_fill, surface_deep);
    var identity_fg = accent_hi;
    if (lumaDistance(identity_fg, ready_composite) < 0.22) {
        identity_fg = mix(active.text, active.accent, 0.35);
        if (lumaDistance(identity_fg, ready_composite) < 0.22) identity_fg = active.text;
        if (lumaDistance(identity_fg, ready_composite) < 0.22) identity_fg = betterPole(ready_composite, active.text, active.background);
    }

    const approval_card = withAlpha(active.warning, 26);
    const approval_composite = compositeOver(approval_card, surface);
    var approval_title = active.warning;
    if (lumaDistance(approval_title, approval_composite) < 0.30) {
        approval_title = mix(active.warning, active.text, 0.40);
        if (lumaDistance(approval_title, approval_composite) < 0.30) approval_title = betterPole(approval_composite, active.text, active.background);
    }
    var approval_body = mix(active.text, active.warning, 0.35);
    if (lumaDistance(approval_body, approval_composite) < 0.30) {
        approval_body = foregroundOnFor(approval_composite, active.text, active.background);
        if (lumaDistance(approval_body, approval_composite) < 0.30) approval_body = betterPole(approval_composite, active.text, active.background);
    }

    const failure_card = withAlpha(active.diff_remove, 18);
    const failure_composite = compositeOver(failure_card, surface);
    var failure_fg = active.diff_remove;
    if (lumaDistance(failure_fg, failure_composite) < 0.30) {
        failure_fg = mix(active.diff_remove, active.text, 0.30);
        if (lumaDistance(failure_fg, failure_composite) < 0.30) failure_fg = betterPole(failure_composite, active.text, active.background);
    }

    var selection_color = withAlpha(active.accent, 140);
    if (lumaDistance(active.text, compositeOver(selection_color, surface)) < 0.30) selection_color = withAlpha(active.accent, 90);

    return .{
        .surface = surface,
        .surface_deep = surface_deep,
        .hairline = hairline,
        .text = active.text,
        .text_muted = active.text_muted,
        .text_subtle = active.text_subtle,
        .border = guarded_border,
        .menu_border = menu_border,
        .controls = active.border_muted,
        .accent = active.accent,
        .accent_hi = accent_hi,
        .accent_fg = foregroundOnFor(active.accent, active.text, active.background),
        .identity_fg = identity_fg,
        .ready_fill = ready_fill,
        .warning = active.warning,
        .warning_fg = foregroundOnFor(active.warning, active.text, active.background),
        .danger = active.diff_remove,
        .approval_card = approval_card,
        .approval_border = withAlpha(active.warning, 115),
        .approval_title = approval_title,
        .approval_body = approval_body,
        .failure_card = failure_card,
        .failure_border = withAlpha(active.diff_remove, 90),
        .failure_fg = failure_fg,
        .selection = selection_color,
        .menu_selected = withAlpha(active.border, 218),
        .menu_hover = mix(surface_deep, active.text, 0.06),
    };
}

fn lumaDistance(left: [4]f32, right: [4]f32) f32 {
    return @abs(relativeLuma(left) - relativeLuma(right));
}

fn compositeOver(foreground: [4]f32, backing: [4]f32) [4]f32 {
    return mix(backing, .{ foreground[0], foreground[1], foreground[2], 1.0 }, foreground[3]);
}

fn foregroundOnFor(fill: [4]f32, text: [4]f32, backing: [4]f32) [4]f32 {
    return betterPole(fill, text, backing);
}

fn betterPole(fill: [4]f32, text: [4]f32, backing: [4]f32) [4]f32 {
    return if (lumaDistance(fill, text) >= lumaDistance(fill, backing)) text else backing;
}

fn guardedRole(first: [4]f32, second: [4]f32, third: [4]f32, backing: [4]f32, text: [4]f32, background_color: [4]f32, threshold: f32) [4]f32 {
    var result = first;
    if (lumaDistance(result, backing) < threshold) result = second;
    if (lumaDistance(result, backing) < threshold) result = third;
    if (lumaDistance(result, backing) < threshold) result = betterPole(backing, text, background_color);
    return result;
}

pub var current_colors: ThemeColors = default_colors;

pub var COLOR_GREEN = default_colors.accent;
pub var COLOR_SECONDARY_GREEN = default_colors.border;
pub var COLOR_YELLOW = default_colors.warning;
pub var COLOR_NAV_CHAT_BG = default_colors.panel;
pub var COLOR_BLACK = default_colors.panel;
pub var COLOR_WHITE = default_colors.text;
pub var COLOR_PANEL = default_colors.panel;
pub var COLOR_PANEL_ALT = default_colors.panel_alt;
pub var COLOR_PANEL_MUTED = default_colors.panel_muted;
pub var COLOR_TEXT_MUTED = default_colors.text_muted;
pub var COLOR_TEXT_SUBTLE = default_colors.text_subtle;
pub var COLOR_DIFF_ADD = default_colors.diff_add;
pub var COLOR_DIFF_REMOVE = default_colors.diff_remove;
pub var COLOR_ACCENT_DIM = default_colors.accent_dim;

pub fn background() [4]f32 {
    return current_colors.background;
}

pub fn accent() [4]f32 {
    return current_colors.accent;
}

pub fn border() [4]f32 {
    return current_colors.border;
}

pub fn borderMuted() [4]f32 {
    return current_colors.border_muted;
}

pub fn warning() [4]f32 {
    return current_colors.warning;
}

/// Success follows the theme's green slot, but some Omarchy themes put a
/// non-green colour there (matte-black: amber `#FFC107`, the accent's hue),
/// which made Done/Ready read as Working. Keep the slot's tone, force a green hue.
pub fn success() [4]f32 {
    return withRoleHue(current_colors.diff_add, 75.0, 170.0, 142.0);
}

pub fn danger() [4]f32 {
    return current_colors.diff_remove;
}

pub fn selection() [4]f32 {
    return current_colors.selection;
}

/// Decoration-only text tier (dividers, disabled glyph ghosts, watermark
/// counters). Not for anything a user must read: `text_subtle` is the
/// faintest readable tier and is held to ~4.5:1 on panel surfaces.
pub fn textFaint() [4]f32 {
    return mix(current_colors.text_subtle, current_colors.background, 0.42);
}

/// Shared segmented control (settings, pickers, transcript toggles): one
/// bordered track with the selected segment drawn as a tinted panel with an
/// accent hairline on top. `base` is the track fill.
pub fn segmentedTrackFill() [4]f32 {
    return mix(background(), COLOR_WHITE, 0.16);
}

pub fn segmentedTrackBorder(base: [4]f32) [4]f32 {
    return mix(base, COLOR_WHITE, 0.10);
}

pub fn segmentedHoverFill() [4]f32 {
    return mix(background(), COLOR_WHITE, 0.22);
}

pub fn segmentedSelectedFill(base: [4]f32) [4]f32 {
    return mix(base, accent(), 0.18);
}

pub fn segmentedSelectedBorder(base: [4]f32) [4]f32 {
    return mix(base, accent(), 0.62);
}

/// Fenced code inside a user bubble: the bubble's own fill, nudged toward the
/// text colour so the block still reads as a separate surface (never the
/// assistant cards' near-pane `md.code_bg`, which reads as a dark hole).
pub fn userBubbleCodeFill() [4]f32 {
    return mix(userBubbleFill(), current_colors.text, 0.06);
}

/// Image attachment frame inside a user bubble: the bubble fill, slightly sunk.
pub fn userBubbleInsetFill() [4]f32 {
    return sink(userBubbleFill(), 0.04);
}

/// Opaque surface of the user's own transcript turns: a light accent wash
/// over the panel. Text on it uses the theme text colour (never accent).
pub fn userBubbleFill() [4]f32 {
    return userBubbleFillFor(current_colors);
}

fn userBubbleFillFor(active: ThemeColors) [4]f32 {
    const light = relativeLuma(active.background) > relativeLuma(active.text);
    const fill = mix(active.panel, active.accent, if (light) 0.07 else 0.13);
    return .{ fill[0], fill[1], fill[2], 1.0 };
}

/// 1px edge of the user's transcript turns (accent-leaning hairline).
pub fn userBubbleBorder() [4]f32 {
    const light = isLightPalette();
    return mix(current_colors.panel, current_colors.accent, if (light) 0.42 else 0.38);
}

/// Status colours shared by tool rows, sidebar and pickers. Running is the
/// accent unless the accent shares success's hue (Verde Dark/Light/Legacy are
/// green-accented), where Working and Done would look identical; then it
/// falls back to the warning amber, or an info blue when warning is green too.
/// Done is neutral; failed is danger. Colour is never the only cue.
pub fn statusRunning() [4]f32 {
    return statusRunningFor(current_colors);
}

/// Hue distance (degrees) under which running and success read as one colour.
const STATUS_HUE_MIN_SEPARATION: f32 = 35.0;
const STATUS_INFO_HUE: f32 = 212.0;

fn statusRunningFor(active: ThemeColors) [4]f32 {
    const success_hue = hueDegrees(withRoleHue(active.diff_add, 75.0, 170.0, 142.0)) orelse return active.accent;
    const accent_hue = hueDegrees(active.accent) orelse return active.accent;
    if (hueDistance(accent_hue, success_hue) >= STATUS_HUE_MIN_SEPARATION) return active.accent;
    if (hueDegrees(active.warning)) |warning_hue| {
        if (hueDistance(warning_hue, success_hue) >= STATUS_HUE_MIN_SEPARATION) return active.warning;
    }
    return withHue(active.accent, STATUS_INFO_HUE);
}

/// Sidebar rows and tab pips distinguish work in flight from amber requests,
/// even when the theme uses amber for both accent and warning.
pub fn sidebarRunning() [4]f32 {
    return sidebarRunningFor(current_colors);
}

fn sidebarRunningFor(active: ThemeColors) [4]f32 {
    const info = withHue(active.accent, STATUS_INFO_HUE);
    return ensureContrast(info, active.panel, active.text, 4.5);
}

test "running status in the sidebar stays distinct from requests and readable" {
    for ([_]ThemeColors{ verde_dark_colors, verde_light_colors, verde_legacy_colors }) |palette_colors| {
        const running = sidebarRunningFor(palette_colors);
        try std.testing.expect(contrastRatio(running, palette_colors.panel) >= 4.5);
        try std.testing.expect(hueDistance(hueDegrees(running).?, hueDegrees(palette_colors.warning).?) >= STATUS_HUE_MIN_SEPARATION);
    }
}

fn hueDistance(a: f32, b: f32) f32 {
    const d = @abs(a - b);
    return @min(d, 360.0 - d);
}

/// Scrollbar thumb colour shared by every scrollable surface: a quiet
/// border-tier mark at rest that firms up while hovered or dragged. Mixed
/// toward the subtle text tier so it stays findable on themes whose
/// `border_muted` nearly matches the background.
pub fn scrollbarThumb(hovered: bool) [4]f32 {
    const base = mix(current_colors.border_muted, current_colors.text_subtle, if (hovered) 0.55 else 0.30);
    return withAlpha(base, if (hovered) 235 else 130);
}

pub fn statusDone() [4]f32 {
    return current_colors.text_muted;
}

pub fn statusSuccess() [4]f32 {
    return success();
}

pub fn statusFailed() [4]f32 {
    return current_colors.diff_remove;
}

/// WCAG 2.x contrast ratio between two opaque colours (1..21).
pub fn contrastRatio(a: [4]f32, b: [4]f32) f32 {
    const la = wcagLuminance(a);
    const lb = wcagLuminance(b);
    return (@max(la, lb) + 0.05) / (@min(la, lb) + 0.05);
}

fn wcagChannel(c: f32) f32 {
    const v = clampf(c, 0.0, 1.0);
    return if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
}

fn wcagLuminance(color: [4]f32) f32 {
    return 0.2126 * wcagChannel(color[0]) + 0.7152 * wcagChannel(color[1]) + 0.0722 * wcagChannel(color[2]);
}

/// Contrast floors for the readable text tiers against panel surfaces.
pub const MUTED_TEXT_MIN_CONTRAST: f32 = 6.0;
pub const SUBTLE_TEXT_MIN_CONTRAST: f32 = 4.6;

/// Steps `color` toward `toward` until it reaches `min_ratio` on `backing`
/// (or lands on `toward`).
fn ensureContrast(color: [4]f32, backing: [4]f32, toward: [4]f32, min_ratio: f32) [4]f32 {
    if (contrastRatio(color, backing) >= min_ratio) return color;
    var amount: f32 = 0.05;
    while (amount < 1.0) : (amount += 0.05) {
        const candidate = mix(color, toward, amount);
        if (contrastRatio(candidate, backing) >= min_ratio) return candidate;
    }
    return toward;
}

/// Lifts the muted/subtle text tiers until helper text (placeholders, hints,
/// section labels) is readable on every panel surface. Approved built-in
/// palettes already clear the floors; derived Omarchy mappings (subtle mixed
/// halfway into the background, or `dark_foreground`) often do not.
fn ensureReadableTextTiers(target: *ThemeColors) void {
    const surfaces = [_][4]f32{ target.background, target.panel, target.panel_alt };
    for (surfaces) |surface| {
        target.text_muted = ensureContrast(target.text_muted, surface, target.text, MUTED_TEXT_MIN_CONTRAST);
        target.text_subtle = ensureContrast(target.text_subtle, surface, target.text, SUBTLE_TEXT_MIN_CONTRAST);
    }
}

/// Chooses the active theme foreground or background token with the clearest
/// luminance separation from a filled control. This keeps accent buttons
/// readable for both light and dark custom themes.
pub fn foregroundOn(fill: [4]f32) [4]f32 {
    const fill_luma = relativeLuma(fill);
    const text_distance = @abs(relativeLuma(current_colors.text) - fill_luma);
    const background_distance = @abs(relativeLuma(current_colors.background) - fill_luma);
    return if (text_distance >= background_distance) current_colors.text else current_colors.background;
}

/// Modal overlay color. Kept as a semantic token so modal surfaces do not
/// embed independent palette values throughout the UI.
pub fn scrim(alpha: f32) [4]f32 {
    return .{ 0.0, 0.0, 0.0, clampf(alpha, 0.0, 1.0) };
}

fn relativeLuma(color: [4]f32) f32 {
    return color[0] * 0.2126 + color[1] * 0.7152 + color[2] * 0.0722;
}

/// Returns a smooth 0..1 breathing pulse for in-progress UI chrome.
pub fn activityPulse(now_ns: i128) f32 {
    const phase = @as(f32, @floatFromInt(@mod(now_ns, ACTIVITY_PULSE_PERIOD_NS))) /
        @as(f32, @floatFromInt(ACTIVITY_PULSE_PERIOD_NS));
    return 0.5 + 0.5 * @sin(phase * std.math.tau);
}

pub fn easeOutCubic(t: f32) f32 {
    const clamped = clampf(t, 0.0, 1.0);
    const inv = 1.0 - clamped;
    return 1.0 - inv * inv * inv;
}

pub fn motionDurationMs(reduced_motion: bool, standard_ms: i64) i64 {
    return if (reduced_motion) MOTION_REDUCED_MS else standard_ms;
}

pub fn withAlpha(color: [4]f32, alpha: u8) [4]f32 {
    return .{ color[0], color[1], color[2], @as(f32, @floatFromInt(alpha)) / 255.0 };
}

/// True when the active palette puts dark text on a light background.
pub fn isLightPalette() bool {
    return relativeLuma(current_colors.background) > relativeLuma(current_colors.text);
}

/// Translucent tint of `color` for selected, hovered and owned surfaces
/// (user bubbles, selected rows and tabs). `alpha` is the dark-palette
/// strength; light palettes use 40% of it, because accents dark enough to
/// read as text on a light background turn a dark-theme wash into a heavy
/// mid-tone block.
pub fn wash(color: [4]f32, alpha: u8) [4]f32 {
    const light_alpha: u8 = @intCast((@as(u16, alpha) * 2 + 4) / 5);
    return withAlpha(color, if (isLightPalette()) light_alpha else alpha);
}

/// Tint for a provider logo bitmap, keyed by the provider's tag name. The
/// white/grey marks (OpenAI, Cursor, Grok, Pi, FX) are drawn in the text
/// colour so they stay visible on light themes; logos with their own brand
/// colours, and OpenCode's two-tone mark, are drawn untinted.
pub fn providerLogoTint(provider_tag: []const u8) [4]f32 {
    const branded = [_][]const u8{ "claude", "amp", "muse", "opencode", "antigravity" };
    for (branded) |name| {
        if (std.mem.eql(u8, provider_tag, name)) return .{ 1.0, 1.0, 1.0, 1.0 };
    }
    return COLOR_WHITE;
}

pub fn syncLegacyColors() void {
    COLOR_GREEN = current_colors.accent;
    COLOR_SECONDARY_GREEN = current_colors.border;
    COLOR_YELLOW = current_colors.warning;
    COLOR_NAV_CHAT_BG = current_colors.panel;
    COLOR_BLACK = current_colors.panel;
    COLOR_WHITE = current_colors.text;
    COLOR_PANEL = current_colors.panel;
    COLOR_PANEL_ALT = current_colors.panel_alt;
    COLOR_PANEL_MUTED = current_colors.panel_muted;
    COLOR_TEXT_MUTED = current_colors.text_muted;
    COLOR_TEXT_SUBTLE = current_colors.text_subtle;
    COLOR_DIFF_ADD = current_colors.diff_add;
    COLOR_DIFF_REMOVE = current_colors.diff_remove;
    COLOR_ACCENT_DIM = current_colors.accent_dim;
    syncMarkdownColors();
}

fn syncMarkdownColors() void {
    md.text_body = current_colors.text;
    // Headings and inline code stay neutral: warning maps to red in many
    // Omarchy themes, and a red-tinted heading or `code` span reads as an error.
    md.text_h1 = current_colors.text;
    md.text_h2 = current_colors.text;
    md.text_h3 = mix(current_colors.accent, current_colors.text, 0.45);
    md.text_h4_h6 = mix(current_colors.text, current_colors.background, 0.14);
    md.text_quote = current_colors.text_muted;

    md.inline_code = current_colors.text;
    md.link = mix(current_colors.accent, current_colors.text, 0.18);
    md.selection_fill = withAlpha(current_colors.selection, 210);

    md.quote_bg = withAlpha(current_colors.panel_alt, 180);
    md.quote_accent = md.link;
    md.code_bg = sink(current_colors.panel, 0.035);
    md.code_border = current_colors.panel_muted;
    // A visible neutral chip carries inline code (its text is plain `text`).
    md.inline_code_pill = withAlpha(current_colors.panel_muted, 170);
    md.rule = current_colors.panel_muted;
    md.table_border = current_colors.panel_muted;
    md.table_header_bg = withAlpha(current_colors.panel_alt, 210);

    md.tok_plain = md.text_body;
    md.tok_comment = current_colors.text_subtle;
    md.tok_string = mix(current_colors.diff_add, current_colors.text, 0.12);
    md.tok_number = mix(current_colors.warning, current_colors.text, 0.18);
    md.tok_keyword = mix(current_colors.warning, current_colors.text, 0.05);
    md.tok_type = md.link;
    md.tok_function = mix(current_colors.accent, current_colors.text, 0.10);
    md.tok_property = mix(current_colors.selection, current_colors.text, 0.22);
    md.tok_variable = md.text_body;
    md.tok_constant = mix(current_colors.warning, current_colors.text, 0.24);
    md.tok_punct = current_colors.text_muted;

    md.copy_bg_idle = withAlpha(current_colors.panel_alt, 210);
    md.copy_bg_hover = withAlpha(raise(current_colors.panel_alt, 0.10), 240);
    md.copy_bg_recent = withAlpha(mix(current_colors.accent, current_colors.background, 0.34), 235);
    md.copy_glyph_idle = current_colors.text_muted;
    md.copy_glyph_hover = current_colors.text;
    md.copy_glyph_recent = mix(current_colors.accent, current_colors.text, 0.22);
}

pub const TRANSCRIPT_BUBBLE_PADDING_X: f32 = 18.0;
pub const TRANSCRIPT_BUBBLE_PADDING_Y: f32 = 14.0;
pub const TRANSCRIPT_BUBBLE_ROUNDING: f32 = 12.0;

/// Desktop-wide visual cohesion tokens built on the active `ThemeColors` and
/// Palette's crisp-chrome rules (whole-pixel strokes, independent edge
/// snapping, unified header baselines, surface ladder, typography, and focus
/// ring). Every desktop surface reads these shared tokens rather than
/// inventing local radii, header heights, border colors, or focus styles.
pub const ui = struct {
    // Shared typography hierarchy (CSS px, scaled via `theme.scaledUi`).
    // Balanced against 18px transcript prose so chrome reads crisply without
    // feeling microscopic at default (24px) or larger (26px) font sizes.
    pub const FONT_TITLE: f32 = 16.5;
    pub const FONT_SECTION: f32 = 14.5;
    pub const FONT_BODY: f32 = 13.5;
    pub const FONT_META: f32 = 12.5;
    pub const FONT_MICRO: f32 = 11.5;

    // Shared spacing cadence (CSS px).
    pub const SPACE_XS: f32 = 4.0;
    pub const SPACE_SM: f32 = 8.0;
    pub const SPACE_MD: f32 = 12.0;
    pub const SPACE_LG: f32 = 16.0;
    pub const SPACE_XL: f32 = 24.0;

    // Three-rung corner radius ladder (CSS px).
    /// Controls, buttons, tabs, inputs, chips, and list/menu rows.
    pub const RADIUS_SM: f32 = 6.0;
    /// Floating bars, popovers, context menus, tooltips, inline sheets, toasts.
    pub const RADIUS_MD: f32 = 8.0;
    /// Modals, dialogs, settings cards, command palette, composer, transcript cards.
    pub const RADIUS_LG: f32 = 12.0;

    // Shared structural bar & control heights (CSS px).
    /// Primary Herdr-style top navigation bar (workspace switcher, tabs, utilities).
    pub const STRIP_H: f32 = 38.0;
    /// Unified primary header height shared across chat panes, companion
    /// header, right inspector, and file viewer so horizontal hairlines meet
    /// on one continuous baseline across columns while fitting two-line
    /// companion titles cleanly.
    pub const HEADER_H: f32 = 48.0;
    /// Secondary inspector toolbar row (Files filter, Changes header).
    pub const SUBHEADER_H: f32 = 38.0;
    /// Compact scope strip (e.g. companion workspace-scoped inspector bar).
    pub const SCOPE_BAR_H: f32 = 28.0;

    // Three-rung interactive control heights (CSS px).
    pub const CONTROL_SM: f32 = 26.0;
    pub const CONTROL_MD: f32 = 30.0;
    pub const CONTROL_LG: f32 = 34.0;

    /// Unified backdrop scrim opacity for modal dialogs and overlays.
    pub const SCRIM_ALPHA: f32 = 0.56;

    /// Whole-pixel hairline width per Palette crisp-chrome rules.
    pub fn hairlineWidth() f32 {
        return @max(@round(scaledUi(1.0)), 1.0);
    }

    /// Whole-pixel keyboard focus ring stroke width.
    pub fn focusRingWidth() f32 {
        return @max(@round(scaledUi(2.0)), 2.0);
    }

    /// Concentric outward gap for detached keyboard focus rings.
    pub fn focusRingGap() f32 {
        return @max(@round(scaledUi(3.0)), 2.0);
    }

    /// Independent edge snapping (`round(x)`, `round(x + w) - round(x)`).
    pub fn snapEdges(rect: anytype) @TypeOf(rect) {
        const x = @round(rect.x);
        const y = @round(rect.y);
        return .{
            .x = x,
            .y = y,
            .w = @max(@round(rect.x + rect.w) - x, 0.0),
            .h = @max(@round(rect.y + rect.h) - y, 0.0),
        };
    }

    /// Snapped outer ring rect expanded by `gap` on all sides.
    pub fn focusRingRect(rect: anytype, gap: f32) @TypeOf(rect) {
        const left = @round(rect.x - gap);
        const top = @round(rect.y - gap);
        return .{
            .x = left,
            .y = top,
            .w = @max(@round(rect.x + rect.w + gap) - left, 0.0),
            .h = @max(@round(rect.y + rect.h + gap) - top, 0.0),
        };
    }

    // ---- shared surface ladder ------------------------------------------------

    /// Main reading canvas (transcript, empty states).
    pub fn surfaceCanvas() [4]f32 {
        return background();
    }

    /// Structural chrome backing (sidebar, right inspector, settings drawer, modals).
    pub fn surfaceChrome() [4]f32 {
        return COLOR_PANEL;
    }

    /// Elevated floating/card surface (cards, menus, popovers, command palette).
    pub fn surfaceElevated() [4]f32 {
        return if (isLightPalette()) background() else COLOR_PANEL_ALT;
    }

    /// Quiet recessed well (compact tool rows, neutral count pills, code blocks).
    pub fn surfaceRecessed() [4]f32 {
        return COLOR_PANEL_ALT;
    }

    /// Sunken text-input well (filter boxes, search fields, modal text inputs).
    pub fn surfaceInput() [4]f32 {
        return if (isLightPalette()) background() else sink(COLOR_PANEL_ALT, 0.04);
    }

    /// Neutral interactive button/chip fill at rest.
    pub fn surfaceControl() [4]f32 {
        return if (isLightPalette()) background() else mix(background(), COLOR_WHITE, 0.08);
    }

    /// Neutral interactive button/chip fill on hover.
    pub fn surfaceControlHover() [4]f32 {
        return if (isLightPalette()) COLOR_PANEL_ALT else mix(background(), COLOR_WHITE, 0.14);
    }

    /// Quiet hover wash for list rows, tabs, and icon buttons on chrome surfaces.
    pub fn surfaceRowHover() [4]f32 {
        return raise(COLOR_PANEL, 0.06);
    }

    /// Calm selected tab/row tint matching the settings nav and inspector tabs.
    pub fn surfaceSelected() [4]f32 {
        return wash(accent(), 44);
    }

    // ---- shared dividers, borders, and focus states ---------------------------

    /// Quiet neutral structural hairline between panes, headers, and footers.
    pub fn dividerColor() [4]f32 {
        return borderMuted();
    }

    /// Subtle border for cards, modals, and resting inputs.
    pub fn borderSubtle() [4]f32 {
        return borderMuted();
    }

    /// Resting border for secondary buttons, dropdowns, and chips.
    pub fn borderControl() [4]f32 {
        return mix(borderMuted(), COLOR_TEXT_SUBTLE, 0.25);
    }

    /// Hover border for secondary buttons, dropdowns, and chips.
    pub fn borderControlHover() [4]f32 {
        return mix(borderMuted(), COLOR_TEXT_MUTED, 0.45);
    }

    /// Refined accent border for selected tabs and active pills.
    pub fn borderSelected() [4]f32 {
        return mix(borderMuted(), accent(), 0.55);
    }

    /// Refined accent border for focused text inputs and the active composer.
    pub fn borderFocus() [4]f32 {
        return mix(borderMuted(), accent(), if (isLightPalette()) 0.66 else 0.58);
    }

    /// Unified keyboard focus ring stroke color.
    pub fn focusRingColor() [4]f32 {
        return withAlpha(accent(), if (isLightPalette()) 235 else 225);
    }

    pub fn primaryButtonFill(hovered: bool) [4]f32 {
        return if (hovered) raise(accent(), 0.06) else accent();
    }

    pub fn primaryButtonBorder(hovered: bool) [4]f32 {
        return mix(accent(), foregroundOn(accent()), if (hovered) 0.22 else 0.12);
    }

    pub fn primaryButtonText() [4]f32 {
        const fill = accent();
        const base = foregroundOn(fill);
        const pole: [4]f32 = if (contrastRatio(.{ 1.0, 1.0, 1.0, 1.0 }, fill) >= contrastRatio(.{ 0.0, 0.0, 0.0, 1.0 }, fill))
            .{ 1.0, 1.0, 1.0, 1.0 }
        else
            .{ 0.0, 0.0, 0.0, 1.0 };
        return ensureContrast(base, fill, pole, 4.5);
    }
};

/// Markdown rendering palette. Grouped here so a future light theme can swap
/// the whole table in one place. All values are RGBA [4]f32 in 0..1 space.
pub const md = struct {
    // Prose body and headings.
    pub var text_body = rgb(0xE2, 0xE4, 0xE9);
    pub var text_h1 = rgb(0xFF, 0xF2, 0xA8);
    pub var text_h2 = rgb(0xF2, 0xE6, 0x8D);
    pub var text_h3 = rgb(0xDE, 0xE8, 0xFF);
    pub var text_h4_h6 = rgb(0xCF, 0xD7, 0xE5);
    pub var text_quote = rgb(0xB3, 0xBE, 0xD4);

    // Inline-style overrides.
    pub var inline_code = rgb(0xF5, 0xD0, 0x7A);
    pub var link = rgb(0x7A, 0xCA, 0xFF);

    // Selection / chrome.
    pub var selection_fill = rgba(88, 166, 255, 255);

    // Blockquote chrome.
    pub var quote_bg = rgba(38, 41, 48, 140);
    pub var quote_accent = rgb(0x7A, 0xCA, 0xFF);

    // Fenced code block frame.
    pub var code_bg = rgba(24, 24, 28, 255);
    pub var code_border = rgba(52, 54, 62, 255);
    pub var inline_code_pill = rgba(38, 41, 48, 235);

    // Thematic rule (`---`).
    pub var rule = rgba(68, 72, 82, 255);

    // GFM tables.
    pub var table_border = rgba(68, 72, 82, 255);
    pub var table_header_bg = rgba(38, 41, 48, 200);

    // Syntax tokens.
    pub var tok_plain = rgb(0xE2, 0xE4, 0xE9);
    pub var tok_comment = rgb(0x8A, 0x91, 0xA0);
    pub var tok_string = rgb(0x66, 0xDC, 0xAA);
    pub var tok_number = rgb(0xF5, 0xB4, 0x78);
    pub var tok_keyword = rgb(0xFF, 0xD6, 0x66);
    pub var tok_type = rgb(0x7A, 0xCA, 0xFF);
    pub var tok_function = rgb(0x60, 0xDB, 0xDB);
    pub var tok_property = rgb(0x6B, 0xA8, 0xFF);
    pub var tok_variable = rgb(0xE2, 0xE4, 0xE9);
    pub var tok_constant = rgb(0xF1, 0xC4, 0x6B);
    pub var tok_punct = rgb(0xB6, 0xBB, 0xC5);

    // Copy-button states (idle / hover / recently-clicked).
    pub var copy_bg_idle = rgba(38, 41, 48, 200);
    pub var copy_bg_hover = rgba(64, 70, 82, 235);
    pub var copy_bg_recent = rgba(46, 110, 70, 230);
    pub var copy_glyph_idle = rgba(190, 195, 205, 255);
    pub var copy_glyph_hover = rgba(245, 245, 250, 255);
    pub var copy_glyph_recent = rgba(220, 246, 200, 255);
};

pub var heading_font_size: f32 = DEFAULT_FONT_SIZE * 1.28;
pub var terminal_font_size: f32 = DEFAULT_FONT_SIZE * 0.86;
var current_ui_scale: f32 = 1.0;
var current_font_size: f32 = DEFAULT_FONT_SIZE;

pub fn clampf(value: f32, min_value: f32, max_value: f32) f32 {
    return @max(min_value, @min(value, max_value));
}

pub fn uiScaleFactor() f32 {
    // Configured UI font size acts as whole-UI zoom on top of the display
    // scale; DEFAULT_FONT_SIZE keeps the factor at 1.0 for the default config.
    return current_ui_scale * (current_font_size / DEFAULT_FONT_SIZE);
}

/// Physical pixels per logical UI unit before configured font zoom. Companion
/// uses prototype-fixed logical geometry while the rest of Verde may opt into
/// the combined font-size-aware `uiScaleFactor`.
pub fn displayScaleFactor() f32 {
    return current_ui_scale;
}

/// Gentle font-size-coupled scale for Companion chrome so higher configured
/// `ui.font_size` (e.g. 26px) lifts Companion labels proportionally without
/// blowing out its compact card geometry.
pub fn companionScaleFactor() f32 {
    const font_lift = clampf(1.0 + (current_font_size - DEFAULT_FONT_SIZE) * 0.025, 0.90, 1.25);
    return current_ui_scale * font_lift;
}

pub fn setFontSize(font_size: f32) void {
    current_font_size = if (std.math.isFinite(font_size) and font_size > 0.0) font_size else DEFAULT_FONT_SIZE;
    heading_font_size = current_font_size * 1.28;
    terminal_font_size = current_font_size * 0.86;
}

pub fn scaledUi(value: f32) f32 {
    return value * uiScaleFactor();
}

pub fn installFonts(
    font_bytes: []const u8,
    bold_font_bytes: []const u8,
    italic_font_bytes: []const u8,
    bold_italic_font_bytes: []const u8,
    codicon_font_bytes: []const u8,
    nerd_font_bytes: []const u8,
    font_size: f32,
) void {
    _ = font_bytes;
    _ = bold_font_bytes;
    _ = italic_font_bytes;
    _ = bold_italic_font_bytes;
    _ = codicon_font_bytes;
    _ = nerd_font_bytes;
    current_font_size = if (std.math.isFinite(font_size) and font_size > 0.0) font_size else DEFAULT_FONT_SIZE;
    heading_font_size = current_font_size * 1.28;
    terminal_font_size = current_font_size * 0.86;
}

pub fn applyTheme(ui_scale: f32) void {
    current_ui_scale = if (std.math.isFinite(ui_scale) and ui_scale > 0.0) ui_scale else 1.0;
}

/// Loads the active Omarchy colors.toml over the current palette. Returns
/// false when no Omarchy theme could be read.
pub fn loadOmarchyThemeFromDefaultLocations(allocator: std.mem.Allocator) bool {
    const path = resolveOmarchyThemePath(allocator) catch |err| {
        log.debug("omarchy theme path unavailable: {s}", .{@errorName(err)});
        return false;
    };
    defer allocator.free(path);

    loadOmarchyThemeFile(allocator, path) catch |err| {
        switch (err) {
            error.FileNotFound => log.debug("omarchy colors.toml not found at {s}", .{path}),
            else => log.warn("failed to load omarchy colors.toml from {s}: {s}", .{ path, @errorName(err) }),
        }
        return false;
    };
    return true;
}

/// True when an Omarchy theme file resolves on this machine. Touches the
/// filesystem; callers cache the result rather than asking per frame.
pub fn omarchyThemeAvailable(allocator: std.mem.Allocator) bool {
    if (builtin.os.tag != .linux) return false;
    const path = resolveOmarchyThemePath(allocator) catch return false;
    defer allocator.free(path);
    return fileExists(path);
}

/// Identity of the resolved Omarchy colors.toml. `omarchy-theme-set` swaps the
/// whole theme directory in with a rename, so a switch always changes the
/// inode, even back to a theme with identical bytes.
pub const OmarchyThemeStamp = struct {
    inode: std.Io.File.INode = 0,
    mtime_ns: i96 = 0,
    size: u64 = 0,
};

/// Stamp of the Omarchy colors.toml, or the zero stamp when none resolves.
/// Touches the filesystem; callers poll it on a slow cadence.
pub fn omarchyThemeStamp(allocator: std.mem.Allocator) OmarchyThemeStamp {
    if (builtin.os.tag != .linux) return .{};
    const path = resolveOmarchyThemePath(allocator) catch return .{};
    defer allocator.free(path);
    return stampFile(std.Io.Dir.cwd(), path);
}

fn stampFile(dir: std.Io.Dir, path: []const u8) OmarchyThemeStamp {
    var threaded = std.Io.Threaded.init_single_threaded;
    var file = dir.openFile(threaded.io(), path, .{}) catch return .{};
    defer file.close(threaded.io());
    const stat = file.stat(threaded.io()) catch return .{};
    return .{ .inode = stat.inode, .mtime_ns = stat.mtime.toNanoseconds(), .size = stat.size };
}

/// Stamp of the Omarchy theme the palette was last loaded from.
pub var omarchy_theme_stamp: OmarchyThemeStamp = .{};

/// True when the Omarchy source is selected and the active Omarchy theme has
/// changed since the palette was loaded, e.g. after `omarchy-theme-set`.
pub fn omarchyThemeChanged(allocator: std.mem.Allocator, config: ThemeConfig) bool {
    if (config.source != .omarchy) return false;
    return !std.meta.eql(omarchyThemeStamp(allocator), omarchy_theme_stamp);
}

/// True while the palette comes from an Omarchy colors.toml. Terminals then
/// honour the Ghostty config Omarchy themes alongside it; built-in palettes
/// keep terminals on Verde's own colours.
pub var omarchy_palette_active: bool = false;

pub fn applyConfigTheme(allocator: std.mem.Allocator, config: ThemeConfig) void {
    switch (config.source) {
        .omarchy => {
            // Omarchy files layer over the original palette, as they always
            // have; without an install the source behaves like Auto.
            current_colors = verde_legacy_colors;
            omarchy_theme_stamp = omarchyThemeStamp(allocator);
            omarchy_palette_active = loadOmarchyThemeFromDefaultLocations(allocator);
            if (!omarchy_palette_active) current_colors = autoColors(system_appearance);
        },
        else => {
            omarchy_palette_active = false;
            current_colors = builtinColors(config.source, system_appearance);
        },
    }
    // Explicit user overrides (applied next) still win over the floors.
    ensureReadableTextTiers(&current_colors);
    syncLegacyColors();
    applyThemeColorOverrides(config.colors);
}

pub fn loadOmarchyThemeFile(allocator: std.mem.Allocator, path: []const u8) !void {
    var threaded = std.Io.Threaded.init_single_threaded;

    const raw = try std.Io.Dir.cwd().readFileAlloc(threaded.io(), path, allocator, .limited(1024 * 64));
    defer allocator.free(raw);

    var next = current_colors;
    applyOmarchyColorsToml(raw, &next);
    current_colors = next;
    syncLegacyColors();
}

fn applyThemeColorOverrides(overrides: ThemeColorOverrides) void {
    applyRoleOverrides(overrides, &current_colors);
    syncLegacyColors();
}

/// Applies an Omarchy colors.toml onto `target`. Top-level palette keys
/// (Quattro names or legacy colorN) are mapped onto Verde roles; a `[verde]`
/// section, when present, supplies exact roles that win over the mapping.
/// Other sections (for example `[web]`) are ignored.
pub fn applyOmarchyColorsToml(raw: []const u8, target: *ThemeColors) void {
    var parsed: OmarchyPalette = .{};
    var roles: ThemeColorOverrides = .{};
    var section: TomlSection = .top_level;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        parseOmarchyLine(line, &section, &parsed, &roles);
    }
    // Light Omarchy themes start from Verde Light so any role the file leaves
    // out stays legible; dark themes keep the original fallback palette.
    if (parsed.light_mode) target.* = verde_light_colors;
    applyOmarchyPalette(parsed, target);
    applyRoleOverrides(roles, target);
}

pub fn resolveOmarchyThemePath(allocator: std.mem.Allocator) ![]u8 {
    if (std.c.getenv("VERDE_OMARCHY_COLORS")) |override_ptr| {
        const value = std.mem.trim(u8, std.mem.sliceTo(override_ptr, 0), &std.ascii.whitespace);
        if (value.len > 0) return allocator.dupe(u8, value);
    }

    if (try currentOmarchyThemeColorsPath(allocator)) |path| return path;

    if (std.c.getenv("OMARCHY_CURRENT_THEME")) |theme_ptr| {
        const theme_name = std.mem.trim(u8, std.mem.sliceTo(theme_ptr, 0), &std.ascii.whitespace);
        if (theme_name.len > 0) {
            if (try resolveNamedOmarchyThemePath(allocator, theme_name)) |path| return path;
        }
    }

    if (try readOmarchyCurrentThemeName(allocator)) |theme_name| {
        defer allocator.free(theme_name);
        if (try resolveNamedOmarchyThemePath(allocator, theme_name)) |path| return path;
    }

    if (try firstExistingThemePath(allocator, &.{ "verde", "current" })) |path| return path;
    return error.FileNotFound;
}

pub fn lighten(color: [4]f32, amount: f32) [4]f32 {
    return .{
        clampf(color[0] + amount, 0.0, 1.0),
        clampf(color[1] + amount, 0.0, 1.0),
        clampf(color[2] + amount, 0.0, 1.0),
        color[3],
    };
}

pub fn darken(color: [4]f32, amount: f32) [4]f32 {
    return .{
        clampf(color[0] - amount, 0.0, 1.0),
        clampf(color[1] - amount, 0.0, 1.0),
        clampf(color[2] - amount, 0.0, 1.0),
        color[3],
    };
}

/// Moves `color` away from the active background: lighter on dark palettes,
/// darker on light ones. UI code uses this (not `lighten`) for hover, raised
/// and emphasis states so they stay visible on every theme.
pub fn raise(color: [4]f32, amount: f32) [4]f32 {
    return raiseAgainst(color, amount, current_colors.background, current_colors.text);
}

/// Moves `color` toward the active background: darker on dark palettes,
/// lighter on light ones. The polarity-aware counterpart of `darken`, used
/// for insets, wells and disabled states.
pub fn sink(color: [4]f32, amount: f32) [4]f32 {
    return sinkAgainst(color, amount, current_colors.background, current_colors.text);
}

/// `raise` for an explicit palette given by its background and text poles.
pub fn raiseAgainst(color: [4]f32, amount: f32, backing: [4]f32, foreground: [4]f32) [4]f32 {
    return if (relativeLuma(backing) > relativeLuma(foreground)) darken(color, amount) else lighten(color, amount);
}

/// `sink` for an explicit palette given by its background and text poles.
pub fn sinkAgainst(color: [4]f32, amount: f32, backing: [4]f32, foreground: [4]f32) [4]f32 {
    return if (relativeLuma(backing) > relativeLuma(foreground)) lighten(color, amount) else darken(color, amount);
}

/// HSL hue of `color` in degrees, or null for near-greys with no usable hue.
fn hueDegrees(color: [4]f32) ?f32 {
    const max_c = @max(color[0], @max(color[1], color[2]));
    const min_c = @min(color[0], @min(color[1], color[2]));
    const delta = max_c - min_c;
    if (delta <= 0.04) return null;
    var h: f32 = if (max_c == color[0])
        @mod((color[1] - color[2]) / delta, 6.0)
    else if (max_c == color[1])
        (color[2] - color[0]) / delta + 2.0
    else
        (color[0] - color[1]) / delta + 4.0;
    h *= 60.0;
    return if (h < 0.0) h + 360.0 else h;
}

/// Keeps a semantic slot (success, warning) inside its expected hue band so a
/// theme's ANSI choices cannot make two status roles look identical. Near-grey
/// colours are left alone.
fn withRoleHue(color: [4]f32, min_hue: f32, max_hue: f32, fallback_hue: f32) [4]f32 {
    const hue = hueDegrees(color) orelse return color;
    if (hue >= min_hue and hue <= max_hue) return color;
    return withHue(color, fallback_hue);
}

/// Returns `color` with its hue replaced by `hue_degrees`, keeping its HSL
/// saturation and lightness. Terminal ANSI hues the palette has no role for
/// (blue, magenta, cyan) borrow the accent's tuned contrast this way.
pub fn withHue(color: [4]f32, hue_degrees: f32) [4]f32 {
    const max_c = @max(color[0], @max(color[1], color[2]));
    const min_c = @min(color[0], @min(color[1], color[2]));
    const lightness = (max_c + min_c) * 0.5;
    const delta = max_c - min_c;
    const saturation = if (delta <= 0.0001) 0.0 else delta / (1.0 - @abs(2.0 * lightness - 1.0));
    const chroma = (1.0 - @abs(2.0 * lightness - 1.0)) * saturation;
    const h = @mod(hue_degrees, 360.0) / 60.0;
    const x = chroma * (1.0 - @abs(@mod(h, 2.0) - 1.0));
    const rgb_prime: [3]f32 = if (h < 1.0) .{ chroma, x, 0.0 } else if (h < 2.0) .{ x, chroma, 0.0 } else if (h < 3.0) .{ 0.0, chroma, x } else if (h < 4.0) .{ 0.0, x, chroma } else if (h < 5.0) .{ x, 0.0, chroma } else .{ chroma, 0.0, x };
    const m = lightness - chroma * 0.5;
    return .{
        clampf(rgb_prime[0] + m, 0.0, 1.0),
        clampf(rgb_prime[1] + m, 0.0, 1.0),
        clampf(rgb_prime[2] + m, 0.0, 1.0),
        color[3],
    };
}

/// Keeps a fixed-hue mark (file-type icons and similar) readable on `backing`
/// by mixing it toward the active text colour until it separates enough.
pub fn legibleOn(color: [4]f32, backing: [4]f32) [4]f32 {
    const min_distance: f32 = 0.28;
    var result = color;
    var amount: f32 = 0.2;
    while (@abs(relativeLuma(result) - relativeLuma(backing)) < min_distance and amount <= 1.0) : (amount += 0.2) {
        result = mix(color, current_colors.text, amount);
    }
    return result;
}

const TomlSection = enum { top_level, verde, other };

/// Top-level palette keys from both the Quattro format (named colors) and the
/// older terminal-style format (color0..color15, selection_background).
const OmarchyPalette = struct {
    light_mode: bool = false,
    accent: ?[4]f32 = null,
    foreground: ?[4]f32 = null,
    light_foreground: ?[4]f32 = null,
    dark_foreground: ?[4]f32 = null,
    background: ?[4]f32 = null,
    lighter_background: ?[4]f32 = null,
    selection: ?[4]f32 = null,
    selection_background: ?[4]f32 = null,
    muted: ?[4]f32 = null,
    red: ?[4]f32 = null,
    green: ?[4]f32 = null,
    yellow: ?[4]f32 = null,
    color0: ?[4]f32 = null,
    color1: ?[4]f32 = null,
    color2: ?[4]f32 = null,
    color3: ?[4]f32 = null,
    color4: ?[4]f32 = null,
    color7: ?[4]f32 = null,
    color8: ?[4]f32 = null,
};

fn parseOmarchyLine(line: []const u8, section: *TomlSection, parsed: *OmarchyPalette, roles: *ThemeColorOverrides) void {
    const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
    if (trimmed.len == 0 or trimmed[0] == '#') return;
    if (trimmed[0] == '[') {
        const close = std.mem.indexOfScalar(u8, trimmed, ']') orelse return;
        const name = std.mem.trim(u8, trimmed[1..close], &std.ascii.whitespace);
        section.* = if (std.mem.eql(u8, name, "verde")) .verde else .other;
        return;
    }
    if (section.* == .other) return;

    const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse return;
    const key = std.mem.trim(u8, trimmed[0..eq], &std.ascii.whitespace);
    const value = tomlStringValue(trimmed[eq + 1 ..]) orelse return;

    if (section.* == .top_level and std.mem.eql(u8, key, "mode")) {
        parsed.light_mode = std.ascii.eqlIgnoreCase(value, "light");
        return;
    }

    const color = parseHexColor(value) orelse return;
    switch (section.*) {
        .verde => {
            inline for (@typeInfo(ThemeColorOverrides).@"struct".field_names) |field_name| {
                if (std.mem.eql(u8, key, field_name)) @field(roles, field_name) = color;
            }
        },
        .top_level => {
            inline for (@typeInfo(OmarchyPalette).@"struct".field_names, @typeInfo(OmarchyPalette).@"struct".field_types) |field_name, field_type| {
                if (field_type != ?[4]f32) continue;
                if (std.mem.eql(u8, key, field_name)) @field(parsed, field_name) = color;
            }
        },
        .other => {},
    }
}

/// Returns the value of a `key = value` right-hand side: the contents of a
/// quoted string, or a bare value with any trailing comment removed. Hex
/// colors contain '#', so comments are only stripped outside quotes.
fn tomlStringValue(raw: []const u8) ?[]const u8 {
    const value = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (value.len == 0) return null;
    if (value[0] == '"' or value[0] == '\'') {
        const rest = value[1..];
        const end = std.mem.indexOfScalar(u8, rest, value[0]) orelse return null;
        return rest[0..end];
    }
    const comment = std.mem.indexOfScalarPos(u8, value, 1, '#') orelse value.len;
    return std.mem.trim(u8, value[0..comment], &std.ascii.whitespace);
}

fn applyOmarchyPalette(parsed: OmarchyPalette, target: *ThemeColors) void {
    if (parsed.background) |value| {
        target.background = value;
        target.panel = value;
        // Surfaces step away from the background toward the text pole, so
        // light Omarchy themes get visible panels instead of clamped white.
        const text = parsed.foreground orelse target.text;
        target.panel_alt = raiseAgainst(value, 0.035, value, text);
        target.panel_muted = raiseAgainst(value, 0.12, value, text);
    }
    if (parsed.foreground) |value| {
        target.text = value;
        target.text_muted = mix(value, target.background, 0.28);
        target.text_subtle = mix(value, target.background, 0.52);
    }
    if (parsed.accent orelse parsed.color4) |value| {
        target.accent = value;
        target.border = mix(value, target.background, 0.44);
        target.accent_dim = withAlpha(value, 54);
    }
    if (parsed.selection_background orelse parsed.selection) |value| target.selection = value;
    if (parsed.lighter_background orelse parsed.color0) |value| target.panel_alt = value;
    // `muted` is the Quattro name for the bright-black slot (color8).
    if (parsed.muted orelse parsed.color8) |value| {
        target.panel_muted = value;
        target.border_muted = value;
    }
    // Additions must read green; some themes put another hue in the green
    // slot (matte-black: amber `#FFC107`, the accent's hue), which made "+N"
    // counts and added diff lines look like running/warning chrome.
    if (parsed.green orelse parsed.color2) |value| target.diff_add = withRoleHue(value, 75.0, 170.0, 142.0);
    if (parsed.red orelse parsed.color1) |value| target.diff_remove = value;
    // Warning must read as amber; some themes put red in the yellow slot
    // (matte-black: `#b91c1c`), which turned warning chrome into error maroon.
    if (parsed.yellow orelse parsed.color3) |value| target.warning = withRoleHue(value, 25.0, 70.0, 40.0);
    if (parsed.light_foreground) |value| {
        target.text_muted = value;
    } else if (parsed.color7) |value| {
        target.text_muted = mix(value, target.background, 0.18);
    }
    if (parsed.dark_foreground) |value| target.text_subtle = value;
}

fn applyRoleOverrides(roles: ThemeColorOverrides, target: *ThemeColors) void {
    inline for (@typeInfo(ThemeColorOverrides).@"struct".field_names) |field_name| {
        if (@field(roles, field_name)) |value| @field(target, field_name) = value;
    }
}

/// Parses `#RRGGBB` or `#RRGGBBAA`.
fn parseHexColor(value: []const u8) ?[4]f32 {
    if ((value.len != 7 and value.len != 9) or value[0] != '#') return null;
    const r = std.fmt.parseInt(u8, value[1..3], 16) catch return null;
    const g = std.fmt.parseInt(u8, value[3..5], 16) catch return null;
    const b = std.fmt.parseInt(u8, value[5..7], 16) catch return null;
    const a: u8 = if (value.len == 9) std.fmt.parseInt(u8, value[7..9], 16) catch return null else 255;
    return rgba(r, g, b, a);
}

pub fn mix(from: [4]f32, to: [4]f32, amount: f32) [4]f32 {
    const t = clampf(amount, 0.0, 1.0);
    return .{
        from[0] + (to[0] - from[0]) * t,
        from[1] + (to[1] - from[1]) * t,
        from[2] + (to[2] - from[2]) * t,
        from[3] + (to[3] - from[3]) * t,
    };
}

fn readOmarchyCurrentThemeName(allocator: std.mem.Allocator) !?[]u8 {
    const home = std.c.getenv("HOME") orelse return error.EnvironmentVariableNotFound;
    const home_path = std.mem.sliceTo(home, 0);
    const state_path = try std.fs.path.join(allocator, &.{ home_path, ".local", "state", "omarchy", "current", "theme.name" });
    defer allocator.free(state_path);
    var threaded = std.Io.Threaded.init_single_threaded;
    if (std.Io.Dir.cwd().readFileAlloc(threaded.io(), state_path, allocator, .limited(4096))) |raw| {
        defer allocator.free(raw);
        const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (trimmed.len > 0) return try allocator.dupe(u8, trimmed);
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    const config_home = try configHome(allocator);
    defer allocator.free(config_home);

    const candidates = [_][]const u8{
        "omarchy/current/theme",
        "omarchy/current/theme.txt",
        "omarchy/current/theme.name",
        "omarchy/theme",
        "omarchy/theme.txt",
        "omarchy/current-theme",
    };
    for (candidates) |candidate| {
        const path = try std.fs.path.join(allocator, &.{ config_home, candidate });
        defer allocator.free(path);
        const raw = std.Io.Dir.cwd().readFileAlloc(threaded.io(), path, allocator, .limited(4096)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer allocator.free(raw);
        const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (trimmed.len > 0) return try allocator.dupe(u8, trimmed);
    }
    return null;
}

fn resolveNamedOmarchyThemePath(allocator: std.mem.Allocator, theme_name: []const u8) !?[]u8 {
    return firstExistingThemePath(allocator, &.{theme_name});
}

fn currentOmarchyThemeColorsPath(allocator: std.mem.Allocator) !?[]u8 {
    const home = std.c.getenv("HOME") orelse return error.EnvironmentVariableNotFound;
    const home_path = std.mem.sliceTo(home, 0);
    const config_home = try configHome(allocator);
    defer allocator.free(config_home);

    return currentOmarchyThemeColorsPathAt(allocator, home_path, config_home);
}

fn currentOmarchyThemeColorsPathAt(allocator: std.mem.Allocator, home_path: []const u8, config_home: []const u8) !?[]u8 {
    const state_path = try std.fs.path.join(allocator, &.{ home_path, ".local", "state", "omarchy", "current", "theme", "colors.toml" });
    if (fileExists(state_path)) return state_path;
    allocator.free(state_path);

    // Omarchy before Quattro kept the assembled active theme under config.
    const legacy_path = try std.fs.path.join(allocator, &.{ config_home, "omarchy", "current", "theme", "colors.toml" });
    if (fileExists(legacy_path)) return legacy_path;
    allocator.free(legacy_path);
    return null;
}

fn firstExistingThemePath(allocator: std.mem.Allocator, names: []const []const u8) !?[]u8 {
    const config_home = try configHome(allocator);
    defer allocator.free(config_home);

    const home = std.c.getenv("HOME") orelse return error.EnvironmentVariableNotFound;
    const home_path = std.mem.sliceTo(home, 0);
    for (names) |name| {
        const user_path = try std.fs.path.join(allocator, &.{ config_home, "omarchy", "themes", name, "colors.toml" });
        if (fileExists(user_path)) return user_path;
        allocator.free(user_path);

        const stock_path = try std.fs.path.join(allocator, &.{ home_path, ".local", "share", "omarchy", "themes", name, "colors.toml" });
        if (fileExists(stock_path)) return stock_path;
        allocator.free(stock_path);
    }
    return null;
}

fn configHome(allocator: std.mem.Allocator) ![]u8 {
    if (std.c.getenv("XDG_CONFIG_HOME")) |xdg_config_home| {
        const trimmed = std.mem.trim(u8, std.mem.sliceTo(xdg_config_home, 0), &std.ascii.whitespace);
        if (trimmed.len > 0) return allocator.dupe(u8, trimmed);
    }
    const home = std.c.getenv("HOME") orelse return error.EnvironmentVariableNotFound;
    return std.fs.path.join(allocator, &.{ std.mem.sliceTo(home, 0), ".config" });
}

fn fileExists(path: []const u8) bool {
    var threaded = std.Io.Threaded.init_single_threaded;
    std.Io.Dir.cwd().access(threaded.io(), path, .{}) catch return false;
    return true;
}

test "parse Omarchy colors.toml maps palette into semantic colors" {
    var parsed: ThemeColors = .{};
    applyOmarchyColorsToml(
        \\accent = "#7aa2f7"
        \\foreground = "#a9b1d6"
        \\background = "#1a1b26"
        \\selection_background = "#7aa2f7"
        \\color1 = "#f7768e"
        \\color2 = "#9ece6a"
        \\color3 = "#e0af68"
        \\color8 = "#444b6a"
        \\
    , &parsed);

    try std.testing.expectEqual(rgb(0x1a, 0x1b, 0x26), parsed.background);
    try std.testing.expectEqual(rgb(0x7a, 0xa2, 0xf7), parsed.accent);
    try std.testing.expectEqual(rgb(0x9e, 0xce, 0x6a), parsed.diff_add);
    try std.testing.expectEqual(rgb(0xf7, 0x76, 0x8e), parsed.diff_remove);
    try std.testing.expectEqual(rgb(0xe0, 0xaf, 0x68), parsed.warning);
    try std.testing.expectEqual(rgb(0x44, 0x4b, 0x6a), parsed.border_muted);
}

test "Omarchy diff additions stay green when the theme puts amber in the green slot" {
    var parsed: ThemeColors = .{};
    applyOmarchyColorsToml(
        \\accent = "#e68e0d"
        \\background = "#121212"
        \\color2 = "#FFC107"
        \\
    , &parsed);
    const hue = hueDegrees(parsed.diff_add).?;
    try std.testing.expect(hue >= 75.0 and hue <= 170.0);
    try std.testing.expect(hueDistance(hue, hueDegrees(parsed.accent).?) >= 60.0);
}

test "Omarchy colors.toml prefers [verde] roles and ignores other sections" {
    var parsed: ThemeColors = .{};
    applyOmarchyColorsToml(
        \\# Verde Dark
        \\mode = "dark"
        \\accent = "#4FD18B"
        \\red = "#F07A70"
        \\yellow = "#E8C15A"
        \\background = "#0B0F0E"
        \\
        \\[verde]
        \\panel = "#121917"
        \\accent_dim = "#4FD18B29"
        \\warning = "#F0B450" # inline comment
        \\
        \\[web]
        \\background = "#FF00FF"
        \\warning = "#FF00FF"
        \\
    , &parsed);

    try std.testing.expectEqual(rgb(0x0B, 0x0F, 0x0E), parsed.background);
    try std.testing.expectEqual(rgb(0x12, 0x19, 0x17), parsed.panel);
    try std.testing.expectEqual(rgba(0x4F, 0xD1, 0x8B, 0x29), parsed.accent_dim);
    try std.testing.expectEqual(rgb(0xF0, 0xB4, 0x50), parsed.warning);
    try std.testing.expectEqual(rgb(0xF0, 0x7A, 0x70), parsed.diff_remove);
}

test "theme source names parse with legacy aliases" {
    try std.testing.expectEqual(ThemeSource.auto, ThemeSource.parse("auto").?);
    try std.testing.expectEqual(ThemeSource.verde_dark, ThemeSource.parse("verde-dark").?);
    try std.testing.expectEqual(ThemeSource.verde_light, ThemeSource.parse(" Verde_Light ").?);
    try std.testing.expectEqual(ThemeSource.verde_legacy, ThemeSource.parse("verde-legacy").?);
    try std.testing.expectEqual(ThemeSource.verde_legacy, ThemeSource.parse("default").?);
    try std.testing.expectEqual(ThemeSource.verde_legacy, ThemeSource.parse("verde").?);
    try std.testing.expectEqual(ThemeSource.omarchy, ThemeSource.parse("OMARCHY").?);
    try std.testing.expect(ThemeSource.parse("solarized") == null);
    for (ThemeSource.builtin_choices) |source| {
        try std.testing.expectEqual(source, ThemeSource.parse(source.configName()).?);
    }
}

test "omarchy theme stamp changes when the theme directory is swapped in" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    try tmp.dir.createDirPath(io, "theme");
    try tmp.dir.writeFile(io, .{ .sub_path = "theme/colors.toml", .data = "accent = \"#4FD18B\"\n" });
    const before = stampFile(tmp.dir, "theme/colors.toml");
    try std.testing.expect(before.inode != 0);
    try std.testing.expect(std.meta.eql(before, stampFile(tmp.dir, "theme/colors.toml")));

    // omarchy-theme-set: stage next-theme, remove the current one, rename.
    try tmp.dir.createDirPath(io, "next-theme");
    try tmp.dir.writeFile(io, .{ .sub_path = "next-theme/colors.toml", .data = "accent = \"#4FD18B\"\n" });
    try tmp.dir.deleteTree(io, "theme");
    try tmp.dir.rename("next-theme", tmp.dir, "theme", io);
    try std.testing.expect(!std.meta.eql(before, stampFile(tmp.dir, "theme/colors.toml")));

    try std.testing.expect(std.meta.eql(OmarchyThemeStamp{}, stampFile(tmp.dir, "missing/colors.toml")));
}

test "raise and sink follow the palette polarity" {
    const saved = current_colors;
    defer current_colors = saved;

    current_colors = verde_dark_colors;
    try std.testing.expect(relativeLuma(raise(current_colors.panel_alt, 0.08)) > relativeLuma(current_colors.panel_alt));
    try std.testing.expect(relativeLuma(sink(current_colors.panel_alt, 0.08)) < relativeLuma(current_colors.panel_alt));

    current_colors = verde_light_colors;
    try std.testing.expect(relativeLuma(raise(current_colors.panel, 0.08)) < relativeLuma(current_colors.panel));
    try std.testing.expect(relativeLuma(sink(current_colors.panel_alt, 0.03)) > relativeLuma(current_colors.panel_alt));
}

test "readable text tiers clear the contrast floors on Omarchy-derived palettes" {
    var parsed: ThemeColors = verde_legacy_colors;
    applyOmarchyColorsToml(
        \\accent = "#e68e0d"
        \\muted = "#333333"
        \\background = "#121212"
        \\lighter_background = "#1e1e1e"
        \\foreground = "#bebebe"
        \\dark_foreground = "#555555"
        \\light_foreground = "#8a8a8d"
        \\
    , &parsed);
    try std.testing.expect(contrastRatio(parsed.text_subtle, parsed.panel_alt) < 4.5);
    ensureReadableTextTiers(&parsed);
    for ([_][4]f32{ parsed.background, parsed.panel, parsed.panel_alt }) |surface| {
        try std.testing.expect(contrastRatio(parsed.text_subtle, surface) >= 4.5);
        try std.testing.expect(contrastRatio(parsed.text_muted, surface) >= contrastRatio(parsed.text_subtle, surface));
    }

    // Approved built-in palettes already clear the floors and stay untouched.
    var light = verde_light_colors;
    ensureReadableTextTiers(&light);
    try std.testing.expectEqual(verde_light_colors.text_subtle, light.text_subtle);
    // The light ladder's rungs stay visibly apart: brightest white reading canvas
    // (`background`) > soft-tinted chrome (`panel`) > recessed code/tool wells (`panel_alt`).
    try std.testing.expect(relativeLuma(verde_light_colors.background) > relativeLuma(verde_light_colors.panel));
    try std.testing.expect(relativeLuma(verde_light_colors.panel) > relativeLuma(verde_light_colors.panel_alt));
    try std.testing.expect(contrastRatio(verde_light_colors.background, verde_light_colors.panel_alt) >= 1.12);
    for ([_]ThemeColors{ verde_dark_colors, verde_light_colors, verde_legacy_colors }) |palette_colors| {
        var tiers = palette_colors;
        ensureReadableTextTiers(&tiers);
        try std.testing.expect(contrastRatio(tiers.text_subtle, tiers.panel_alt) >= 4.5);
        try std.testing.expect(contrastRatio(tiers.text, userBubbleFillFor(tiers)) >= 4.5);
    }
}

test "user bubble code and image fills stay readable and distinct in every built-in theme" {
    const saved = current_colors;
    defer current_colors = saved;
    for ([_]ThemeColors{ verde_dark_colors, verde_light_colors, verde_legacy_colors }) |palette_colors| {
        current_colors = palette_colors;
        const bubble = userBubbleFill();
        const code = userBubbleCodeFill();
        // Code text (primary and muted tiers) keeps 4.5:1 on the code fill.
        try std.testing.expect(contrastRatio(current_colors.text, code) >= 4.5);
        try std.testing.expect(contrastRatio(current_colors.text_muted, code) >= 4.5);
        // A visible but quiet step from the bubble, never the pane colour.
        try std.testing.expect(contrastRatio(code, bubble) > 1.02);
        try std.testing.expect(!std.meta.eql(code, current_colors.background));
        try std.testing.expect(!std.meta.eql(userBubbleInsetFill(), current_colors.background));
    }
}

test "status roles keep their hue band when a theme swaps ANSI slots" {
    // matte-black: green slot is amber, yellow slot is red.
    const amber = withRoleHue(comptime hexColor("#FFC107"), 75.0, 170.0, 142.0);
    try std.testing.expect(hueDegrees(amber).? > 120.0 and hueDegrees(amber).? < 160.0);
    const red_warning = withRoleHue(comptime hexColor("#b91c1c"), 25.0, 70.0, 40.0);
    try std.testing.expect(hueDegrees(red_warning).? > 30.0 and hueDegrees(red_warning).? < 50.0);
    // In-band colours are untouched.
    const green = comptime hexColor("#4FD18B");
    try std.testing.expectEqual(green, withRoleHue(green, 75.0, 170.0, 142.0));
}

test "running status never shares success's hue" {
    // Verde Dark/Light are green-accented: running must leave the green band.
    for ([_]ThemeColors{ verde_dark_colors, verde_light_colors, verde_legacy_colors }) |palette_colors| {
        const success_hue = hueDegrees(withRoleHue(palette_colors.diff_add, 75.0, 170.0, 142.0)).?;
        const running_hue = hueDegrees(statusRunningFor(palette_colors)).?;
        try std.testing.expect(hueDistance(running_hue, success_hue) >= STATUS_HUE_MIN_SEPARATION);
    }
    // An amber accent (Omarchy) already differs from green and stays the accent.
    var amber = verde_dark_colors;
    amber.accent = comptime hexColor("#e68e0d");
    try std.testing.expectEqual(amber.accent, statusRunningFor(amber));
    // Green warning too: fall back to an info hue.
    var all_green = verde_dark_colors;
    all_green.warning = comptime hexColor("#4FD18B");
    const info_hue = hueDegrees(statusRunningFor(all_green)).?;
    try std.testing.expect(@abs(info_hue - STATUS_INFO_HUE) < 2.0);
}

test "shared ui design tokens enforce crisp whole-pixel strokes and readable states across themes" {
    const saved = current_colors;
    const saved_scale = current_ui_scale;
    const saved_font = current_font_size;
    defer {
        current_colors = saved;
        syncLegacyColors();
        applyTheme(saved_scale);
        setFontSize(saved_font);
    }
    for ([_]f32{ 1.0, 1.25, 1.5, 2.0 }) |scale| {
        applyTheme(scale);
        const hairline = ui.hairlineWidth();
        const ring = ui.focusRingWidth();
        try std.testing.expectEqual(@round(hairline), hairline);
        try std.testing.expectEqual(@round(ring), ring);
        try std.testing.expect(hairline >= 1.0);
        try std.testing.expect(ring >= 2.0);
    }
    // Companion chrome gently follows configured `ui.font_size` without unbounded bloat.
    applyTheme(1.0);
    setFontSize(DEFAULT_FONT_SIZE);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), companionScaleFactor(), 0.001);
    setFontSize(26.0);
    try std.testing.expect(companionScaleFactor() > 1.03 and companionScaleFactor() < 1.08);
    setFontSize(48.0);
    try std.testing.expectApproxEqAbs(@as(f32, 1.25), companionScaleFactor(), 0.001);
    setFontSize(DEFAULT_FONT_SIZE);
    const Rect = struct { x: f32, y: f32, w: f32, h: f32 };
    const snapped = ui.snapEdges(Rect{ .x = 10.4, .y = 20.6, .w = 99.7, .h = 30.2 });
    try std.testing.expectEqual(@as(f32, 10.0), snapped.x);
    try std.testing.expectEqual(@as(f32, 21.0), snapped.y);
    try std.testing.expectEqual(@as(f32, 100.0), snapped.w);
    try std.testing.expectEqual(@as(f32, 30.0), snapped.h);

    for ([_]ThemeColors{ verde_dark_colors, verde_light_colors, verde_legacy_colors }) |palette_colors| {
        current_colors = palette_colors;
        syncLegacyColors();
        try std.testing.expect(contrastRatio(ui.primaryButtonText(), ui.primaryButtonFill(false)) >= 4.5);
        try std.testing.expect(!std.meta.eql(ui.surfaceControl(), ui.surfaceControlHover()));
        try std.testing.expect(ui.RADIUS_SM < ui.RADIUS_MD and ui.RADIUS_MD < ui.RADIUS_LG);
        try std.testing.expect(ui.CONTROL_SM < ui.CONTROL_MD and ui.CONTROL_MD < ui.CONTROL_LG);
        try std.testing.expect(ui.FONT_MICRO < ui.FONT_META and ui.FONT_META < ui.FONT_BODY and ui.FONT_BODY < ui.FONT_TITLE);
    }
}
