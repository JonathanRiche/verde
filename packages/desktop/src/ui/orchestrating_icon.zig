//! The "orchestrating" row icon: one node branching to two.

const std = @import("std");
const palette = @import("palette");

const runtime = @import("runtime.zig");
const theme = @import("theme.zig");

/// Edge of the icon's square, and its space before the row's trailing column.
pub const SIZE_CSS: f32 = 13.0;
pub const GAP_CSS: f32 = 6.0;

const Geometry = struct {
    nodes: [3]palette.Rect,
    lines: [4]palette.Rect,
};

/// Whole-pixel geometry, so nodes stay round and lines stay sharp at every
/// scale. The nodes, the lines and the square share one parity: centres land
/// on the same pixel grid.
fn geometry(cx: f32, cy: f32, size: f32) Geometry {
    const stroke = @max(@round(size * 0.1), 1.0);
    const node = matchParity(@max(@round(size * 0.31), stroke + 2.0), stroke);
    const edge = matchParity(@round(size), stroke);
    const x = @round(cx - edge * 0.5);
    const y = @round(cy - edge * 0.5);
    const mid_y = y + (edge - node) * 0.5;
    const right_x = x + edge - node;
    const trunk_x = x + @round((edge - stroke) * 0.5);
    const line_dy = (node - stroke) * 0.5;
    return .{
        .nodes = .{
            .{ .x = x, .y = mid_y, .w = node, .h = node },
            .{ .x = right_x, .y = y, .w = node, .h = node },
            .{ .x = right_x, .y = y + edge - node, .w = node, .h = node },
        },
        .lines = .{
            .{ .x = x + node, .y = mid_y + line_dy, .w = trunk_x - x - node, .h = stroke },
            .{ .x = trunk_x, .y = y + line_dy, .w = stroke, .h = edge - node + stroke },
            .{ .x = trunk_x + stroke, .y = y + line_dy, .w = right_x - trunk_x - stroke, .h = stroke },
            .{ .x = trunk_x + stroke, .y = y + edge - node + line_dy, .w = right_x - trunk_x - stroke, .h = stroke },
        },
    };
}

fn matchParity(value: f32, of: f32) f32 {
    return if (@mod(value - of, 2.0) == 0.0) value else value + 1.0;
}

pub fn queue(state: *runtime.AppState, cx: f32, cy: f32, color: palette.Color, clip: palette.Rect) void {
    const g = geometry(cx, cy, theme.scaledUi(SIZE_CSS));
    for (g.lines) |line| state.palette_overlay_batch.roundedRectClipped(state.allocator, line, color, 0.0, clip) catch {};
    for (g.nodes) |node| state.palette_overlay_batch.roundedRectClipped(state.allocator, node, color, node.w * 0.5, clip) catch {};
}

test "orchestrating icon sits on whole pixels and joins its nodes at every scale" {
    for ([_]f32{ 1.0, 1.25, 1.5, 1.75, 2.0, 3.0 }) |scale| for ([_]f32{ 40.0, 40.5, 41.25 }) |cy| {
        const g = geometry(100.0, cy, SIZE_CSS * scale);
        for (g.nodes ++ g.lines) |r| {
            inline for (.{ r.x, r.y, r.w, r.h }) |v| try std.testing.expectEqual(@round(v), v);
            try std.testing.expect(r.w > 0.0 and r.h > 0.0);
        }
        const left, const top, const bottom = g.nodes;
        const trunk = g.lines[1];
        // The trunk is centred on both right-hand nodes and the arms touch them.
        try std.testing.expectEqual(top.y + top.h * 0.5, trunk.y + g.lines[2].h * 0.5);
        try std.testing.expectEqual(bottom.y + bottom.h * 0.5, trunk.y + trunk.h - g.lines[3].h * 0.5);
        try std.testing.expectEqual(left.x + left.w, g.lines[0].x);
        try std.testing.expectEqual(trunk.x, g.lines[0].x + g.lines[0].w);
        try std.testing.expectEqual(top.x, g.lines[2].x + g.lines[2].w);
        try std.testing.expectEqual(left.y + left.h * 0.5, (top.y + bottom.y + bottom.h) * 0.5);
    };
}
