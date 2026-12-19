const std = @import("std");
const zoot = @import("zoot");
const Cursor = @import("cursor.zig");
const Config = @This();
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

font: [:0]const u8 = "Monospace 12",
appearance: zoot.Terminal.Appearance = .{},
cursor: Cursor.Options = .{},
shortcuts: @import("shortcuts.zig") = .{},

fn defaultPath(alloc: Allocator, env: std.process.Environ) !?[]const u8 {
    if (env.getPosix("XDG_CONFIG_HOME")) |dir| {
        if (std.fs.path.isAbsolute(dir)) return try std.fs.path.join(alloc, &.{ dir, "zoot", "zoot.ini" });
    }
    const home = env.getPosix("HOME") orelse return null;
    if (!std.fs.path.isAbsolute(home)) return null;
    return try std.fs.path.join(alloc, &.{ home, ".config", "zoot", "zoot.ini" });
}

fn readConfig(path: []const u8, buf: []u8) ![]const u8 {
    const fd = try std.posix.openat(std.posix.AT.FDCWD, path, .{ .CLOEXEC = true }, 0);
    defer _ = std.c.close(fd);
    var len: usize = 0;
    while (len < buf.len) {
        const n = try std.posix.read(fd, buf[len..]);
        if (n == 0) return buf[0..len];
        len += n;
    }
    return error.StreamTooLong;
}

/// Only an absent implicit config is optional. Never load a file from an
/// untrusted working directory unless explicitly selected with --config.
pub fn load(alloc: Allocator, env: std.process.Environ, explicit: ?[]const u8) !Config {
    const path = explicit orelse try defaultPath(alloc, env) orelse return .{};
    var buf: [64 * 1024]u8 = undefined;
    const bytes = readConfig(path, &buf) catch |err| {
        if (err == error.FileNotFound and explicit == null) return .{};
        std.log.err("{s}: {s}", .{ path, @errorName(err) });
        return err;
    };
    var line: usize = 0;
    return parse(alloc, bytes, &line) catch |err| {
        std.log.err("{s}:{d}: {s}", .{ path, line, @errorName(err) });
        return err;
    };
}

fn parse(alloc: Allocator, bytes: []const u8, line_no: *usize) !Config {
    var config: Config = .{};
    const Section = enum { main, cursor, @"key-bindings" };
    var section: Section = .main;
    var font: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        line_no.* += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[') {
            if (line[line.len - 1] != ']') return error.UnknownSection;
            section = std.meta.stringToEnum(Section, line[1 .. line.len - 1]) orelse return error.UnknownSection;
            continue;
        }
        const split = std.mem.findScalar(u8, line, '=') orelse return error.ExpectedKeyValue;
        const key = std.mem.trimEnd(u8, line[0..split], " \t");
        const value = std.mem.trimStart(u8, line[split + 1 ..], " \t");
        if (value.len == 0 or std.mem.findScalar(u8, value, 0) != null) return error.InvalidValue;
        switch (section) {
            .main => if (eq(u8, key, "font")) {
                if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidFont;
                font = value;
            } else if (eq(u8, key, "theme")) {
                const prefix = "catppuccin-";
                if (!std.mem.startsWith(u8, value, prefix)) return error.UnknownTheme;
                config.appearance.theme = std.meta.stringToEnum(zoot.colors.Theme, value[prefix.len..]) orelse return error.UnknownTheme;
            } else if (eq(u8, key, "accent")) {
                if (value[0] == '#') {
                    config.appearance.accent = .{ .rgb = zoot.colors.parseHex(value) orelse return error.InvalidAccent };
                } else {
                    config.appearance.accent = .{ .named = std.meta.stringToEnum(zoot.colors.AccentName, value) orelse return error.InvalidAccent };
                }
            } else return error.UnknownMainOption,
            .cursor => try config.cursorOption(key, value),
            .@"key-bindings" => try config.shortcuts.set(key, value),
        }
    }
    if (font) |description| config.font = try alloc.dupeSentinel(u8, description, 0);
    return config;
}

fn number(text: []const u8) !u16 {
    for (text) |b| if (!std.ascii.isDigit(b)) return error.ExpectedPositiveOrZero;
    return std.fmt.parseInt(u16, text, 10) catch error.ValueOutOfRange;
}

