const std = @import("std");
const grid = @import("grid.zig");
const Color = grid.Color;
const Style = grid.Style;

pub const Theme = enum { mocha, macchiato, frappe, latte };
pub const AccentName = enum { rosewater, flamingo, pink, mauve, red, maroon, peach, yellow, green, teal, sky, sapphire, blue, lavender };
pub const Accent = union(enum) { named: AccentName, rgb: u24 };

const Swatches = struct {
    fg: u32,
    bg: u32,
    accents: [14]u32,
    table: [256]u32,

    fn make(fg: u32, bg: u32, neutrals: [4]u32, accents: [14]u32) Swatches {
        var table: [256]u32 = undefined;
        for (0..2) |bank| {
            const start = bank * 8;
            table[start] = neutrals[bank];
            for ([_]AccentName{ .red, .green, .yellow, .blue, .pink, .teal }, 1..) |name, i|
                table[start + i] = accents[@backingInt(name)];
            table[start + 7] = neutrals[bank + 2];
        }
        const cube = [_]u32{ 0, 95, 135, 175, 215, 255 };
        for (16..232) |i| {
            const n = i - 16;
            table[i] = (cube[n / 36] << 16) | (cube[n / 6 % 6] << 8) | cube[n % 6];
        }
        for (232..256) |i| table[i] = (8 + @as(u32, @intCast(i - 232)) * 10) * 0x010101;
        return .{ .fg = fg, .bg = bg, .accents = accents, .table = table };
    }
};

// Catppuccin flavors in Theme order; accent columns follow AccentName.
// ANSI neutrals are surface1, surface2, subtext1, subtext0 respectively.
const swatches = blk: {
    @setEvalBranchQuota(6000);
    break :blk [_]Swatches{
        .make(0xcdd6f4, 0x1e1e2e, .{ 0x45475a, 0x585b70, 0xbac2de, 0xa6adc8 }, .{
            0xf5e0dc, 0xf2cdcd, 0xf5c2e7, 0xcba6f7, 0xf38ba8, 0xeba0ac, 0xfab387,
            0xf9e2af, 0xa6e3a1, 0x94e2d5, 0x89dceb, 0x74c7ec, 0x89b4fa, 0xb4befe,
        }),
        .make(0xcad3f5, 0x24273a, .{ 0x494d64, 0x5b6078, 0xb8c0e0, 0xa5adcb }, .{
            0xf4dbd6, 0xf0c6c6, 0xf5bde6, 0xc6a0f6, 0xed8796, 0xee99a0, 0xf5a97f,
            0xeed49f, 0xa6da95, 0x8bd5ca, 0x91d7e3, 0x7dc4e4, 0x8aadf4, 0xb7bdf8,
        }),
        .make(0xc6d0f5, 0x303446, .{ 0x51576d, 0x626880, 0xb5bfe2, 0xa5adce }, .{
            0xf2d5cf, 0xeebebe, 0xf4b8e4, 0xca9ee6, 0xe78284, 0xea999c, 0xef9f76,
            0xe5c890, 0xa6d189, 0x81c8be, 0x99d1db, 0x85c1dc, 0x8caaee, 0xbabbf1,
        }),
        .make(0x4c4f69, 0xeff1f5, .{ 0x5c5f77, 0x6c6f85, 0xacb0be, 0xbcc0cc }, .{
            0xdc8a78, 0xdd7878, 0xea76cb, 0x8839ef, 0xd20f39, 0xe64553, 0xfe640b,
            0xdf8e1d, 0x40a02b, 0x179299, 0x04a5e5, 0x209fb5, 0x1e66f5, 0x7287fd,
        }),
    };
};

pub const Palette = struct {
    base: *const Swatches,
    accent: u32,
    table: [256]u32,
    fg: u32,
    bg: u32,
    caret: u32,

    pub fn init(theme: Theme, accent: Accent, cursor_color: u24) Palette {
        const base = &swatches[@backingInt(theme)];
        const rgb = switch (accent) {
            .named => |name| base.accents[@backingInt(name)],
            .rgb => |value| value,
        };
        return .{ .base = base, .accent = rgb, .table = base.table, .fg = base.fg, .bg = base.bg, .caret = cursor_color };
    }

    pub fn resolve(self: *const Palette, color: Color, fallback: u32) u32 {
        if (color == .default) return fallback;
        return if (color.isIndexed()) self.table[color.value()] else color.value();
    }

    pub fn imageColors(self: *const Palette) [256]u32 {
        var values = self.table;
        values[248..].* = .{ self.bg, self.fg, self.accent, self.bg, self.caret, self.bg, self.accent, self.fg };
        return values;
    }
};

pub fn parseHex(text: []const u8) ?u24 {
    if (text.len != 7 or text[0] != '#') return null;
    for (text[1..]) |digit| if (!std.ascii.isHex(digit)) return null;
    return std.fmt.parseInt(u24, text[1..], 16) catch null;
}

