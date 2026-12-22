//! "🧩 Using skill: X" chips: one under the transcript row (or collapsed tool
//! group) whose call opened the skill, so it shows without unfolding anything.
//!
//! The chips take the space right under the row, above answered questions and
//! companion items; `blockHeight` is what every height pass adds for them. A
//! click opens a companion's own skill in its Skills tab and any other in the
//! read-only file viewer; a skill the host won't show is a plain label.

const std = @import("std");
const palette = @import("palette");

const runtime = @import("runtime.zig");
const theme = @import("theme.zig");
const tooltip = @import("tooltip.zig");
const text_measure = @import("text_measure.zig");
const workspace_strip = @import("workspace_strip.zig");
const companion_ui = @import("companion.zig");
const companion_chat_bits = @import("companion_chat_bits.zig");
const companion_transcript = @import("companion_transcript.zig");
const skills_panel = @import("companion_skills_panel.zig");
const chat_types = @import("../state/chat_types.zig");
const skill_uses = @import("../state/skill_uses.zig");

const CHIP_H_CSS: f32 = 28.0;
const GAP_CSS: f32 = 8.0;
/// Width cap of transcript chips, as for the companion ones.
const MAX_W_CSS: f32 = 680.0;
const PREFIX = "🧩 Using skill: ";

/// Chat a pass draws, for the clicks it registers.
pub const Pass = struct {
    /// Previews and hidden passes draw chips without making them clickable.
    register: bool,
    /// The pane that owns the composer: its chips are keyboard stops.
    live: bool = false,
};

// What each registered hit opens, by hit index. Copied: live rows can go
// away between the frame and the click.
const Slot = struct { index: usize, target: skill_uses.Target };
var slots: std.ArrayList(Slot) = .empty;
var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

/// Cleared with the hits they belong to.
pub fn resetFrame() void {
    slots = .empty;
    _ = arena_state.reset(.retain_capacity);
}

/// Height the chips of rows [start, end) add under them.
pub fn blockHeight(rows: anytype, start: usize, end: usize) f32 {
    var count: usize = 0;
    for (rows[start..end]) |*row| count += row.skill_uses.len;
    return @as(f32, @floatFromInt(count)) * theme.scaledUi(CHIP_H_CSS + GAP_CSS);
}

/// `blockHeight` plus the row gap, for live rows that show nothing else.
pub fn aloneHeight(rows: anytype, start: usize, end: usize) f32 {
    const height = blockHeight(rows, start, end);
    return if (height > 0.0) height + theme.scaledUi(12.0) else 0.0;
}

/// Draws the chips of rows [start, end) from `top` down.
pub fn renderBlock(state: *runtime.AppState, thread: *const chat_types.ChatThread, rows: anytype, start: usize, end: usize, column: palette.Rect, top: f32, clip: palette.Rect, pass: Pass) void {
    if (state.project_controller.projects.items.len == 0) return;
    var y = top + theme.scaledUi(GAP_CSS);
    for (rows[start..end]) |*row| {
        for (row.skill_uses, 0..) |use, use_index| {
            defer y += theme.scaledUi(CHIP_H_CSS + GAP_CSS);
            const rect: palette.Rect = .{ .x = column.x, .y = y, .w = @min(column.w, theme.scaledUi(MAX_W_CSS)), .h = theme.scaledUi(CHIP_H_CSS) };
            const target: skill_uses.Target = .{
                .profile_id = threadHost(thread),
                .workspace_id = state.currentProject().id,
                .thread_id = thread.local_thread_id,
                .tool_call_id = row.tool_call_id orelse "",
                .name = use.name,
                .companion_id = use.companion_id,
                .open = skill_uses.openKind(use),
            };
            renderChip(state, rect, target, use_index, clip, pass);
        }
    }
}

/// The device that ran the chat; the same rule its turns follow.
fn threadHost(thread: *const chat_types.ChatThread) []const u8 {
    const route = thread.pinnedRuntimeRoute() orelse return chat_types.LOCAL_RUNTIME_PROFILE_ID;
    return if (route.runtime_id == null) chat_types.LOCAL_RUNTIME_PROFILE_ID else route.profile_id;
}

