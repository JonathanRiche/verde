//! CPU vector canvas: anti-aliased path fills and round-capped, round-joined strokes into a
//! premultiplied RGBA buffer. For small illustrations (companion avatars) whose curves and
//! arbitrary polygons the instanced GPU pipeline cannot draw without seams: its triangles
//! anti-alias every edge, so a fan or triangulation shows hairline cracks along interior edges
//! and doubles translucent overlaps. Here every shape is one exact signed-area coverage pass
//! (the glyph rasterizer's `drawLine`), curves are flattened in *pixel* space (segment count
//! follows the rendered size), and stroke pieces are unioned before compositing, so translucent
//! strokes never darken at joins. Callers upload the result as an image texture.
//!
//! Coordinates: path units go through an `Affine` into canvas pixels (y down). Fill rule is
//! non-zero. Colours are straight-alpha RGBA in 0..1.

const std = @import("std");
const raster = @import("font/raster.zig");

/// Max distance (px) between a curve or round join and its flattened polyline.
pub const tolerance: f32 = 0.1;

/// 2D affine transform: x' = a*x + c*y + e, y' = b*x + d*y + f (SVG matrix order).
pub const Affine = struct {
    a: f32 = 1,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 1,
    e: f32 = 0,
    f: f32 = 0,

    pub const identity: Affine = .{};

    pub fn fromArray(m: [6]f32) Affine {
        return .{ .a = m[0], .b = m[1], .c = m[2], .d = m[3], .e = m[4], .f = m[5] };
    }

    pub fn translate(x: f32, y: f32) Affine {
        return .{ .e = x, .f = y };
    }

    pub fn scale(sx: f32, sy: f32) Affine {
        return .{ .a = sx, .d = sy };
    }

    /// Rotation by `radians` (positive is clockwise on a y-down canvas, as in SVG).
    pub fn rotate(radians: f32) Affine {
        const cs = @cos(radians);
        const sn = @sin(radians);
        return .{ .a = cs, .b = sn, .c = -sn, .d = cs };
    }

    /// `self` applied after `inner`.
    pub fn mul(self: Affine, inner: Affine) Affine {
        return .{
            .a = self.a * inner.a + self.c * inner.b,
            .b = self.b * inner.a + self.d * inner.b,
            .c = self.a * inner.c + self.c * inner.d,
            .d = self.b * inner.c + self.d * inner.d,
            .e = self.a * inner.e + self.c * inner.f + self.e,
            .f = self.b * inner.e + self.d * inner.f + self.f,
        };
    }

    /// `self` applied around the point (`ox`, `oy`) instead of the origin (CSS transform-origin).
    pub fn around(self: Affine, ox: f32, oy: f32) Affine {
        return translate(ox, oy).mul(self).mul(translate(-ox, -oy));
    }

    pub fn apply(self: Affine, x: f32, y: f32) [2]f32 {
        return .{ self.a * x + self.c * y + self.e, self.b * x + self.d * y + self.f };
    }

    /// Geometric-mean scale; strokes widen by this under non-uniform scales.
    pub fn scaleFactor(self: Affine) f32 {
        return @sqrt(@abs(self.a * self.d - self.b * self.c));
    }
};

/// Path data: one verb byte per segment and its coordinates in order:
/// 'M' x y, 'L' x y, 'Q' cx cy x y, 'C' c1x c1y c2x c2y x y, 'Z'.
pub const Path = struct {
    verbs: []const u8,
    coords: []const f32,
};

/// Dash pattern in path units; `offset` shifts the pattern forward along each subpath
/// (SVG stroke-dashoffset). Dashes restart on every subpath, as in SVG.
pub const Dash = struct {
    on: f32,
    off: f32,
    offset: f32 = 0,
};

const Point = [2]f32;
const Sub = struct { start: usize, len: usize, closed: bool };

