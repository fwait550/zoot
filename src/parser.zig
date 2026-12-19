//! VT byte stream. A control string is never reinterpreted as printable text,
//! even when it spans PTY reads or exceeds the capture limit.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Event = union(enum) {
    ascii: []const u8,
    unicode: []const u21,
    request_status: []const u8,
    control: u8,
    escape: struct { intermediate: u8, final: u8 },
    csi: struct { params: []const u8, final: u8 },
    osc: []const u8,
    graphics: []const u8,
    cancel_graphics,
};

const State = enum { ground, escape, csi, osc, apc, dcs, ignore };
const Parser = @This();
state: State = .ground,
intermediate: u8 = 0,
string_escape: bool = false,
overflow: bool = false,
buffer: std.ArrayList(u8) = .empty,
utf8: [4]u8 = undefined,
have: u3 = 0,
need: u3 = 0,
// Decode complete sequences in a single pass. Like an ASCII run, this
// slice is borrowed by the terminal only until the next parser call.
decoded: [64]u21 = undefined,

pub fn deinit(self: *Parser, alloc: Allocator) void {
    self.buffer.deinit(alloc);
}

fn enter(self: *Parser, state: State, alloc: Allocator) void {
    self.state = state;
    self.string_escape = false;
    self.intermediate = 0;
    self.overflow = false;
    if (self.buffer.capacity > 65536) self.buffer.clearAndFree(alloc) else self.buffer.clearRetainingCapacity();
}

fn capture(self: *Parser, alloc: Allocator, bytes: []const u8, limit: usize) !void {
    if (self.overflow) return;
    const take = @min(bytes.len, limit - self.buffer.items.len);
    try self.buffer.appendSlice(alloc, bytes[0..take]);
    self.overflow = take < bytes.len;
}

fn finish(self: *Parser) ?Event {
    const state = self.state;
    self.state = .ground;
    self.string_escape = false;
    const data = self.buffer.items;
    if (state == .osc and !self.overflow) return .{ .osc = data };
    if (state == .dcs and !self.overflow and std.mem.startsWith(u8, data, "$q")) return .{ .request_status = data[2..] };
    if (state == .apc and data.len > 0 and data[0] == 'G') {
        if (self.overflow) return .cancel_graphics;
        return .{ .graphics = data[1..] };
    }
    return null;
}

fn asciiRun(bytes: []const u8) usize {
    var n: usize = 1;
    const Vec = @Vector(16, u8);
    while (n + 16 <= bytes.len) : (n += 16) {
        const v: Vec = bytes[n..][0..16].*;
        const stop = (v -% @as(Vec, @splat(0x20))) > @as(Vec, @splat(0x5e));
        if (std.simd.firstTrue(stop)) |i| return n + i;
    }
    while (n < bytes.len and bytes[n] -% 0x20 <= 0x5e) n += 1;
    return n;
}

fn scalar(self: *Parser, cp: u21) Event {
    self.decoded[0] = cp;
    return .{ .unicode = self.decoded[0..1] };
}

fn unicodeRun(self: *Parser, input: *[]const u8) ?Event {
    var rest = input.*;
    var n: usize = 0;
    while (n < self.decoded.len and rest.len != 0) : (n += 1) {
        switch (rest[0]) {
            0xc2...0xdf => {
                if (rest.len < 2) break;
                self.decoded[n] = std.unicode.utf8Decode2(rest[0..2].*) catch break;
                rest = rest[2..];
            },
            0xe0...0xef => {
                if (rest.len < 3) break;
                self.decoded[n] = std.unicode.utf8Decode3(rest[0..3].*) catch break;
                rest = rest[3..];
            },
            0xf0...0xf4 => {
                if (rest.len < 4) break;
                self.decoded[n] = std.unicode.utf8Decode4(rest[0..4].*) catch break;
                rest = rest[4..];
            },
            else => break,
        }
    }
    if (n == 0) return null;
    input.* = rest;
    return .{ .unicode = self.decoded[0..n] };
}

