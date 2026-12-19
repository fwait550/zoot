const std = @import("std");
const Terminal = @import("zoot").Terminal;
const CellSize = @import("zoot").Graphics.CellSize;
const Trail = @import("trail.zig");
const Cursor = @This();

pub const Unfocused = enum { steady, blink };
pub const Options = struct {
    unfocused: Unfocused = .steady,
    unfocused_style: ?Terminal.CursorStyle = .hollow,
    blink_rate: u16 = 550,
    beam_width: u16 = 2,
    beam_height_percent: u16 = 95,
    trail: Trail.Options = .{},

    fn beamSize(self: Options, cell: CellSize) CellSize {
        return .{
            .width = @min(self.beam_width, cell.width),
            .height = @max(1, (cell.height * self.beam_height_percent + 50) / 100),
        };
    }
};

pub const Frame = struct {
    shape: ?Terminal.CursorStyle,
    beam_size: CellSize,
    blink_on: bool,
    blink_wait: u32,
    blinking: bool,
    trail: *const Trail,
    trail_wait: ?u32,

    pub fn next(self: Frame, blinking_text: bool) ?u32 {
        if (!self.blinking and !blinking_text) return self.trail_wait;
        return @min(self.blink_wait, self.trail_wait orelse self.blink_wait);
    }
};

trail: Trail = .{},
epoch: ?i64 = null,
alternate: bool = false,

/// Sample only positions that will be displayed, never intermediate cursor
/// moves made while an application repaints its screen in one PTY batch.
pub fn frame(self: *Cursor, term: *Terminal, now: i64, focused: bool, composing: bool, opts: Options) Frame {
    if (self.alternate != term.using_alt) self.* = .{ .alternate = term.using_alt };
    const s = term.screen();
    const cur = &s.cursor;
    const visible = s.caret.visible and term.view == 0 and !composing;
    const point: ?Trail.Point = if (focused and visible) .{ .x = cur.x, .y = cur.y } else null;
    if (self.epoch == null or !std.meta.eql(point, self.trail.cursor)) self.epoch = now;
    const rate: u32 = opts.blink_rate;
    const phase: u32 = @intCast(@mod(now - self.epoch.?, 2 * rate));
    const blinking = visible and (if (focused) s.caret.blink else opts.unfocused == .blink);
    const shape = if (focused) s.caret.shape else opts.unfocused_style orelse s.caret.shape;
    return .{
        .shape = if (!visible or (blinking and phase >= rate)) null else shape,
        .beam_size = opts.beamSize(term.size),
        .blink_on = phase < rate,
        .blink_wait = rate - phase % rate,
        .blinking = blinking,
        .trail = &self.trail,
        .trail_wait = self.trail.update(now, point, opts.trail),
    };
}

test "beam geometry rounds to whole pixels and stays inside a zoomed-out cell" {
    const opts: Options = .{ .beam_width = 2, .beam_height_percent = 95 };
    try std.testing.expectEqual(CellSize{ .width = 2, .height = 21 }, opts.beamSize(.{ .width = 8, .height = 22 }));
    const tiny: Options = .{ .beam_width = 8, .beam_height_percent = 1 };
    try std.testing.expectEqual(CellSize{ .width = 3, .height = 1 }, tiny.beamSize(.{ .width = 3, .height = 9 }));
}

test "losing focus mid-blink immediately reveals the outline and cancels an active trail" {
    var term = try Terminal.init(std.testing.allocator, 20, 5, .{ .width = 8, .height = 16 }, .{});
    defer term.deinit();
    var cursor: Cursor = .{};
    const opts: Options = .{ .blink_rate = 50, .trail = .{ .duration_ms = 200 } };
    try std.testing.expect(cursor.frame(&term, 0, true, false, opts).shape == .beam);
    try term.feed("\x1b[10C");
    _ = cursor.frame(&term, 10, true, false, opts);
    const off = cursor.frame(&term, 60, true, false, opts);
    try std.testing.expect(off.shape == null and off.trail_wait != null);
    for ([_]i64{ 61, 111, 161 }) |now| {
        const idle = cursor.frame(&term, now, false, false, opts);
        try std.testing.expect(idle.shape == .hollow and idle.next(false) == null);
    }
    const back = cursor.frame(&term, 162, true, false, opts);
    try std.testing.expect(back.shape == .beam and back.trail_wait == null);
}

test "unfocused blink is independent of DECSCUSR; hidden and inactive cursors leave no trail" {
    var term = try Terminal.init(std.testing.allocator, 20, 5, .{ .width = 8, .height = 16 }, .{ .style = .beam, .blink = false });
    defer term.deinit();
    var cursor: Cursor = .{};
    const opts: Options = .{ .unfocused = .blink, .blink_rate = 100, .unfocused_style = null };
    try std.testing.expect(cursor.frame(&term, 0, true, false, opts).next(false) == null);
    try std.testing.expect(cursor.frame(&term, 100, false, false, opts).shape == .beam);
    try std.testing.expect(cursor.frame(&term, 200, false, false, opts).shape == null);
    try term.feed("\x1b[6C\x1b[3 q");
    const steady = cursor.frame(&term, 350, false, false, .{ .blink_rate = 100 });
    try std.testing.expect(steady.shape == .hollow and steady.next(false) == null);
    const refocused = cursor.frame(&term, 360, true, false, opts);
    try std.testing.expect(refocused.shape == .underline and refocused.trail_wait == null);
    try term.feed("\x1b[?25l\x1b[5C");
    try std.testing.expect(cursor.frame(&term, 380, true, false, opts).next(false) == null);
    try term.feed("\x1b[?25h\x1b[?1049h");
    try std.testing.expect(cursor.frame(&term, 400, true, false, opts).trail_wait == null);
}
