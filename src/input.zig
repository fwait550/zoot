const std = @import("std");
const c = @import("c");
const Modes = @import("zoot").Terminal.Modes;

pub const Mods = packed struct(u4) {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    super: bool = false,

    pub fn code(self: Mods) u8 {
        return 1 + @as(u8, @backingInt(self));
    }
};

/// Shifted minus is usually reported as an underscore.
pub fn zoomStep(sym: u32, mods: Mods) ?c_int {
    if (!mods.ctrl or mods.alt or mods.super) return null;
    if (sym == '0' or sym == c.XKB_KEY_KP_0 or (mods.shift and sym == ')')) return 0;
    if (!mods.shift) return null;
    return switch (sym) {
        '-', '_', c.XKB_KEY_KP_Subtract => -1,
        '+', '=', c.XKB_KEY_KP_Add => 1,
        else => null,
    };
}

pub const Event = struct {
    pub const Kind = enum(u8) { press = 1, repeat = 2, release = 3 };

    sym: u32,
    mods: Mods = .{},
    kind: Kind = .press,
    // Unicode symbols from level zero of the active and default XKB groups.
    unshifted: u32 = 0,
    base: u32 = 0,
    locks: u8 = 0,
    shift_consumed: bool = true,
};

pub fn encode(buf: *[64]u8, event: Event, modes: Modes, flags: @import("zoot").Terminal.KeyboardFlags) []const u8 {
    if (event.kind == .release and !flags.events) return "";
    if (flags.all or flags.disambiguate or (flags.events and event.kind != .press))
        return @import("kitty_keyboard.zig").encode(buf, event, flags);
    return key(buf, event.sym, event.mods, modes);
}

pub fn letterKey(sym: u32) u8 {
    return switch (sym) {
        c.XKB_KEY_Up, c.XKB_KEY_KP_Up => 'A',
        c.XKB_KEY_Down, c.XKB_KEY_KP_Down => 'B',
        c.XKB_KEY_Right, c.XKB_KEY_KP_Right => 'C',
        c.XKB_KEY_Left, c.XKB_KEY_KP_Left => 'D',
        c.XKB_KEY_Home, c.XKB_KEY_KP_Home => 'H',
        c.XKB_KEY_End, c.XKB_KEY_KP_End => 'F',
        c.XKB_KEY_KP_Begin => 'E',
        c.XKB_KEY_F1...c.XKB_KEY_F4 => @intCast(sym - c.XKB_KEY_F1 + 'P'),
        else => 0,
    };
}

pub fn tildeKey(sym: u32) u8 {
    return switch (sym) {
        c.XKB_KEY_Insert, c.XKB_KEY_KP_Insert => 2,
        c.XKB_KEY_Delete, c.XKB_KEY_KP_Delete => 3,
        c.XKB_KEY_Page_Up, c.XKB_KEY_KP_Page_Up => 5,
        c.XKB_KEY_Page_Down, c.XKB_KEY_KP_Page_Down => 6,
        c.XKB_KEY_F5...c.XKB_KEY_F12 => ([_]u8{ 15, 17, 18, 19, 20, 21, 23, 24 })[sym - c.XKB_KEY_F5],
        else => 0,
    };
}

