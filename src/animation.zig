const std = @import("std");
const pixels = @import("pixels.zig");
const Command = @import("command.zig");
const Allocator = std.mem.Allocator;
const Raster = pixels.Raster;
const Animation = @This();
const Frame = struct { raster: Raster, delay: u32 };

frames: std.ArrayList(Frame) = .empty,
current: usize = 0,
mode: enum { stopped, loading, running } = .stopped,
loops: u32 = 0,
completed: u32 = 0,
deadline: ?i64 = null,

pub fn deinit(self: *Animation, alloc: Allocator) void {
    for (self.frames.items) |*frame| frame.raster.deinit(alloc);
    self.frames.deinit(alloc);
}

pub fn raster(self: *const Animation) *Raster {
    return &self.frames.items[self.current].raster;
}

pub fn bytes(self: *const Animation) usize {
    return self.frames.items.len * self.raster().bytes();
}

fn frameAt(self: *Animation, number: u32) !*Frame {
    if (number == 0 or number > self.frames.items.len) return error.NoImage;
    return &self.frames.items[number - 1];
}

fn over(src: u32, dst: u32) u32 {
    const inv = 255 - (src >> 24);
    if (inv == 0) return src;
    if (inv == 255) return dst;
    var result = src;
    inline for (.{ 0, 8, 16, 24 }) |shift| {
        result += ((((dst >> shift) & 255) * inv + 127) / 255) << shift;
    }
    return result;
}

fn blit(dst: *Raster, src: *const Raster, dx: u32, dy: u32, sx: u32, sy: u32, w: u32, h: u32, replace: bool) !void {
    if (w == 0 or h == 0 or w > src.width -| sx or w > dst.width -| dx or
        h > src.height -| sy or h > dst.height -| dy) return error.Malformed;
    if (dst.pixels.ptr == src.pixels.ptr and dx < sx + w and sx < dx + w and dy < sy + h and sy < dy + h)
        return error.Malformed;
    for (0..h) |line| {
        const from = src.pixels[(line + sy) * src.width + sx ..][0..w];
        const to = dst.pixels[(line + dy) * dst.width + dx ..][0..w];
        if (replace) {
            @memcpy(to, from);
        } else {
            for (to, from) |*out, in| out.* = over(in, out.*);
        }
    }
}

pub fn add(self: *Animation, alloc: Allocator, cmd: Command, patch: *const Raster) !void {
    const root = &self.frames.items[0].raster;
    if (patch.indices != null or root.indices != null) return error.Unsupported;
    if (cmd.X > 1) return error.Malformed;
    if (cmd.r != 0) {
        const frame = try self.frameAt(cmd.r);
        try blit(&frame.raster, patch, cmd.x, cmd.y, 0, 0, patch.width, patch.height, cmd.X == 1);
        if (cmd.z != 0) frame.delay = @intCast(@max(0, cmd.z));
    } else {
        if (self.frames.items.len >= 4096) return error.NoSpace;
        const base = if (cmd.c == 0) null else try self.frameAt(cmd.c);
        var canvas: Raster = .{ .width = root.width, .height = root.height, .pixels = try alloc.alloc(u32, root.pixels.len) };
        errdefer canvas.deinit(alloc);
        if (base) |frame| {
            @memcpy(canvas.pixels, frame.raster.pixels);
        } else {
            @memset(canvas.pixels, pixels.premultiply(@truncate(cmd.Y >> 24), @truncate(cmd.Y >> 16), @truncate(cmd.Y >> 8), @truncate(cmd.Y)));
        }
        try blit(&canvas, patch, cmd.x, cmd.y, 0, 0, patch.width, patch.height, cmd.X == 1);
        try self.frames.append(alloc, .{ .raster = canvas, .delay = if (cmd.z == 0) 40 else @intCast(@max(cmd.z, 0)) });
    }
}

