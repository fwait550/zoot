const std = @import("std");
const c = @import("c");
const Trail = @This();

pub const Point = struct { x: usize, y: usize };
pub const Options = struct { threshold: u16 = 2, duration_ms: u16 = 180 };

cursor: ?Point = null,
motion: ?struct {
    started_ms: i64,
    start: Frame,
    current: Frame,
} = null,

// Displacement from the real caret, in cells. Each corner (u,v) in {±1}²
// gets the center offset plus (xx*u + xy*v, xy*u + yy*v) of stretch.
const Frame = struct {
    x: f64 = 0,
    y: f64 = 0,
    xx: f64 = 0,
    xy: f64 = 0,
    yy: f64 = 0,
    opacity: f64 = 1,

    fn sample(start: Frame, t: f64) Frame {
        // Two ease-out curves with a 4:1 initial speed ratio. Unlike a pure
        // exponential, both arrive with zero velocity at the deadline.
        const rear = (1 - t) * (1 - t);
        const front = rear * rear * rear * rear;
        const center = (rear + front) * 0.5;
        const distance_cells = @abs(start.x) + @abs(start.y);
        const stretch = if (distance_cells == 0) 0 else (rear - front) * 0.5 / distance_cells;

        // Project each corner onto the travel axis. The nearest corner leads,
        // the opposite one lags, and the other two interpolate between them.
        // Decaying the previous stretch separately keeps the quad convex even
        // through a reversal or a turn while it is still extended.
        return .{
            .x = start.x * center,
            .y = start.y * center,
            .xx = start.xx * front + stretch * start.x * start.x,
            .xy = start.xy * front + stretch * start.x * start.y,
            .yy = start.yy * front + stretch * start.y * start.y,
            .opacity = (1 - (1 - start.opacity) * front) * (1 - t * t),
        };
    }

    // Map a unit square centered at zero to the deformed caret. Keep the
    // original pixel dimensions, including a one-pixel beam or low underline.
    fn transform(frame: Frame, w: f64, h: f64, head: c.cairo_rectangle_t) c.cairo_matrix_t {
        return .{
            .x0 = head.x + head.width * 0.5 + frame.x * w,
            .y0 = head.y + head.height * 0.5 + frame.y * h,
            .xx = head.width * 0.5 + frame.xx * w,
            .xy = frame.xy * w,
            .yx = frame.xy * h,
            .yy = head.height * 0.5 + frame.yy * h,
        };
    }
};

pub fn reset(self: *Trail) void {
    self.* = .{};
}

fn distance(a: usize, b: usize) usize {
    return @max(a, b) - @min(a, b);
}

pub fn update(self: *Trail, now_ms: i64, point: ?Point, opts: Options) ?u32 {
    const to = point orelse {
        self.reset();
        return null;
    };
    const previous = self.cursor;
    self.cursor = to;
    const from = previous orelse return null;
    if (opts.duration_ms == 0) {
        self.motion = null;
        return null;
    }

    const jump = @max(distance(from.x, to.x), distance(from.y, to.y));
    if (self.motion) |*motion| {
        const elapsed = @max(0, now_ms - motion.started_ms);
        if (elapsed < opts.duration_ms) {
            motion.current = motion.start.sample(float(elapsed) / float(opts.duration_ms));
            if (jump == 0) return @intCast(@min(16, opts.duration_ms - elapsed));
        } else self.motion = null;
    }
    if (self.motion == null and jump <= opts.threshold) return null;

    // Rebase the sampled geometry, not the last cursor cell. Small movements
    // can steer a live trail but cannot start one on their own.
    var start = if (self.motion) |*motion| motion.current else Frame{};
    start.x += float(from.x) - float(to.x);
    start.y += float(from.y) - float(to.y);
    self.motion = .{ .started_ms = now_ms, .start = start, .current = start };
    return @min(16, opts.duration_ms);
}

fn float(value: anytype) f64 {
    return @floatFromInt(value);
}

fn extents(m: c.cairo_matrix_t) c.cairo_rectangle_t {
    const dx = m.xx + @abs(m.xy);
    const dy = m.yy + @abs(m.yx);
    const x = @floor(m.x0 - dx) - 1;
    const y = @floor(m.y0 - dy) - 1;
    return .{ .x = x, .y = y, .width = @ceil(m.x0 + dx) + 1 - x, .height = @ceil(m.y0 + dy) + 1 - y };
}

pub fn bounds(self: *const Trail, cell_width: f64, cell_height: f64, head: c.cairo_rectangle_t) ?c.cairo_rectangle_t {
    const motion = if (self.motion) |*motion| motion else return null;
    return extents(motion.current.transform(cell_width, cell_height, head));
}