pub fn key(buf: *[64]u8, sym: u32, mods: Mods, modes: Modes) []const u8 {
    const m = mods.code();
    const letter = letterKey(sym);
    if (letter != 0) {
        if (m > 1) return std.fmt.bufPrint(buf, "\x1b[1;{d}{c}", .{ m, letter }) catch unreachable;
        buf[0..3].* = .{ 0x1b, if (modes.app_cursor or letter >= 'P') 'O' else '[', letter };
        return buf[0..3];
    }
    const tilde = tildeKey(sym);
    if (tilde != 0) {
        if (m > 1) return std.fmt.bufPrint(buf, "\x1b[{d};{d}~", .{ tilde, m }) catch unreachable;
        return std.fmt.bufPrint(buf, "\x1b[{d}~", .{tilde}) catch unreachable;
    }
    if (modes.app_keypad) {
        const kp: u8 = switch (sym) {
            // XKB places keypad operators and digits in SS3 order (j..y).
            c.XKB_KEY_KP_Multiply...c.XKB_KEY_KP_9 => @intCast(sym - c.XKB_KEY_KP_Multiply + 'j'),
            c.XKB_KEY_KP_Enter => 'M',
            c.XKB_KEY_KP_Equal => 'X',
            else => 0,
        };
        if (kp != 0) {
            if (m > 1) return std.fmt.bufPrint(buf, "\x1bO{d}{c}", .{ m, kp }) catch unreachable;
            buf[0..3].* = .{ 0x1b, 'O', kp };
            return buf[0..3];
        }
    }
    const extended = (modes.modify_other_keys == 2 and m > 1) or mods.super;
    const special: u8 = switch (sym) {
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => 13,
        c.XKB_KEY_Escape => 27,
        c.XKB_KEY_Tab, c.XKB_KEY_KP_Tab, c.XKB_KEY_ISO_Left_Tab => 9,
        c.XKB_KEY_BackSpace => 127,
        else => 0,
    };
    // Shift on punctuation produces ordinary text even in modifyOtherKeys mode.
    if (extended and (special != 0 or m != 2 or (sym < 128 and std.ascii.isAlphabetic(@intCast(sym))))) {
        const cp = if (special != 0) special else c.xkb_keysym_to_utf32(sym);
        if (cp != 0) return std.fmt.bufPrint(buf, "\x1b[27;{d};{d}~", .{ m, cp }) catch unreachable;
    }
    const start: usize = @intFromBool(mods.alt);
    buf[0] = 0x1b;
    if (special != 0) {
        const text: []const u8 = switch (special) {
            13 => if (modes.newline) "\r\n" else "\r",
            9 => if (mods.shift or sym == c.XKB_KEY_ISO_Left_Tab) "\x1b[Z" else "\t",
            127 => if (mods.ctrl) "\x08" else "\x7f",
            else => "\x1b",
        };
        @memcpy(buf[start..][0..text.len], text);
        return buf[0 .. start + text.len];
    }
    var cp = c.xkb_keysym_to_utf32(sym);
    if (cp == 0 or cp > 0x10ffff) return "";
    if (mods.ctrl) cp = switch (cp) {
        ' ', '2', '@', '`' => 0,
        'A'...'_', 'a'...'z' => cp & 0x1f,
        '3'...'7' => cp - '3' + 27,
        '8', '?' => 127,
        '/' => 31,
        else => cp,
    };
    const n = std.unicode.utf8Encode(@intCast(cp), buf[start..]) catch return "";
    return buf[0 .. start + n];
}

pub fn mouse(buf: *[64]u8, button: u8, release: bool, x: usize, y: usize, mods: Mods, modes: Modes) []const u8 {
    if (modes.mouse == 0 or (modes.mouse == 9 and release)) return "";
    const flags = if (modes.mouse == 9) 0 else ((mods.code() - 1) & 7) * 4;
    const code = button + flags;
    if (modes.mouse_format == 1006 or modes.mouse_format == 1016) {
        const final: u8 = if (release) 'm' else 'M';
        return std.fmt.bufPrint(buf, "\x1b[<{d};{d};{d}{c}", .{ code, x + 1, y + 1, final }) catch unreachable;
    }
    const legacy = 32 + (if (release) 3 + flags else code);
    if (modes.mouse_format == 1015) return std.fmt.bufPrint(buf, "\x1b[{d};{d};{d}M", .{ legacy, x + 1, y + 1 }) catch unreachable;
    if (x >= 223 or y >= 223) return "";
    buf[0..6].* = .{ 0x1b, '[', 'M', legacy, @intCast(x + 33), @intCast(y + 33) };
    return buf[0..6];
}