pub const Canvas = struct {
    width: u32,
    height: u32,
    /// Premultiplied RGBA, 4 floats per pixel, of the current layer.
    pixels: []f32,
    /// Base buffer first; `pushLayer` stacks group layers on top.
    layers: std.ArrayList([]f32) = .empty,
    lines: std.ArrayList(raster.Line) = .empty,
    points: std.ArrayList(Point) = .empty,
    subs: std.ArrayList(Sub) = .empty,
    dashed: std.ArrayList(Point) = .empty,
    dashed_subs: std.ArrayList(Sub) = .empty,
    accum: std.ArrayList(f32) = .empty,

    pub fn init(gpa: std.mem.Allocator, width: u32, height: u32) !Canvas {
        const pixels = try gpa.alloc(f32, @as(usize, width) * height * 4);
        @memset(pixels, 0);
        var canvas: Canvas = .{ .width = width, .height = height, .pixels = pixels };
        errdefer gpa.free(pixels);
        try canvas.layers.append(gpa, pixels);
        return canvas;
    }

    pub fn deinit(self: *Canvas, gpa: std.mem.Allocator) void {
        for (self.layers.items) |layer| gpa.free(layer);
        self.layers.deinit(gpa);
        self.lines.deinit(gpa);
        self.points.deinit(gpa);
        self.subs.deinit(gpa);
        self.dashed.deinit(gpa);
        self.dashed_subs.deinit(gpa);
        self.accum.deinit(gpa);
    }

    pub fn clear(self: *Canvas) void {
        @memset(self.pixels, 0);
    }

    /// Starts a group layer; draws go to it until `popLayer` composites it with an opacity
    /// (SVG group opacity: overlaps inside the group do not show through each other).
    pub fn pushLayer(self: *Canvas, gpa: std.mem.Allocator) !void {
        const layer = try gpa.alloc(f32, self.pixels.len);
        @memset(layer, 0);
        errdefer gpa.free(layer);
        try self.layers.append(gpa, layer);
        self.pixels = layer;
    }

    pub fn popLayer(self: *Canvas, gpa: std.mem.Allocator, opacity: f32) void {
        if (self.layers.items.len <= 1) return;
        const layer = self.layers.pop().?;
        defer gpa.free(layer);
        self.pixels = self.layers.items[self.layers.items.len - 1];
        const o = std.math.clamp(opacity, 0, 1);
        var i: usize = 0;
        while (i < layer.len) : (i += 4) {
            const sa = layer[i + 3] * o;
            if (sa <= 0) continue;
            const keep = 1 - sa;
            inline for (0..4) |k| self.pixels[i + k] = layer[i + k] * o + self.pixels[i + k] * keep;
        }
    }

    /// Fills `path` (non-zero rule; open subpaths close implicitly).
    pub fn fill(self: *Canvas, gpa: std.mem.Allocator, path: Path, xf: Affine, color: [4]f32) !void {
        if (color[3] <= 0) return;
        try self.flatten(gpa, path, xf);
        self.lines.clearRetainingCapacity();
        for (self.subs.items) |sub| {
            const pts = self.points.items[sub.start..][0..sub.len];
            if (pts.len < 2) continue;
            for (0..pts.len) |i| try self.addLine(gpa, pts[i], pts[(i + 1) % pts.len]);
        }
        try self.composite(gpa, color);
    }

    /// Strokes `path` with round caps and joins; `width` is in path units.
    pub fn stroke(self: *Canvas, gpa: std.mem.Allocator, path: Path, xf: Affine, width: f32, color: [4]f32, dash: ?Dash) !void {
        if (color[3] <= 0 or width <= 0) return;
        try self.flatten(gpa, path, xf);
        const unit = xf.scaleFactor();
        const half = width * unit * 0.5;
        var points = self.points.items;
        var subs = self.subs.items;
        if (dash) |pattern| {
            if (pattern.on > 0 and pattern.off >= 0) {
                try self.applyDash(gpa, .{ .on = pattern.on * unit, .off = pattern.off * unit, .offset = pattern.offset * unit });
                points = self.dashed.items;
                subs = self.dashed_subs.items;
            }
        }
        self.lines.clearRetainingCapacity();
        for (subs) |sub| try self.strokeSub(gpa, points[sub.start..][0..sub.len], sub.closed, half);
        try self.composite(gpa, color);
    }

    /// Writes straight-alpha RGBA8 (the image upload format) into `out` (width*height*4 bytes).
    pub fn toRgba8(self: *const Canvas, out: []u8) void {
        const base = self.layers.items[0];
        var i: usize = 0;
        while (i + 3 < base.len and i + 3 < out.len) : (i += 4) {
            const a = std.math.clamp(base[i + 3], 0, 1);
            if (a <= 0.5 / 255.0) {
                @memset(out[i..][0..4], 0);
                continue;
            }
            inline for (0..3) |k| out[i + k] = @intFromFloat(std.math.clamp(base[i + k] / a, 0, 1) * 255.0 + 0.5);
            out[i + 3] = @intFromFloat(a * 255.0 + 0.5);
        }
    }

    // ---- helpers ----

    fn flatten(self: *Canvas, gpa: std.mem.Allocator, path: Path, xf: Affine) !void {
        self.points.clearRetainingCapacity();
        self.subs.clearRetainingCapacity();
        var ci: usize = 0;
        var cur: Point = .{ 0, 0 };
        var start: Point = .{ 0, 0 };
        var sub_start: usize = 0;
        var open = false;
        for (path.verbs) |verb| {
            if (verb != 'M' and verb != 'Z' and !open) {
                // A drawing command after Z continues from the closed subpath's start.
                sub_start = self.points.items.len;
                try self.points.append(gpa, start);
                cur = start;
                open = true;
            }
            switch (verb) {
                'M' => {
                    if (open) try self.endSub(gpa, sub_start, false);
                    cur = xf.apply(path.coords[ci], path.coords[ci + 1]);
                    ci += 2;
                    start = cur;
                    sub_start = self.points.items.len;
                    try self.points.append(gpa, cur);
                    open = true;
                },
                'L' => {
                    cur = xf.apply(path.coords[ci], path.coords[ci + 1]);
                    ci += 2;
                    try self.points.append(gpa, cur);
                },
                'Q' => {
                    const p1 = xf.apply(path.coords[ci], path.coords[ci + 1]);
                    const p2 = xf.apply(path.coords[ci + 2], path.coords[ci + 3]);
                    ci += 4;
                    const ddx = cur[0] - 2 * p1[0] + p2[0];
                    const ddy = cur[1] - 2 * p1[1] + p2[1];
                    const n = segmentCount(@sqrt(@sqrt(ddx * ddx + ddy * ddy) / (4 * tolerance)), 64);
                    const p0 = cur;
                    for (1..n + 1) |i| {
                        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
                        const mt = 1 - t;
                        try self.points.append(gpa, .{
                            mt * mt * p0[0] + 2 * mt * t * p1[0] + t * t * p2[0],
                            mt * mt * p0[1] + 2 * mt * t * p1[1] + t * t * p2[1],
                        });
                    }
                    cur = p2;
                },
                'C' => {
                    const p1 = xf.apply(path.coords[ci], path.coords[ci + 1]);
                    const p2 = xf.apply(path.coords[ci + 2], path.coords[ci + 3]);
                    const p3 = xf.apply(path.coords[ci + 4], path.coords[ci + 5]);
                    ci += 6;
                    const ax = cur[0] - 2 * p1[0] + p2[0];
                    const ay = cur[1] - 2 * p1[1] + p2[1];
                    const bx = p1[0] - 2 * p2[0] + p3[0];
                    const by = p1[1] - 2 * p2[1] + p3[1];
                    const dd = @sqrt(@max(ax * ax + ay * ay, bx * bx + by * by));
                    const n = segmentCount(@sqrt(0.75 * dd / tolerance), 96);
                    const p0 = cur;
                    for (1..n + 1) |i| {
                        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
                        const mt = 1 - t;
                        const a = mt * mt * mt;
                        const b = 3 * mt * mt * t;
                        const c = 3 * mt * t * t;
                        const d = t * t * t;
                        try self.points.append(gpa, .{
                            a * p0[0] + b * p1[0] + c * p2[0] + d * p3[0],
                            a * p0[1] + b * p1[1] + c * p2[1] + d * p3[1],
                        });
                    }
                    cur = p3;
                },
                'Z' => {
                    if (open) try self.endSub(gpa, sub_start, true);
                    open = false;
                },
                else => return error.InvalidPathVerb,
            }
        }
        if (open) try self.endSub(gpa, sub_start, false);
    }

    fn endSub(self: *Canvas, gpa: std.mem.Allocator, sub_start: usize, closed: bool) !void {
        // Remove repeated points (zero-length segments break join directions).
        const all = self.points.items;
        var w = sub_start;
        for (sub_start..all.len) |i| {
            if (w > sub_start and near(all[w - 1], all[i])) continue;
            all[w] = all[i];
            w += 1;
        }
        var len = w - sub_start;
        if (closed and len > 1 and near(all[sub_start], all[w - 1])) len -= 1;
        self.points.items.len = sub_start + len;
        if (len == 0) return;
        try self.subs.append(gpa, .{ .start = sub_start, .len = len, .closed = closed });
    }

    fn applyDash(self: *Canvas, gpa: std.mem.Allocator, dash: Dash) !void {
        self.dashed.clearRetainingCapacity();
        self.dashed_subs.clearRetainingCapacity();
        const period = dash.on + dash.off;
        if (period <= 0) return;
        for (self.subs.items) |sub| {
            const pts = self.points.items[sub.start..][0..sub.len];
            const count = if (sub.closed) pts.len + 1 else pts.len;
            // Phase within the pattern at the subpath start.
            var phase = @mod(dash.offset, period);
            var in_dash = phase < dash.on;
            var dash_start: usize = 0;
            if (in_dash) {
                dash_start = self.dashed.items.len;
                try self.dashed.append(gpa, pts[0]);
            }
            var i: usize = 1;
            while (i < count) : (i += 1) {
                var a = pts[i - 1];
                const b = pts[i % pts.len];
                var seg = dist(a, b);
                while (seg > 0) {
                    const edge = if (in_dash) dash.on else period;
                    const remaining = edge - phase;
                    if (remaining > seg) {
                        phase += seg;
                        if (in_dash) try self.dashed.append(gpa, b);
                        break;
                    }
                    const t = remaining / seg;
                    const p: Point = .{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t };
                    if (in_dash) {
                        try self.dashed.append(gpa, p);
                        try self.dashed_subs.append(gpa, .{ .start = dash_start, .len = self.dashed.items.len - dash_start, .closed = false });
                        in_dash = false;
                        phase = dash.on;
                    } else {
                        dash_start = self.dashed.items.len;
                        try self.dashed.append(gpa, p);
                        in_dash = true;
                        phase = 0;
                    }
                    seg -= remaining;
                    a = p;
                }
            }
            if (in_dash and self.dashed.items.len > dash_start) {
                try self.dashed_subs.append(gpa, .{ .start = dash_start, .len = self.dashed.items.len - dash_start, .closed = false });
            }
        }
    }

    fn strokeSub(self: *Canvas, gpa: std.mem.Allocator, pts: []const Point, closed: bool, half: f32) !void {
        if (pts.len == 1) {
            // Zero-length subpath: round caps draw a dot.
            return self.addCircle(gpa, pts[0], half);
        }
        const seg_count = if (closed) pts.len else pts.len - 1;
        for (0..seg_count) |i| {
            const p0 = pts[i];
            const p1 = pts[(i + 1) % pts.len];
            const n = normal(p0, p1, half);
            try self.addPolygon(gpa, &.{
                .{ p0[0] + n[0], p0[1] + n[1] },
                .{ p1[0] + n[0], p1[1] + n[1] },
                .{ p1[0] - n[0], p1[1] - n[1] },
                .{ p0[0] - n[0], p0[1] - n[1] },
            });
        }
        // Joins at interior vertices (every vertex when closed); caps at open ends.
        const first: usize = if (closed) 0 else 1;
        const last: usize = if (closed) pts.len else pts.len - 1;
        for (first..last) |i| {
            const prev = pts[(i + pts.len - 1) % pts.len];
            const p = pts[i];
            const next = pts[(i + 1) % pts.len];
            const d1 = unitDir(prev, p);
            const d2 = unitDir(p, next);
            if (d1[0] * d2[0] + d1[1] * d2[1] > 0.94) {
                // Shallow turn (flattened curves): wedges fill the gap as exactly as a round join
                // would at sub-pixel scale, at a fraction of the edges.
                const n1 = normal(prev, p, half);
                const n2 = normal(p, next, half);
                try self.addPolygon(gpa, &.{ p, .{ p[0] + n1[0], p[1] + n1[1] }, .{ p[0] + n2[0], p[1] + n2[1] } });
                try self.addPolygon(gpa, &.{ p, .{ p[0] - n1[0], p[1] - n1[1] }, .{ p[0] - n2[0], p[1] - n2[1] } });
            } else {
                try self.addCircle(gpa, p, half);
            }
        }
        if (!closed) {
            try self.addCircle(gpa, pts[0], half);
            try self.addCircle(gpa, pts[pts.len - 1], half);
        }
    }

    fn addCircle(self: *Canvas, gpa: std.mem.Allocator, c: Point, r: f32) !void {
        if (r <= 0) return;
        const ratio = 1 - tolerance / r;
        const step = if (ratio <= -1) std.math.pi else 2 * std.math.acos(std.math.clamp(ratio, -1, 1));
        const n: usize = @intFromFloat(std.math.clamp(@ceil(2 * std.math.pi / @max(step, 1e-3)), 8, 64));
        var buf: [64]Point = undefined;
        for (0..n) |i| {
            const a = 2 * std.math.pi * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            buf[i] = .{ c[0] + @cos(a) * r, c[1] + @sin(a) * r };
        }
        try self.addPolygon(gpa, buf[0..n]);
    }

    /// Adds a closed contour with positive orientation, so overlapping stroke pieces sum (and
    /// saturate) instead of cancelling.
    fn addPolygon(self: *Canvas, gpa: std.mem.Allocator, pts: []const Point) !void {
        var area: f32 = 0;
        for (0..pts.len) |i| {
            const a = pts[i];
            const b = pts[(i + 1) % pts.len];
            area += a[0] * b[1] - b[0] * a[1];
        }
        if (area >= 0) {
            for (0..pts.len) |i| try self.addLine(gpa, pts[i], pts[(i + 1) % pts.len]);
        } else {
            var i = pts.len;
            while (i > 0) : (i -= 1) try self.addLine(gpa, pts[i % pts.len], pts[i - 1]);
        }
    }

    fn addLine(self: *Canvas, gpa: std.mem.Allocator, a: Point, b: Point) !void {
        if (a[1] == b[1]) return;
        try self.lines.append(gpa, .{ .x0 = a[0], .y0 = a[1], .x1 = b[0], .y1 = b[1] });
    }

    /// Rasterizes the collected lines over their bounding box and composites `color` by the
    /// coverage (|winding| clamped to 1: non-zero fill, unions for same-orientation pieces).
    fn composite(self: *Canvas, gpa: std.mem.Allocator, color: [4]f32) !void {
        if (self.lines.items.len == 0) return;
        var min_x: f32 = std.math.floatMax(f32);
        var min_y: f32 = std.math.floatMax(f32);
        var max_x: f32 = -std.math.floatMax(f32);
        var max_y: f32 = -std.math.floatMax(f32);
        for (self.lines.items) |ln| {
            if (!std.math.isFinite(ln.x0) or !std.math.isFinite(ln.y0) or !std.math.isFinite(ln.x1) or !std.math.isFinite(ln.y1)) return;
            min_x = @min(min_x, @min(ln.x0, ln.x1));
            max_x = @max(max_x, @max(ln.x0, ln.x1));
            min_y = @min(min_y, @min(ln.y0, ln.y1));
            max_y = @max(max_y, @max(ln.y0, ln.y1));
        }
        const wf: f32 = @floatFromInt(self.width);
        const hf: f32 = @floatFromInt(self.height);
        // Coverage left of the canvas still counts (drawLine clamps x into column 0).
        const x0 = std.math.clamp(@floor(min_x), 0, wf);
        const x1 = std.math.clamp(@ceil(max_x), 0, wf);
        const y0 = std.math.clamp(@floor(min_y), 0, hf);
        const y1 = std.math.clamp(@ceil(max_y), 0, hf);
        if (y1 <= y0 or x1 <= x0) return;
        const w: u32 = @intFromFloat(x1 - x0);
        const h: u32 = @intFromFloat(y1 - y0);
        const stride: usize = @as(usize, w) + 2;
        try self.accum.resize(gpa, stride * h + 1);
        const acc = self.accum.items;
        @memset(acc, 0);
        for (self.lines.items) |ln| raster.drawLine(acc, stride, w, h, ln.x0 - x0, ln.y0 - y0, ln.x1 - x0, ln.y1 - y0);

        const a = std.math.clamp(color[3], 0, 1);
        const pr = color[0] * a;
        const pg = color[1] * a;
        const pb = color[2] * a;
        const ox: usize = @intFromFloat(x0);
        const oy: usize = @intFromFloat(y0);
        for (0..h) |row| {
            const src = acc[row * stride ..][0..w];
            var carry: f32 = 0;
            const dst_row = self.pixels[((oy + row) * self.width + ox) * 4 ..][0 .. @as(usize, w) * 4];
            for (src, 0..) |delta, col| {
                carry += delta;
                const cov = @min(@abs(carry), 1.0);
                if (cov <= 0.0005) continue;
                const px = dst_row[col * 4 ..][0..4];
                const keep = 1 - a * cov;
                px[0] = pr * cov + px[0] * keep;
                px[1] = pg * cov + px[1] * keep;
                px[2] = pb * cov + px[2] * keep;
                px[3] = a * cov + px[3] * keep;
            }
        }
    }
};