pub fn compose(self: *Animation, cmd: Command) !void {
    const src = &(try self.frameAt(cmd.r)).raster;
    const dst = &(try self.frameAt(cmd.c)).raster;
    if (src.indices != null) return error.Unsupported;
    if (cmd.C > 1) return error.Malformed;
    try blit(dst, src, cmd.x, cmd.y, cmd.X, cmd.Y, if (cmd.w != 0) cmd.w else src.width, if (cmd.h != 0) cmd.h else src.height, cmd.C == 1);
}

pub fn control(self: *Animation, cmd: Command) !void {
    if (self.raster().indices != null) return error.Unsupported;
    if (cmd.s > 3) return error.Malformed;
    if (cmd.c > self.frames.items.len or cmd.r > self.frames.items.len) return error.NoImage;
    if (cmd.r != 0 and cmd.z != 0) self.frames.items[cmd.r - 1].delay = @intCast(@max(0, cmd.z));
    if (cmd.c != 0) self.current = cmd.c - 1;
    if (cmd.v != 0) self.loops = cmd.v - 1;
    self.mode = switch (cmd.s) {
        1 => .stopped,
        2 => .loading,
        3 => .running,
        else => self.mode,
    };
    if (self.mode == .stopped) self.completed = 0;
    self.deadline = null;
}

pub fn remove(self: *Animation, alloc: Allocator, number: u32) !void {
    _ = try self.frameAt(number);
    std.debug.assert(self.frames.items.len > 1);
    var removed = self.frames.orderedRemove(number - 1);
    removed.raster.deinit(alloc);
    if (self.current >= number or self.current == self.frames.items.len) self.current -= 1;
    self.deadline = null;
}

/// Return the next wake-up in ms. Loading animations sleep indefinitely at
/// the last frame, and a cycle of zero-delay frames must never busy-loop.
pub fn tick(self: *Animation, now: i64) ?u32 {
    if (self.mode == .stopped or self.frames.items.len == 1) return null;
    var deadline = self.deadline orelse now + self.frames.items[self.current].delay;
    for (0..self.frames.items.len) |_| {
        if (now < deadline) {
            self.deadline = deadline;
            return @intCast(deadline - now);
        }
        if (self.current + 1 == self.frames.items.len) {
            if (self.mode == .loading) {
                self.deadline = deadline;
                return null;
            }
            self.completed +|= 1;
            if (self.loops != 0 and self.completed >= self.loops) {
                self.mode = .stopped;
                self.completed = 0;
                self.deadline = null;
                return null;
            }
            self.current = 0;
        } else self.current += 1;
        deadline += self.frames.items[self.current].delay;
    }
    const delay: u32 = @intCast(@max(0, deadline - now));
    self.deadline = if (delay == 0) null else deadline;
    if (delay != 0) return delay;
    for (self.frames.items) |frame| if (frame.delay != 0) return 1;
    return null;
}

test "partial animation updates, source-over, bounded playback and frame deletion" {
    const a = std.testing.allocator;
    var anim: Animation = .{};
    defer anim.deinit(a);
    try anim.frames.append(a, .{ .raster = .{ .width = 2, .height = 1, .pixels = try a.dupe(u32, &.{ 0xff0000ff, 0xff00ff00 }) }, .delay = 0 });
    var patch = [_]u32{0x80800000};
    try anim.add(a, .{ .c = 1, .z = 20 }, &.{ .width = 1, .height = 1, .pixels = &patch });
    try anim.control(.{ .s = 3, .v = 2, .r = 1, .z = 10 });
    try std.testing.expectEqual(@as(?u32, 10), anim.tick(0));
    try std.testing.expectEqual(@as(?u32, 20), anim.tick(10));
    try std.testing.expectEqualSlices(u32, &.{ 0xff80007f, 0xff00ff00 }, anim.raster().pixels);
    try std.testing.expectEqual(@as(?u32, null), anim.tick(30));
    try std.testing.expectError(error.Malformed, anim.compose(.{ .r = 1, .c = 1 }));
    try anim.compose(.{ .r = 2, .c = 1, .x = 1, .w = 1, .C = 1 });
    try anim.remove(a, 2);
    try std.testing.expectEqualSlices(u32, &.{ 0xff0000ff, 0xff80007f }, anim.raster().pixels);
}