pub fn paste(alloc: std.mem.Allocator, queue: *std.ArrayList(u8), text: []const u8, bracketed: bool) !void {
    try queue.ensureUnusedCapacity(alloc, text.len + 12);
    if (bracketed) queue.appendSliceAssumeCapacity("\x1b[200~");
    for (text, 0..) |b, i| {
        // Do not let clipboard data terminate bracketed paste or inject C0
        // commands. Unbracketed newlines should behave like the Return key.
        if (b == '\r' and i + 1 < text.len and text[i + 1] == '\n') continue;
        const ch = switch (b) {
            '\r', '\n' => if (bracketed) @as(u8, '\n') else @as(u8, '\r'),
            '\t', 0x20...0x7e, 0x80...0xff => b,
            else => continue,
        };
        queue.appendAssumeCapacity(ch);
    }
    if (bracketed) queue.appendSliceAssumeCapacity("\x1b[201~");
}

test "shifted zoom shortcuts leave plain Ctrl combinations for the PTY" {
    const ctrl: Mods = .{ .ctrl = true };
    const both: Mods = .{ .ctrl = true, .shift = true };
    for ([_]u32{ '-', '_', c.XKB_KEY_KP_Subtract }) |sym| {
        try std.testing.expectEqual(@as(?c_int, -1), zoomStep(sym, both));
        try std.testing.expect(zoomStep(sym, ctrl) == null);
    }
    for ([_]u32{ '=', '+', c.XKB_KEY_KP_Add }) |sym| {
        try std.testing.expectEqual(@as(?c_int, 1), zoomStep(sym, both));
        try std.testing.expect(zoomStep(sym, ctrl) == null);
    }
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("-", key(&buf, '-', ctrl, .{}));
    try std.testing.expectEqualStrings("+", key(&buf, '+', ctrl, .{}));
    try std.testing.expect(zoomStep('_', .{ .shift = true }) == null);
    try std.testing.expect(zoomStep('+', .{ .ctrl = true, .shift = true, .alt = true }) == null);
    try std.testing.expectEqual(@as(?c_int, 0), zoomStep('0', ctrl));
}

test "modifyOtherKeys distinguishes modified Enter until disabled or reset" {
    var term = try @import("zoot").Terminal.init(std.testing.allocator, 10, 5, .{ .width = 8, .height = 16 }, .{});
    defer term.deinit();
    const expect = std.testing.expectEqualStrings;
    const shift: Mods = .{ .shift = true };
    var buf: [64]u8 = undefined;

    try expect("\r", key(&buf, c.XKB_KEY_Return, shift, term.modes));
    try term.feed("\x1b[>4;2m");
    for ([_]u32{ c.XKB_KEY_Return, c.XKB_KEY_KP_Enter }) |sym| {
        try expect("\x1b[27;2;13~", key(&buf, sym, shift, term.modes));
        try expect("\x1b[27;6;13~", key(&buf, sym, .{ .ctrl = true, .shift = true }, term.modes));
        try expect("\r", key(&buf, sym, .{}, term.modes));
    }
    try term.feed("\x1b[>4;0m");
    try expect("\r", key(&buf, c.XKB_KEY_Return, shift, term.modes));
    try term.feed("\x1b[>4;2m\x1b[>4n");
    try expect("\x1b\r", key(&buf, c.XKB_KEY_Return, .{ .alt = true }, term.modes));
    try term.feed("\x1b[>4;2m\x1bc");
    try expect("\r", key(&buf, c.XKB_KEY_Return, shift, term.modes));
}