/// Event slices are borrowed until the next call. Input need not end on a
/// UTF-8, escape sequence, or Kitty chunk boundary.
pub fn next(self: *Parser, alloc: Allocator, input: *[]const u8) !?Event {
    while (input.len != 0) {
        const bytes = input.*;
        const b = bytes[0];
        if (self.have != 0 and b & 0xc0 != 0x80) {
            self.have = 0;
            return self.scalar(0xfffd); // reprocess the non-continuation byte
        }
        input.* = input.*[1..];
        if (b == 0x18 or b == 0x1a) {
            const cancel = self.state == .apc;
            self.enter(.ground, alloc);
            if (cancel) return .cancel_graphics;
            continue;
        }
        if (self.state == .osc or self.state == .apc or self.state == .dcs or self.state == .ignore) {
            if (self.string_escape) {
                if (b == '\\') {
                    if (self.finish()) |event| return event;
                    continue;
                }
                self.enter(.escape, alloc);
            } else if (b == 0x1b) {
                self.string_escape = true;
                continue;
            } else if ((b == 7 and self.state == .osc) or (b == 0x9c and self.state != .osc)) {
                if (self.finish()) |event| return event;
                continue;
            } else {
                if (self.state == .dcs) {
                    // Only capture DECRQSS. Other DCS payloads (including
                    // Sixel) remain opaque and do not allocate a buffer.
                    const n = self.buffer.items.len;
                    if (n < 2 and b != "$q"[n]) self.state = .ignore else try self.capture(alloc, bytes[0..1], 32);
                } else if (b >= 0x20 and b != 0x7f) {
                    // Base64 APCs and ignored DCS bodies can span many PTY reads.
                    const n = asciiRun(bytes);
                    input.* = bytes[n..];
                    if (self.state != .ignore) try self.capture(alloc, bytes[0..n], if (self.state == .apc) 8 * 1024 * 1024 else 8192);
                }
                continue;
            }
        }
        if (b == 0x1b) {
            self.enter(.escape, alloc);
            continue;
        }
        if (b == 0 or b == 0x7f) continue;
        if (b < 0x20) return .{ .control = b };
        switch (self.state) {
            .ground => {
                if (b < 0x80) {
                    const n = asciiRun(bytes);
                    input.* = bytes[n..];
                    return .{ .ascii = bytes[0..n] };
                }
                if (self.have == 0) {
                    var run = bytes;
                    if (self.unicodeRun(&run)) |event| {
                        input.* = run;
                        return event;
                    }
                    // The streaming path handles split or malformed sequences.
                    self.need = std.unicode.utf8ByteSequenceLength(b) catch return self.scalar(0xfffd);
                }
                self.utf8[self.have] = b;
                self.have += 1;
                if (self.have == self.need) {
                    self.have = 0;
                    return self.scalar(std.unicode.utf8Decode(self.utf8[0..self.need]) catch 0xfffd);
                }
            },
            .escape => {
                if (b >= 0x20 and b <= 0x2f) {
                    self.intermediate = if (self.intermediate == 0) b else 0xff;
                    continue;
                }
                if (self.intermediate == 0) switch (b) {
                    '[' => self.state = .csi,
                    ']' => self.state = .osc,
                    '_' => self.state = .apc,
                    'P' => self.state = .dcs,
                    'X', '^' => self.state = .ignore,
                    else => self.state = .ground,
                } else self.state = .ground;
                if (self.state == .ground) return .{ .escape = .{ .intermediate = self.intermediate, .final = b } };
            },
            .csi => {
                if (b >= 0x40 and b <= 0x7e) {
                    self.state = .ground;
                    if (!self.overflow) return .{ .csi = .{ .params = self.buffer.items, .final = b } };
                } else if (b < 0x40) {
                    // Borrow contiguous parameters, copying only when a read
                    // ends or a control interrupts an unfinished sequence.
                    var n: usize = 1;
                    while (n < bytes.len and bytes[n] -% 0x20 < 0x20) n += 1;
                    input.* = bytes[n..];
                    if (self.overflow or n > 512 - self.buffer.items.len) {
                        self.overflow = true;
                    } else if (self.buffer.items.len == 0 and n < bytes.len and bytes[n] -% 0x40 <= 0x3e) {
                        self.state = .ground;
                        input.* = bytes[n + 1 ..];
                        return .{ .csi = .{ .params = bytes[0..n], .final = bytes[n] } };
                    } else try self.buffer.appendSlice(alloc, bytes[0..n]);
                } else self.overflow = true;
            },
            else => unreachable,
        }
    }
    return null;
}

test "CSI parameters span reads and embedded controls without accepting truncated commands" {
    const a = std.testing.allocator;
    var p: Parser = .{};
    defer p.deinit(a);
    var part: []const u8 = "\x1b[38:2::10:";
    try std.testing.expect(try p.next(a, &part) == null);
    part = "20\x07:30m";
    try std.testing.expectEqual(@as(u8, 7), (try p.next(a, &part)).?.control);
    const color = (try p.next(a, &part)).?.csi;
    try std.testing.expectEqualStrings("38:2::10:20:30", color.params);
    try std.testing.expectEqual('m', color.final);
    var limit: [516]u8 = @splat('1');
    limit[0..2].* = "\x1b[".*;
    limit[515] = 'm';
    part = &limit;
    try std.testing.expect(try p.next(a, &part) == null);
    limit[514] = 'm';
    part = limit[0..515];
    try std.testing.expectEqual(512, (try p.next(a, &part)).?.csi.params.len);
    part = "\x1b[1;2Habc";
    try std.testing.expectEqualStrings("1;2", (try p.next(a, &part)).?.csi.params);
    try std.testing.expectEqualStrings("abc", (try p.next(a, &part)).?.ascii);
}

test "oversized control strings stay opaque across a split terminator" {
    var parser: Parser = .{};
    const a = std.testing.allocator;
    defer parser.deinit(a);
    const data: [8193]u8 = @splat('A');
    var part: []const u8 = "\x1b]";
    try std.testing.expect(try parser.next(a, &part) == null);
    part = &data;
    try std.testing.expect(try parser.next(a, &part) == null);
    part = "\x1b";
    try std.testing.expect(try parser.next(a, &part) == null);
    part = "\\ok";
    try std.testing.expectEqualStrings("ok", (try parser.next(a, &part)).?.ascii);
}

test "UTF-8, APC terminator and ignored DCS across reads" {
    const a = std.testing.allocator;
    var parser: Parser = .{};
    defer parser.deinit(a);
    var first: []const u8 = "\x1bPqnot text\x1b\\\xe4\xb8";
    try std.testing.expect(try parser.next(a, &first) == null);
    var second: []const u8 = "\xad\x1b_Ga=q,i=9;AAAA\x1b";
    try std.testing.expectEqualSlices(u21, &.{'中'}, (try parser.next(a, &second)).?.unicode);
    try std.testing.expect(try parser.next(a, &second) == null);
    var last: []const u8 = "\\\xf0\x1b[6n";
    try std.testing.expectEqualStrings("a=q,i=9;AAAA", (try parser.next(a, &last)).?.graphics);
    try std.testing.expectEqualSlices(u21, &.{0xfffd}, (try parser.next(a, &last)).?.unicode);
    try std.testing.expectEqualStrings("6", (try parser.next(a, &last)).?.csi.params);
}