fn cursorOption(self: *Config, key: []const u8, value: []const u8) !void {
    const Style = zoot.Terminal.CursorStyle;
    const Option = enum { style, color, blink, @"blink-rate", @"beam-width", @"beam-height", unfocused, @"unfocused-style", @"trail-threshold", @"trail-duration" };
    switch (std.meta.stringToEnum(Option, key) orelse return error.UnknownCursorOption) {
        .style => self.appearance.style = std.meta.stringToEnum(Style, value) orelse return error.InvalidCursorStyle,
        .color => self.appearance.cursor_color = zoot.colors.parseHex(value) orelse return error.InvalidCursorColor,
        .blink => self.appearance.blink = if (eq(u8, value, "yes")) true else if (eq(u8, value, "no")) false else return error.ExpectedYesOrNo,
        .@"blink-rate" => {
            self.cursor.blink_rate = try number(value);
            if (self.cursor.blink_rate == 0) return error.ZeroBlinkRate;
        },
        .@"beam-width" => {
            self.cursor.beam_width = try number(value);
            if (self.cursor.beam_width == 0) return error.InvalidBeamWidth;
        },
        .@"beam-height" => {
            if (value.len < 2 or value[value.len - 1] != '%') return error.ExpectedBeamHeightPercent;
            const percent = try number(value[0 .. value.len - 1]);
            if (percent == 0 or percent > 100) return error.InvalidBeamHeight;
            self.cursor.beam_height_percent = percent;
        },
        .unfocused => self.cursor.unfocused = std.meta.stringToEnum(Cursor.Unfocused, value) orelse return error.ExpectedSteadyOrBlink,
        .@"unfocused-style" => self.cursor.unfocused_style = if (eq(u8, value, "same")) null else std.meta.stringToEnum(Style, value) orelse return error.InvalidCursorStyle,
        .@"trail-threshold" => self.cursor.trail.threshold = try number(value),
        .@"trail-duration" => self.cursor.trail.duration_ms = try number(value),
    }
}

test "font names retain whitespace, accents follow the last theme and trail can be disabled" {
    var line: usize = 0;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try parse(arena.allocator(), "[main]\r\nfont = Iosevka Term 14\r\naccent=blue\ntheme=catppuccin-latte\n[cursor]\nunfocused-style=same\nunfocused=blink\ntrail-duration=0", &line);
    try std.testing.expectEqualStrings("Iosevka Term 14", cfg.font);
    const palette = zoot.colors.Palette.init(cfg.appearance.theme, cfg.appearance.accent, cfg.appearance.cursor_color);
    try std.testing.expectEqual(@as(u32, 0x1e66f5), palette.accent);
    try std.testing.expectEqual(@as(u32, 0xffffff), palette.caret);
    try std.testing.expect(cfg.cursor.unfocused_style == null and cfg.cursor.unfocused == .blink and cfg.cursor.trail.duration_ms == 0);
}

test "terminal shortcuts can be disabled or rebound without shadowing other modifiers" {
    var line: usize = 0;
    const cfg = try parse(std.testing.allocator, "[key-bindings]\nshow-links=none\ncopy=Super+Shift+X\npaste=Ctrl+F8\nzoom-in=none\n", &line);
    const c = @import("c");
    const both = @import("input.zig").Mods{ .ctrl = true, .shift = true };
    try std.testing.expect(cfg.shortcuts.match('O', both) == null);
    try std.testing.expect(cfg.shortcuts.match('C', both) == null);
    try std.testing.expect(cfg.shortcuts.match('X', .{ .super = true, .shift = true }) == .copy);
    try std.testing.expect(cfg.shortcuts.match(c.XKB_KEY_F8, .{ .ctrl = true }) == .paste);
    try std.testing.expect(cfg.shortcuts.match('+', both) == null);
    try std.testing.expect(cfg.shortcuts.match('_', both) == .@"zoom-out");
    try std.testing.expect(cfg.shortcuts.match(c.XKB_KEY_Page_Up, .{ .shift = true }) == .@"scroll-up");
    try std.testing.expectError(error.UnknownShortcut, parse(std.testing.allocator, "[key-bindings]\noops=none", &line));
    try std.testing.expectError(error.InvalidShortcut, parse(std.testing.allocator, "[key-bindings]\ncopy=Ctrl+NoSuchKeysym", &line));
    try std.testing.expectError(error.InvalidShortcut, parse(std.testing.allocator, "[key-bindings]\ncopy=Ctrl+Ctrl+C", &line));
}

test "invalid themes, zero blink interval, duration overflow and unknown options are diagnosed" {
    var line: usize = 0;
    const a = std.testing.allocator;
    try std.testing.expectError(error.UnknownTheme, parse(a, "# settings\n[main]\ntheme=bad", &line));
    try std.testing.expectEqual(@as(usize, 3), line);
    try std.testing.expectError(error.ZeroBlinkRate, parse(a, "[cursor]\nblink-rate=0", &line));
    try std.testing.expectError(error.InvalidBeamWidth, parse(a, "[cursor]\nbeam-width=0", &line));
    try std.testing.expectError(error.InvalidBeamHeight, parse(a, "[cursor]\nbeam-height=101%", &line));
    try std.testing.expectError(error.ExpectedBeamHeightPercent, parse(a, "[cursor]\nbeam-height=95", &line));
    try std.testing.expectError(error.InvalidCursorColor, parse(a, "[cursor]\ncolor=#fffffg", &line));
    try std.testing.expectError(error.ValueOutOfRange, parse(a, "[cursor]\ntrail-duration=65536", &line));
    try std.testing.expectError(error.UnknownCursorOption, parse(a, "[cursor]\ntrail-time=125", &line));
}