test "modifyOtherKeys preserves modifiers without changing legacy or plain input" {
    var term = try @import("zoot").Terminal.init(std.testing.allocator, 10, 5, .{ .width = 8, .height = 16 }, .{});
    defer term.deinit();
    const expect = std.testing.expectEqualStrings;
    const ctrl: Mods = .{ .ctrl = true };
    const both: Mods = .{ .ctrl = true, .shift = true };
    var buf: [64]u8 = undefined;
    try term.feed("\x1b[?4m\x1b[>4;2m\x1b[?4m");
    try expect("\x1b[>4;1m\x1b[>4;2m", term.replies.items);
    for ([_]struct { u32, Mods, []const u8 }{
        .{ 'P', both, "\x1b[27;6;80~" },
        .{ 'M', both, "\x1b[27;6;77~" },
        .{ 'p', ctrl, "\x1b[27;5;112~" },
        .{ '-', ctrl, "\x1b[27;5;45~" },
        .{ '1', ctrl, "\x1b[27;5;49~" },
        .{ c.XKB_KEY_Tab, ctrl, "\x1b[27;5;9~" },
        .{ c.XKB_KEY_ISO_Left_Tab, both, "\x1b[27;6;9~" },
        .{ c.XKB_KEY_BackSpace, ctrl, "\x1b[27;5;127~" },
        .{ c.XKB_KEY_Escape, ctrl, "\x1b[27;5;27~" },
        .{ c.XKB_KEY_Return, .{ .alt = true }, "\x1b[27;3;13~" },
        .{ 'A', .{ .shift = true }, "\x1b[27;2;65~" },
        .{ '!', .{ .shift = true }, "!" },
        .{ 'a', .{}, "a" },
        .{ c.XKB_KEY_Shift_L, .{}, "" },
        .{ c.XKB_KEY_Up, both, "\x1b[1;6A" },
    }) |case| try expect(case[2], key(&buf, case[0], case[1], term.modes));
    term.replies.clearRetainingCapacity();
    try term.feed("\x1b[>4;0m\x1b[?4m\x1b[>4n\x1b[?4m");
    try expect("\x1b[>4;0m\x1b[>4;1m", term.replies.items);
    try expect("\x10", key(&buf, 'P', both, term.modes));
}

test "Kitty disambiguates pi shortcuts and preserves plain text" {
    const flags: @import("zoot").Terminal.KeyboardFlags = @bitCast(@as(u5, 7));
    const ctrl: Mods = .{ .ctrl = true };
    const both: Mods = .{ .ctrl = true, .shift = true };
    const shift: Mods = .{ .shift = true };
    var buf: [64]u8 = undefined;
    for ([_]struct { Event, []const u8 }{
        .{ .{ .sym = c.XKB_KEY_Return }, "\r" },
        .{ .{ .sym = c.XKB_KEY_Return, .mods = shift }, "\x1b[13;2u" },
        .{ .{ .sym = c.XKB_KEY_Return, .mods = shift, .kind = .repeat }, "\x1b[13;2:2u" },
        .{ .{ .sym = c.XKB_KEY_Return, .mods = shift, .kind = .release }, "\x1b[13;2:3u" },
        .{ .{ .sym = c.XKB_KEY_Return, .kind = .release }, "" },
        .{ .{ .sym = c.XKB_KEY_ISO_Left_Tab, .mods = shift }, "\x1b[9;2u" },
        .{ .{ .sym = c.XKB_KEY_BackSpace, .mods = ctrl }, "\x1b[127;5u" },
        .{ .{ .sym = c.XKB_KEY_Escape }, "\x1b[27u" },
        .{ .{ .sym = c.XKB_KEY_Shift_L }, "" },
        .{ .{ .sym = 'P', .mods = both, .unshifted = 'p' }, "\x1b[112:80;6u" },
        .{ .{ .sym = 'M', .mods = both, .unshifted = 'm' }, "\x1b[109:77;6u" },
        .{ .{ .sym = '-', .mods = ctrl }, "\x1b[45;5u" },
        .{ .{ .sym = 'A', .mods = shift, .unshifted = 'a' }, "A" },
        .{ .{ .sym = '!', .mods = shift, .unshifted = '1' }, "!" },
        .{ .{ .sym = 'a', .kind = .release }, "\x1b[97;1:3u" },
        .{ .{ .sym = c.XKB_KEY_Cyrillic_ef, .mods = ctrl, .base = 'a' }, "\x1b[1092::97;5u" },
        .{ .{ .sym = c.XKB_KEY_Left, .mods = ctrl, .kind = .repeat }, "\x1b[1;5:2D" },
        .{ .{ .sym = c.XKB_KEY_F3 }, "\x1b[13~" },
        .{ .{ .sym = c.XKB_KEY_KP_Enter, .mods = shift }, "\x1b[57414;2u" },
    }) |case| try std.testing.expectEqualStrings(case[1], encode(&buf, case[0], .{ .modify_other_keys = 2 }, flags));
}