fn segmentCount(n_f: f32, cap: u32) usize {
    if (!(n_f >= 1)) return 1;
    if (n_f >= @as(f32, @floatFromInt(cap))) return cap;
    return @intFromFloat(@ceil(n_f));
}

fn near(a: Point, b: Point) bool {
    return @abs(a[0] - b[0]) < 1e-4 and @abs(a[1] - b[1]) < 1e-4;
}

fn dist(a: Point, b: Point) f32 {
    return @sqrt((b[0] - a[0]) * (b[0] - a[0]) + (b[1] - a[1]) * (b[1] - a[1]));
}

fn unitDir(a: Point, b: Point) Point {
    const len = dist(a, b);
    if (len <= 0) return .{ 1, 0 };
    return .{ (b[0] - a[0]) / len, (b[1] - a[1]) / len };
}

fn normal(a: Point, b: Point, half: f32) Point {
    const d = unitDir(a, b);
    return .{ -d[1] * half, d[0] * half };
}

// ---- tests ----

fn alphaAt(canvas: *const Canvas, x: u32, y: u32) f32 {
    return canvas.pixels[(y * canvas.width + x) * 4 + 3];
}

fn totalAlpha(canvas: *const Canvas) f32 {
    var sum: f32 = 0;
    var i: usize = 3;
    while (i < canvas.pixels.len) : (i += 4) sum += canvas.pixels[i];
    return sum;
}

