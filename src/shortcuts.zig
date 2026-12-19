const std = @import("std");
const c = @import("c");
const input = @import("input.zig");
const Shortcuts = @This();

pub const Action = enum {
    copy,
    paste,
    @"paste-primary",
    @"show-links",
    @"scroll-up",
    @"scroll-down",
    @"zoom-in",
    @"zoom-out",
    @"zoom-reset",
};

const Binding = union(enum) {
    default,
    none,
    custom: struct { sym: u32, mods: input.Mods },
};

bindings: [@typeInfo(Action).@"enum".field_names.len]Binding = @splat(.default),

pub fn set(self: *Shortcuts, name: []const u8, value: []const u8) !void {
    const action = std.meta.stringToEnum(Action, name) orelse return error.UnknownShortcut;
    const binding = &self.bindings[@backingInt(action)];
    if (std.ascii.eqlIgnoreCase(value, "none")) {
        binding.* = .none;
        return;
    }
    var mods: input.Mods = .{};
    var remaining = value;
    while (std.mem.findScalar(u8, remaining, '+')) |idx| {
        const part = remaining[0..idx];
        inline for (@typeInfo(input.Mods).@"struct".field_names) |field| {
            if (std.ascii.eqlIgnoreCase(part, field)) {
                if (@field(mods, field)) return error.InvalidShortcut;
                @field(mods, field) = true;
                break;
            }
        } else return error.InvalidShortcut;
        remaining = remaining[idx + 1 ..];
    }
    var buf: [128]u8 = undefined;
    const key = std.fmt.bufPrintSentinel(&buf, "{s}", .{remaining}, 0) catch return error.InvalidShortcut;
    const sym = c.xkb_keysym_to_lower(c.xkb_keysym_from_name(key.ptr, c.XKB_KEYSYM_CASE_INSENSITIVE));
    if (sym == c.XKB_KEY_NoSymbol) return error.InvalidShortcut;
    binding.* = .{ .custom = .{ .sym = sym, .mods = mods } };
}

pub fn defaultPaste(self: *const Shortcuts) bool {
    return self.bindings[@backingInt(Action.paste)] == .default;
}

pub fn match(self: *const Shortcuts, sym: u32, mods: input.Mods) ?Action {
    const lower = c.xkb_keysym_to_lower(sym);
    // Explicit bindings take precedence over defaults, including zoom aliases.
    for (self.bindings, 0..) |binding, i| {
        if (binding == .custom and binding.custom.sym == lower and binding.custom.mods.code() == mods.code()) return @fromBackingInt(@intCast(i));
    }
    const action = defaultAction(lower, mods) orelse return null;
    return if (self.bindings[@backingInt(action)] == .default) action else null;
}

fn defaultAction(sym: u32, mods: input.Mods) ?Action {
    if (mods.alt or mods.super) return null;
    if (input.zoomStep(sym, mods)) |step| return switch (step) {
        -1 => .@"zoom-out",
        1 => .@"zoom-in",
        else => .@"zoom-reset",
    };
    if (!mods.shift) return null;
    if (mods.ctrl) return switch (sym) {
        'c' => .copy,
        'v' => .paste,
        'o' => .@"show-links",
        else => null,
    };
    return switch (sym) {
        c.XKB_KEY_Insert => .@"paste-primary",
        c.XKB_KEY_Page_Up => .@"scroll-up",
        c.XKB_KEY_Page_Down => .@"scroll-down",
        else => null,
    };
}