test "Kitty report-all, associated text and lock state" {
    var buf: [64]u8 = undefined;
    const all: @import("zoot").Terminal.KeyboardFlags = @bitCast(@as(u5, 31));
    const expect = std.testing.expectEqualStrings;
    try expect("\x1b[97;;97u", encode(&buf, .{ .sym = 'a' }, .{}, all));
    try expect("\x1b[97:65;2;65u", encode(&buf, .{ .sym = 'A', .unshifted = 'a', .mods = .{ .shift = true } }, .{}, all));
    try expect("\x1b[97;1:3u", encode(&buf, .{ .sym = 'a', .kind = .release }, .{}, all));
    try expect("\x1b[57441;2u", encode(&buf, .{ .sym = c.XKB_KEY_Shift_L }, .{}, all));
    try expect("\x1b[13;129u", encode(&buf, .{ .sym = c.XKB_KEY_Return, .locks = 128 }, .{}, all));
    try expect("", encode(&buf, .{ .sym = 'p', .kind = .release }, .{}, .{ .disambiguate = true }));
}

test "Super is distinct from Ctrl and does not set mouse motion bits" {
    const expect = std.testing.expectEqualStrings;
    var buf: [64]u8 = undefined;
    const logo: Mods = .{ .super = true };
    try expect("\x1b[1;9A", key(&buf, c.XKB_KEY_Up, logo, .{}));
    try expect("\x1b[27;9;112~", key(&buf, 'p', logo, .{ .modify_other_keys = 2 }));
    try expect("\x1b[112;9u", encode(&buf, .{ .sym = 'p', .mods = logo }, .{}, .{ .disambiguate = true }));
    try expect("\x1b[<0;1;1M", mouse(&buf, 0, false, 0, 0, logo, .{ .mouse = 1000, .mouse_format = 1006 }));
    try std.testing.expect(zoomStep('+', .{ .ctrl = true, .shift = true, .super = true }) == null);
}

test "application keypad preserves modifiers and punctuation" {
    const expect = std.testing.expectEqualStrings;
    var buf: [64]u8 = undefined;
    const app: Modes = .{ .app_keypad = true };
    try expect("\x1bOM", key(&buf, c.XKB_KEY_KP_Enter, .{}, app));
    try expect("\x1bO2M", key(&buf, c.XKB_KEY_KP_Enter, .{ .shift = true }, app));
    try expect("\x1bO5q", key(&buf, c.XKB_KEY_KP_1, .{ .ctrl = true }, app));
    try expect("\x1bO3k", key(&buf, c.XKB_KEY_KP_Add, .{ .alt = true }, app));
    try expect("\x1bOl", key(&buf, c.XKB_KEY_KP_Separator, .{}, app));
    try expect("\x1bOX", key(&buf, c.XKB_KEY_KP_Equal, .{}, app));
    try expect("1", key(&buf, c.XKB_KEY_KP_1, .{}, .{}));
}

test "modified keys, application arrows and extended mouse coordinates" {
    const expect = std.testing.expectEqualStrings;
    var buf: [64]u8 = undefined;
    const ctrl: Mods = .{ .ctrl = true };
    try expect("\x03", key(&buf, 'c', ctrl, .{}));
    try expect("\x00", key(&buf, ' ', ctrl, .{}));
    try expect("\x1b[1;5D", key(&buf, c.XKB_KEY_Left, ctrl, .{}));
    try expect("\x1bOA", key(&buf, c.XKB_KEY_Up, .{}, .{ .app_cursor = true }));
    try expect("\x1b[<16;301;9m", mouse(&buf, 0, true, 300, 8, ctrl, .{ .mouse = 1000, .mouse_format = 1006 }));
}

test "clipboard cannot close bracketed paste early" {
    const alloc = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(alloc);
    try paste(alloc, &bytes, "a\r\n\x1b[201~b\x03", true);
    try std.testing.expectEqualStrings("\x1b[200~a\n[201~b\x1b[201~", bytes.items);
}
