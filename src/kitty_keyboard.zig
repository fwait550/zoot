//! Kitty progressive keyboard protocol. Ordinary text still uses UTF-8 unless
//! the application requests escape sequences for every key.
const std = @import("std");
const c = @import("c");
const input = @import("input.zig");
const Flags = @import("zoot").Terminal.KeyboardFlags;

const Key = struct {
    number: u32,
    final: u8 = 'u',
    modifier: u8 = 0,
    modifier_only: bool = false,
};

fn functional(sym: u32) ?Key {
    if (sym < c.XKB_KEY_ISO_Lock) return null;
    // These contiguous ranges are ordered by Kitty code, not XKB keysym.
    inline for (.{ "Decimal", "Divide", "Multiply", "Subtract", "Add", "Enter", "Equal", "Separator", "Left", "Right", "Up", "Down", "Page_Up", "Page_Down", "Home", "End", "Insert", "Delete", "Begin" }, 57409..) |name, n|
        if (sym == @field(c, "XKB_KEY_KP_" ++ name)) return .{ .number = n };
    inline for (.{ "Stop", "Forward", "Rewind", "Next", "Prev", "Record", "LowerVolume", "RaiseVolume", "Mute" }, 57432..) |name, n|
        if (sym == @field(c, "XKB_KEY_XF86Audio" ++ name)) return .{ .number = n };
    inline for (.{ "Shift", "Control", "Alt", "Super", "Hyper", "Meta" }, .{ 1, 4, 2, 8, 16, 32 }, 57441..) |name, bit, n| {
        const left = @field(c, "XKB_KEY_" ++ name ++ "_L");
        if (sym == left or sym == @field(c, "XKB_KEY_" ++ name ++ "_R"))
            return .{ .number = if (sym == left) n else n + 6, .modifier = bit, .modifier_only = true };
    }
    const number: u32 = switch (sym) {
        c.XKB_KEY_Escape => 27,
        c.XKB_KEY_Return => 13,
        c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab, c.XKB_KEY_KP_Tab => 9,
        c.XKB_KEY_BackSpace => 127,
        c.XKB_KEY_F3 => return .{ .number = 13, .final = '~' },
        c.XKB_KEY_F13...c.XKB_KEY_F35 => 57376 + sym - c.XKB_KEY_F13,
        c.XKB_KEY_Caps_Lock => return .{ .number = 57358, .modifier_only = true },
        c.XKB_KEY_Scroll_Lock => 57359,
        c.XKB_KEY_Num_Lock => return .{ .number = 57360, .modifier_only = true },
        c.XKB_KEY_Print => 57361,
        c.XKB_KEY_Pause => 57362,
        c.XKB_KEY_Menu => 57363,
        c.XKB_KEY_KP_0...c.XKB_KEY_KP_9 => 57399 + sym - c.XKB_KEY_KP_0,
        c.XKB_KEY_XF86AudioPlay => 57428,
        c.XKB_KEY_XF86AudioPause => 57429,
        c.XKB_KEY_ISO_Level3_Shift => return .{ .number = 57453, .modifier_only = true },
        c.XKB_KEY_ISO_Level5_Shift => return .{ .number = 57454, .modifier_only = true },
        else => {
            const letter = input.letterKey(sym);
            if (letter != 0) return .{ .number = 1, .final = letter };
            const tilde = input.tildeKey(sym);
            if (tilde != 0) return .{ .number = tilde, .final = '~' };
            return null;
        },
    };
    return .{ .number = number };
}

fn printable(cp: u32) bool {
    return cp >= 32 and (cp < 127 or cp >= 160) and cp <= 0x10ffff;
}

pub fn encode(buf: *[64]u8, event: input.Event, flags: Flags) []const u8 {
    const release = event.kind == .release;
    const mods = event.mods.code() - 1;
    const special = functional(event.sym);
    const cp = c.xkb_keysym_to_utf32(event.sym);
    const text = printable(cp) and (mods == 0 or (mods == 1 and event.shift_consumed));
    if (!flags.all) {
        if (mods == 0) switch (event.sym) {
            c.XKB_KEY_Return => return if (release) "" else "\r",
            c.XKB_KEY_Tab => return if (release) "" else "\t",
            c.XKB_KEY_BackSpace => return if (release) "" else "\x7f",
            else => {},
        };
        if (text and !release) {
            const len = std.unicode.utf8Encode(@intCast(cp), buf) catch return "";
            return buf[0..len];
        }
    }
    const key = special orelse Key{ .number = if (printable(event.unshifted)) event.unshifted else cp };
    if (key.number == 0 or (key.modifier_only and !flags.all)) return "";
    const m = 1 + @as(u16, mods | event.locks | key.modifier);
    const report_event = flags.events and event.kind != .press;
    const report_mods = m != 1 or report_event;
    const associated = flags.associated and text and !release;
    // Three codepoints, modifier/event, associated character and delimiters fit in 64 bytes.
    var w = std.Io.Writer.fixed(buf);
    w.writeAll("\x1b[") catch unreachable;
    if (key.final == 'u' or key.final == '~' or report_mods)
        w.print("{d}", .{key.number}) catch unreachable;
    if (flags.alternate and special == null) {
        const shifted = printable(cp) and cp != key.number;
        if (shifted) w.print(":{d}", .{cp}) catch unreachable;
        if (printable(event.base) and event.base != key.number and event.base != cp) {
            if (!shifted) w.writeByte(':') catch unreachable;
            w.print(":{d}", .{event.base}) catch unreachable;
        }
    }
    if (report_mods) w.print(";{d}", .{m}) catch unreachable;
    if (report_event) w.print(":{d}", .{@backingInt(event.kind)}) catch unreachable;
    if (associated) {
        if (!report_mods) w.writeByte(';') catch unreachable;
        w.print(";{d}", .{cp}) catch unreachable;
    }
    w.writeByte(key.final) catch unreachable;
    return w.buffered();
}