fn renderChip(state: *runtime.AppState, bounds: palette.Rect, target: skill_uses.Target, use_index: usize, clip: palette.Rect, pass: Pass) void {
    const visible = bounds.y + bounds.h > clip.y and bounds.y < clip.y + clip.h;
    // Off screen a chip only matters as a keyboard stop.
    if (!visible and !(pass.register and pass.live and target.clickable())) return;
    const label = fitLabel(state, target.name, bounds.w - theme.scaledUi(28.0));
    const chip = companion_transcript.chipRect(bounds, label.text);
    const clickable = pass.register and target.clickable();
    const hit: companion_chat_bits.Hit = .{ .rect = chip, .kind = .skill_use, .index = hitIndex(target, use_index), .live = pass.live, .clip = clip };
    if (clickable) register(hit, target);
    if (!visible) return;
    const over = pass.register and companion_transcript.pointerOver(state, chip, clip);
    companion_transcript.drawChip(state, chip, label.text, clickable and over, false, clip);
    if (over and label.cut) tooltip.queue(state, chip, state.palette_frame_text_arena.allocator().dupe(u8, target.name) catch "");
    if (clickable) companion_chat_bits.drawHitFocusRing(state, hit);
}

pub const Label = struct { text: []const u8, cut: bool };

/// "🧩 Using skill: <name>", the name shortened to fit.
pub fn fitLabel(state: *runtime.AppState, name: []const u8, max_w: f32) Label {
    return fitLabelFont(state, name, max_w, theme.scaledUi(13.0));
}

pub fn fitLabelFont(state: *runtime.AppState, name: []const u8, max_w: f32, font: f32) Label {
    const arena = state.palette_frame_text_arena.allocator();
    const full = std.fmt.allocPrint(arena, PREFIX ++ "{s}", .{name}) catch return .{ .text = "🧩", .cut = true };
    if (text_measure.textWidth(.ui, font, full) <= max_w) return .{ .text = full, .cut = false };
    const buffer = arena.alloc(u8, full.len + 3) catch return .{ .text = "🧩", .cut = true };
    return .{ .text = workspace_strip.ellipsize(buffer, full, @max(max_w, 0.0), font, .ui), .cut = true };
}

/// Names the recorded use, not its place, so keyboard focus stays on a chip
/// while the transcript scrolls or its live turn is saved.
fn hitIndex(target: skill_uses.Target, use_index: usize) usize {
    var hasher = std.hash.Wyhash.init(0x736b_696c);
    for ([_][]const u8{ target.workspace_id, target.thread_id, target.tool_call_id, target.name }) |part| {
        hasher.update(part);
        hasher.update(&.{0});
    }
    hasher.update(std.mem.asBytes(&use_index));
    return @truncate(hasher.final());
}

fn register(hit: companion_chat_bits.Hit, target: skill_uses.Target) void {
    const arena = arena_state.allocator();
    const owned = target.dupe(arena) catch return;
    slots.append(arena, .{ .index = hit.index, .target = owned }) catch return;
    companion_chat_bits.registerHit(hit);
}

/// A click, or Enter/Space on the chip's keyboard stop.
pub fn activate(state: *runtime.AppState, index: usize) void {
    const target = for (slots.items) |slot| {
        if (slot.index == index) break slot.target;
    } else return;
    open(state, target);
}

/// Opens what the chip promises. The skill's text always comes from the
/// chat's own host, which refuses one companion's skill in another's chat.
pub fn open(state: *runtime.AppState, target: skill_uses.Target) void {
    if (!target.clickable()) return;
    state.markDirty();
    if (target.open == .companion) {
        if (companionIndex(state, target)) |index| {
            companion_ui.openFullView(state, index, .skills);
            skills_panel.requestOpen(state, index, target.name);
            return;
        }
        // No Skills tab to show it in; the chat may still read it.
        if (target.tool_call_id.len == 0) return state.setSidebarNotice("This companion is no longer available.");
    }
    state.openSkillInViewer(target);
}

fn companionIndex(state: *runtime.AppState, target: skill_uses.Target) ?usize {
    if (!state.isCompanionEnabled()) return null;
    const local = std.mem.eql(u8, target.profile_id, chat_types.LOCAL_RUNTIME_PROFILE_ID);
    for (state.companion_roster.entries[0..state.companion_roster.count], 0..) |*entry, index| {
        if (!entry.id.eql(target.companion_id) or entry.is_remote == local) continue;
        if (local or entry.profile_id.eql(target.profile_id)) return index;
    }
    return null;
}