pub fn draw(self: *const Trail, cr: *c.cairo_t, cell_width: f64, cell_height: f64, head: c.cairo_rectangle_t, rgb: u32) void {
    const motion = if (self.motion) |*motion| motion else return;
    const matrix = motion.current.transform(cell_width, cell_height, head);
    const area = extents(matrix);

    // Cairo's saved graphics state does not include the current path.
    const path = if (c.cairo_has_current_point(cr) != 0) c.cairo_copy_path(cr) else null;
    defer if (path) |saved| {
        c.cairo_append_path(cr, saved);
        c.cairo_path_destroy(saved);
    };
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_new_path(cr);
    if (area.x < head.x + head.width and area.x + area.width > head.x and
        area.y < head.y + head.height and area.y + area.height > head.y)
    {
        // Keep the actual cursor (and any inverted glyph inside it) intact.
        c.cairo_set_fill_rule(cr, c.CAIRO_FILL_RULE_EVEN_ODD);
        c.cairo_rectangle(cr, area.x, area.y, area.width, area.height);
        c.cairo_rectangle(cr, head.x, head.y, head.width, head.height);
        c.cairo_clip(cr);
    }
    c.cairo_transform(cr, &matrix);
    c.cairo_rectangle(cr, -1, -1, 2, 2);
    const r = float(rgb >> 16) / 255;
    const g = float(rgb >> 8 & 255) / 255;
    const b = float(rgb & 255) / 255;
    c.cairo_set_source_rgba(cr, r, g, b, 0.35 * motion.current.opacity);
    c.cairo_fill(cr);
}

test "threshold is strict on each axis and measured from the last displayed cell" {
    var trail: Trail = .{};
    try std.testing.expectEqual(null, trail.update(0, .{ .x = 4, .y = 2 }, .{}));
    try std.testing.expectEqual(null, trail.update(1, .{ .x = 2, .y = 4 }, .{}));
    try std.testing.expectEqual(null, trail.update(2, .{ .x = 1, .y = 4 }, .{}));
    try std.testing.expectEqual(16, trail.update(3, .{ .x = 1, .y = 1 }, .{}));
    try std.testing.expectEqual(null, trail.update(183, .{ .x = 2, .y = 1 }, .{}));
    try std.testing.expectEqual(16, trail.update(184, .{ .x = 3, .y = 1 }, .{ .threshold = 0 }));
}

test "the leading edge pulls ahead gradually and the trail settles at the deadline" {
    var trail: Trail = .{};
    const to: Point = .{ .x = 10, .y = 1 };
    const beam: c.cairo_rectangle_t = .{ .x = 80, .y = 16, .width = 1, .height = 16 };
    const opts: Options = .{ .duration_ms = 100 };
    _ = trail.update(0, .{ .x = 0, .y = 1 }, opts);
    try std.testing.expectEqual(null, trail.bounds(8, 16, beam));
    try std.testing.expectEqual(16, trail.update(100, to, opts));
    const initial = trail.bounds(8, 16, beam).?;
    try std.testing.expect(initial.x <= 0 and initial.x + initial.width < 8);
    try std.testing.expectEqual(16, trail.update(110, to, opts));
    const moving = trail.bounds(8, 16, beam).?;
    try std.testing.expect(moving.x > 0 and moving.width > initial.width and moving.x + moving.width < beam.x);
    try std.testing.expectEqual(1, trail.update(199, to, opts));
    const resting = trail.bounds(8, 16, beam).?;
    try std.testing.expect(resting.x > 76 and resting.width < moving.width);
    try std.testing.expectEqual(null, trail.update(200, to, opts));
    try std.testing.expectEqual(null, trail.bounds(8, 16, beam));
    try std.testing.expectEqual(null, trail.update(201, to, .{ .threshold = 0 }));
}

fn beamAt(p: Point) c.cairo_rectangle_t {
    return .{ .x = float(p.x) * 8, .y = float(p.y) * 16, .width = 1, .height = 16 };
}

test "diagonal reversal, one-cell steering and turns preserve all four corners between ticks" {
    var trail: Trail = .{};
    const a: Point = .{ .x = 0, .y = 12 };
    const b: Point = .{ .x = 20, .y = 0 };
    _ = trail.update(0, a, .{});
    _ = trail.update(10, b, .{});
    var now: i64 = 10;
    for ([_]Point{ a, .{ .x = 1, .y = 12 }, .{ .x = 18, .y = 12 }, b, a }) |next| {
        now += 25;
        var uninterrupted = trail;
        const old = trail.cursor.?;
        _ = uninterrupted.update(now, old, .{});
        const before = uninterrupted.motion.?.current;
        const expected = before.transform(8, 16, beamAt(old));
        try std.testing.expectEqual(16, trail.update(now, next, .{}));
        const after = trail.motion.?.current;
        const actual = after.transform(8, 16, beamAt(next));
        inline for (.{ "x0", "y0", "xx", "xy", "yx", "yy" }) |field| {
            try std.testing.expectApproxEqAbs(@field(expected, field), @field(actual, field), 1e-9);
        }
        try std.testing.expectEqual(before.opacity, after.opacity);
        try std.testing.expect(actual.xx * actual.yy > actual.xy * actual.yx);
    }
    try std.testing.expectEqual(10, trail.update(now + 170, a, .{}));
    try std.testing.expectEqual(null, trail.update(now + 180, a, .{}));
}