test "fill covers an axis-aligned square exactly" {
    const gpa = std.testing.allocator;
    var canvas = try Canvas.init(gpa, 8, 8);
    defer canvas.deinit(gpa);
    try canvas.fill(gpa, .{ .verbs = "MLLLZ", .coords = &.{ 1, 1, 5, 1, 5, 5, 1, 5 } }, .identity, .{ 1, 0, 0, 1 });
    try std.testing.expectApproxEqAbs(@as(f32, 16), totalAlpha(&canvas), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 1), alphaAt(&canvas, 2, 2), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0), alphaAt(&canvas, 6, 6), 0.001);
}

test "fill of a curved path approximates the ellipse area under a transform" {
    const gpa = std.testing.allocator;
    var canvas = try Canvas.init(gpa, 64, 64);
    defer canvas.deinit(gpa);
    const k: f32 = 0.5522847498;
    // Unit circle as four cubics, scaled to r = 20 and moved to the centre.
    const coords = [_]f32{ 1, 0, 1, k, k, 1, 0, 1, -k, 1, -1, k, -1, 0, -1, -k, -k, -1, 0, -1, k, -1, 1, -k, 1, 0 };
    const xf = Affine.translate(32, 32).mul(Affine.scale(20, 20));
    try canvas.fill(gpa, .{ .verbs = "MCCCCZ", .coords = &coords }, xf, .{ 0, 1, 0, 1 });
    try std.testing.expectApproxEqRel(@as(f32, std.math.pi * 400.0), totalAlpha(&canvas), 0.01);
}

