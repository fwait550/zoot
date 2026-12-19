//! Kitty uses the same key for different fields depending on the action.
//! Preserve the wire names until dispatch (notably r, c, X, Y, s, v and z).
const std = @import("std");
const pixels = @import("pixels.zig");
const Command = @This();

a: u8 = 't',
e: u8 = 0,
t: u8 = 'd',
o: u8 = 0,
d: u8 = 'a',
q: u32 = 0,
m: u32 = 0,
f: u32 = 32,
s: u32 = 0,
v: u32 = 0,
S: u32 = 0,
O: u32 = 0,
i: u32 = 0,
I: u32 = 0,
p: u32 = 0,
x: u32 = 0,
y: u32 = 0,
w: u32 = 0,
h: u32 = 0,
X: u32 = 0,
Y: u32 = 0,
c: u32 = 0,
r: u32 = 0,
C: u32 = 0,
U: u32 = 0,
z: i32 = 0,
P: u32 = 0,
Q: u32 = 0,
H: i32 = 0,
V: i32 = 0,
N: u32 = 0,

pub fn parse(self: *Command, control: []const u8) !void {
    var pairs = std.mem.tokenizeScalar(u8, control, ',');
    // Keep scanning after an error: the id and response policy can come last.
    var invalid = false;
    while (pairs.next()) |pair| {
        if (pair.len < 3 or pair[1] != '=') {
            invalid = true;
            continue;
        }
        const value = pair[2..];
        inline for (@typeInfo(Command).@"struct".field_names) |name| {
            if (pair[0] == name[0]) {
                const dest = &@field(self, name);
                const T = @TypeOf(dest.*);
                if (T == u8) {
                    if (value.len != 1 or !std.ascii.isAlphabetic(value[0])) invalid = true else dest.* = value[0];
                } else {
                    for (value, 0..) |b, idx| {
                        if (!std.ascii.isDigit(b) and !(T == i32 and idx == 0 and b == '-')) invalid = true;
                    }
                    dest.* = std.fmt.parseInt(T, value, 10) catch blk: {
                        invalid = true;
                        break :blk 0;
                    };
                }
                break;
            }
        }
    }
    if (invalid or self.q > 2 or self.m > 1 or (self.i != 0 and self.I != 0) or
        (self.e != 0 and self.a != 'q') or (self.a == 'q' and self.i == 0)) return error.Malformed;
}

pub fn source(self: Command) pixels.Source {
    return .{ .format = self.f, .width = self.s, .height = self.v, .compressed = self.o == 'z', .medium = self.t, .size = self.S, .offset = self.O };
}

pub fn isContinuation(control: []const u8, frame: bool) bool {
    var parts = std.mem.tokenizeScalar(u8, control, ',');
    while (parts.next()) |part| {
        if (part[0] != 'm' and part[0] != 'q' and !(frame and std.mem.eql(u8, part, "a=f"))) return false;
    }
    return true;
}

fn supported(self: Command, key: u8) bool {
    const transfer = "ftosvSON";
    const placement = "pxywhXYcrCUzPQHV";
    const keys: []const u8 = switch (self.e) {
        't', 'q' => transfer,
        'T' => transfer ++ placement,
        'p' => placement,
        'd' => "dpxyzr",
        'f' => transfer ++ "xycrzXY",
        'a' => "srvzc",
        'c' => "crxywhXYC",
        else => return false,
    };
    if (std.mem.findScalar(u8, keys, key) == null) return false;
    return switch (key) {
        'f' => self.f == 24 or self.f == 100 or ((self.f == 8 or self.f == 16) and self.e != 'f'),
        't' => self.t == 'f' or self.t == 's' or self.t == 't',
        'o' => self.o == 'z',
        'U' => self.U == 1,
        'C' => self.C == 1,
        's' => self.e != 'a' or self.s <= 3,
        'X' => self.e != 'f' or self.X == 1,
        'd' => std.mem.findScalar(u8, "aAcCfFiInNpPqQrRxXyYzZ", self.d) != null,
        'N' => self.N == 1,
        else => true,
    };
}

pub fn reply(self: Command, alloc: std.mem.Allocator, output: *std.ArrayList(u8), failure: ?anyerror) !void {
    if ((self.i == 0 and self.I == 0) or self.q >= 2 or (self.q == 1 and failure == null)) return;
    const message = if (failure) |err| switch (err) {
        error.BadFile => "EBADF:Failed to read image file",
        error.Unsupported => "EINVAL:Unsupported image encoding",
        error.InvalidData => if (self.f == 100 and self.o == 0) "EBADPNG:Invalid PNG data" else if (self.s != 0 and self.v != 0 and self.o == 0) "ENODATA:Incorrect amount of pixel data" else "EINVAL:Invalid image data",
        error.TooLarge => "EFBIG:Image too large",
        error.NoSpace => "ENOSPC:Image storage quota exceeded",
        error.NoImage => "ENOENT:Image or frame not found",
        error.NoParent => "ENOPARENT:Parent placement not found",
        error.Cycle => "ECYCLE:Placement cycle",
        error.TooDeep => "ETOODEEP:Placement chain too deep",
        else => "EINVAL:Invalid graphics command or data",
    } else "OK";
    try output.print(alloc, "\x1b_Gi={d}", .{self.i});
    if (self.I != 0) try output.print(alloc, ",I={d}", .{self.I});
    if (self.e != 0 and failure == null) {
        if (std.mem.findScalar(u8, "tTpqdafc", self.e) != null) {
            try output.print(alloc, ",e={c}", .{self.e});
            const defaults: Command = .{};
            inline for (@typeInfo(Command).@"struct".field_names) |name| {
                const val = @field(self, name);
                if (val != @field(defaults, name) and self.supported(name[0])) {
                    const fmt = if (@TypeOf(val) == u8) "," ++ name ++ "={c}" else "," ++ name ++ "={d}";
                    try output.print(alloc, fmt, .{val});
                }
            }
        }
    } else if (self.p != 0) try output.print(alloc, ",p={d}", .{self.p});
    if (self.a == 'f' and self.r != 0) try output.print(alloc, ",r={d}", .{self.r});
    try output.print(alloc, ";{s}\x1b\\", .{message});
}