test "hidden, reset and disabled states discard active motion" {
    var trail: Trail = .{};
    const a: Point = .{ .x = 0, .y = 0 };
    const b: Point = .{ .x = 8, .y = 0 };
    _ = trail.update(0, a, .{});
    _ = trail.update(1, b, .{});
    try std.testing.expectEqual(null, trail.update(2, null, .{}));
    try std.testing.expectEqual(null, trail.update(3, a, .{}));
    try std.testing.expectEqual(1, trail.update(4, b, .{ .duration_ms = 1 }));
    try std.testing.expectEqual(null, trail.update(4, a, .{ .duration_ms = 0 }));
    try std.testing.expectEqual(null, trail.bounds(8, 16, beamAt(a)));
    try std.testing.expectEqual(null, trail.update(5, a, .{}));
    _ = trail.update(6, b, .{});
    trail.reset();
    try std.testing.expectEqual(null, trail.update(7, a, .{}));
}

test "horizontal beam blends over the background, excludes the caret and preserves the caller's path" {
    var pixels = std.mem.zeroes([16][64]u32);
    const surface = c.cairo_image_surface_create_for_data(@ptrCast(&pixels), c.CAIRO_FORMAT_ARGB32, 64, 16, 64 * 4);
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface).?;
    defer c.cairo_destroy(cr);
    c.cairo_set_source_rgb(cr, 1, 0, 0);
    c.cairo_paint(cr);
    c.cairo_set_source_rgb(cr, 0, 0, 1);
    c.cairo_rectangle(cr, 0, 0, 2, 2);

    var trail: Trail = .{};
    const to: Point = .{ .x = 7, .y = 0 };
    _ = trail.update(0, .{ .x = 0, .y = 0 }, .{});
    _ = trail.update(1, to, .{});
    _ = trail.update(91, to, .{});
    trail.draw(cr, 8, 16, beamAt(to), 0xffffff);
    c.cairo_fill(cr);
    c.cairo_surface_flush(surface);
    try std.testing.expectEqual(0xff0000ff, pixels[0][0]);
    try std.testing.expectEqual(0xffff0000, pixels[8][56]);
    const blended = pixels[8][55];
    try std.testing.expect(blended > 0xffff0000 and blended < 0xffff8080);
    try std.testing.expectEqual(blended, pixels[0][55]);
    try std.testing.expectEqual(blended, pixels[15][55]);
}

test "vertical beam and horizontal underline stay aligned to their thin dimension" {
    var pixels: [80][64]u32 = @splat(@splat(0));
    const surface = c.cairo_image_surface_create_for_data(@ptrCast(&pixels), c.CAIRO_FORMAT_ARGB32, 64, 80, 64 * 4);
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface).?;
    defer c.cairo_destroy(cr);
    var trail: Trail = .{};
    const down: Point = .{ .x = 1, .y = 4 };
    _ = trail.update(0, .{ .x = 1, .y = 0 }, .{});
    _ = trail.update(1, down, .{});
    _ = trail.update(91, down, .{});
    trail.draw(cr, 8, 16, beamAt(down), 0xffffff);
    c.cairo_surface_flush(surface);
    try std.testing.expect(pixels[63][8] != 0 and pixels[64][8] == 0);
    try std.testing.expect(pixels[63][7] == 0 and pixels[63][9] == 0);

    trail.reset();
    const right: Point = .{ .x = 7, .y = 0 };
    _ = trail.update(0, .{ .x = 0, .y = 0 }, .{});
    _ = trail.update(1, right, .{});
    _ = trail.update(91, right, .{});
    trail.draw(cr, 8, 16, .{ .x = 56, .y = 14, .width = 8, .height = 2 }, 0x89b4fa);
    c.cairo_surface_flush(surface);
    try std.testing.expect(pixels[15][55] != 0 and pixels[14][55] != 0);
    try std.testing.expect(pixels[13][55] == 0 and pixels[16][55] == 0);
}

test "diagonal block damage encloses all antialiased pixels with a margin" {
    var pixels: [96][96]u32 = @splat(@splat(0));
    const surface = c.cairo_image_surface_create_for_data(@ptrCast(&pixels), c.CAIRO_FORMAT_ARGB32, 96, 96, 96 * 4);
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface).?;
    defer c.cairo_destroy(cr);
    var trail: Trail = .{};
    const to: Point = .{ .x = 10, .y = 1 };
    const block: c.cairo_rectangle_t = .{ .x = 80, .y = 16, .width = 8, .height = 16 };
    _ = trail.update(0, .{ .x = 1, .y = 4 }, .{});
    _ = trail.update(1, to, .{});
    _ = trail.update(33, to, .{});
    const area = trail.bounds(8, 16, block).?;
    trail.draw(cr, 8, 16, block, 0xffffff);
    c.cairo_surface_flush(surface);
    var painted: usize = 0;
    for (&pixels, 0..) |*row, y| {
        for (row, 0..) |pixel, x| {
            if (pixel == 0) continue;
            painted += 1;
            try std.testing.expect(float(x) >= area.x + 1 and float(x) + 1 <= area.x + area.width - 1);
            try std.testing.expect(float(y) >= area.y + 1 and float(y) + 1 <= area.y + area.height - 1);
        }
    }
    try std.testing.expect(painted > 8 * 16 and float(painted) < area.width * area.height * 0.7);
}