test "translucent stroke pieces union instead of doubling at joins" {
    const gpa = std.testing.allocator;
    var canvas = try Canvas.init(gpa, 40, 40);
    defer canvas.deinit(gpa);
    // A sharp zig-zag: segment quads, round joins and caps all overlap near the vertices.
    try canvas.stroke(gpa, .{ .verbs = "MLLL", .coords = &.{ 5, 5, 30, 8, 8, 20, 32, 34 } }, .identity, 4, .{ 1, 1, 1, 0.5 }, null);
    var max_alpha: f32 = 0;
    var i: usize = 3;
    while (i < canvas.pixels.len) : (i += 4) max_alpha = @max(max_alpha, canvas.pixels[i]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), max_alpha, 0.001);
    try std.testing.expect(alphaAt(&canvas, 30, 8) > 0.49);
}

test "dashes leave gaps along the stroke" {
    const gpa = std.testing.allocator;
    var canvas = try Canvas.init(gpa, 40, 8);
    defer canvas.deinit(gpa);
    try canvas.stroke(gpa, .{ .verbs = "ML", .coords = &.{ 2, 4, 38, 4 } }, .identity, 2, .{ 1, 1, 1, 1 }, .{ .on = 4, .off = 4 });
    // Dash 2..6 (caps to 1..7), gap 6..10 (cap-free middle at x = 8).
    try std.testing.expect(alphaAt(&canvas, 4, 4) > 0.99);
    try std.testing.expect(alphaAt(&canvas, 8, 4) < 0.01);
}

test "layers composite with group opacity" {
    const gpa = std.testing.allocator;
    var canvas = try Canvas.init(gpa, 4, 4);
    defer canvas.deinit(gpa);
    try canvas.pushLayer(gpa);
    const square: Path = .{ .verbs = "MLLLZ", .coords = &.{ 0, 0, 4, 0, 4, 4, 0, 4 } };
    try canvas.fill(gpa, square, .identity, .{ 1, 0, 0, 1 });
    try canvas.fill(gpa, square, .identity, .{ 0, 0, 1, 1 });
    canvas.popLayer(gpa, 0.5);
    var out: [64]u8 = undefined;
    canvas.toRgba8(&out);
    // Only the top (blue) shape shows, at half opacity; red does not bleed through.
    try std.testing.expectEqual(@as(u8, 0), out[0]);
    try std.testing.expectEqual(@as(u8, 255), out[2]);
    try std.testing.expectEqual(@as(u8, 128), out[3]);
}