pub fn parse(text: []const u8) ?u32 {
    if (parseHex(text)) |hex| return hex;
    if (!std.mem.startsWith(u8, text, "rgb:")) return null;
    var parts = std.mem.splitScalar(u8, text[4..], '/');
    var rgb: u32 = 0;
    for (0..3) |_| {
        const comp = parts.next() orelse return null;
        if (comp.len == 0 or comp.len > 4) return null;
        const v: u32 = std.fmt.parseInt(u16, comp, 16) catch return null;
        const max = (@as(u32, 1) << @intCast(4 * comp.len)) - 1;
        rgb = (rgb << 8) | (v * 255 + max / 2) / max;
    }
    return if (parts.next() == null) rgb else null;
}

fn number(s: []const u8) ?u8 {
    return std.fmt.parseInt(u8, s, 10) catch null;
}

const Parts = std.mem.SplitIterator(u8, .scalar);
fn extended(parts: *Parts, colon: bool) ?Color {
    const kind = number(parts.next() orelse return null) orelse return null;
    if (kind == 5) return .indexed(number(parts.next() orelse return null) orelse return null);
    if (kind != 2) return null;
    var r = parts.next() orelse return null;
    var g = parts.next() orelse return null;
    var b = parts.next() orelse return null;
    if (colon) {
        if (parts.next()) |last| {
            r = g;
            g = b;
            b = last;
        }
    }
    return .rgb((@as(u24, number(r) orelse return null) << 16) |
        (@as(u24, number(g) orelse return null) << 8) | (number(b) orelse return null));
}

pub fn sgr(style: *Style, params: []const u8) void {
    var parts = std.mem.splitScalar(u8, params, ';');
    while (parts.next()) |field| {
        var sub = std.mem.splitScalar(u8, field, ':');
        const digits = sub.next().?;
        const value: u8 = if (digits.len == 0) 0 else number(digits) orelse continue;
        switch (value) {
            0 => style.* = .{},
            1 => style.bold = true,
            2 => style.dim = true,
            3 => style.italic = true,
            4 => style.underline = if (sub.next()) |kind| @intCast(@min(5, number(kind) orelse 1)) else 1,
            5, 6 => style.blink = true,
            7 => style.inverse = true,
            8 => style.conceal = true,
            9 => style.strike = true,
            21 => style.underline = 2,
            22 => {
                style.bold = false;
                style.dim = false;
            },
            23 => style.italic = false,
            24 => style.underline = 0,
            25 => style.blink = false,
            27 => style.inverse = false,
            28 => style.conceal = false,
            29 => style.strike = false,
            30...37 => style.fg = .indexed(value - 30),
            40...47 => style.bg = .indexed(value - 40),
            90...97 => style.fg = .indexed(value - 90 + 8),
            100...107 => style.bg = .indexed(value - 100 + 8),
            38, 48, 58 => {
                const colon = field.len != digits.len;
                const color = extended(if (colon) &sub else &parts, colon) orelse continue;
                switch (value) {
                    38 => style.fg = color,
                    48 => style.bg = color,
                    else => style.underline_color = color,
                }
            },
            39 => style.fg = .default,
            49 => style.bg = .default,
            59 => style.underline_color = .default,
            else => {},
        }
    }
}

test "default, indexed and direct colors stay distinct at encoding boundaries" {
    const palette = Palette.init(.mocha, .{ .named = .blue }, 0);
    try std.testing.expectEqual(0xabcdef, palette.resolve(.default, 0xabcdef));
    try std.testing.expectEqual(0, palette.resolve(.rgb(0), 0xabcdef));
    try std.testing.expectEqual(0xffffff, palette.resolve(.rgb(0xffffff), 0));
    for (palette.table, 0..) |expected, i|
        try std.testing.expectEqual(expected, palette.resolve(.indexed(@intCast(i)), 0));
    const a: Style = .{ .fg = .rgb(0), .bg = .indexed(255), .underline_color = .rgb(0xffffff) };
    var b = a;
    b.fg = .indexed(0);
    try std.testing.expect(!a.eql(b));
    b = a;
    b.strike = true;
    try std.testing.expect(!a.eql(b));
}

test "SGR mixes colon colors, ANSI resets and legacy RGB" {
    var style: Style = .{};
    sgr(&style, "1;38:2::10:20:30;48;2;255;0;1;4:3;58:5:42");
    try std.testing.expectEqual(Color.rgb(0x0a141e), style.fg);
    try std.testing.expectEqual(Color.rgb(0xff0001), style.bg);
    try std.testing.expectEqual(Color.indexed(42), style.underline_color);
    try std.testing.expect(style.underline == 3 and style.bold);
    sgr(&style, "22;39;24");
    try std.testing.expect(style.fg == .default and style.underline == 0 and !style.bold);
}
