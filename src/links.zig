const std = @import("std");
const c = @import("c");
const zoot = @import("zoot");
const Renderer = @import("render.zig");
const Links = @This();
const letters = "sadfjklewcmpgh";
const max_url = 4096;
const Hint = struct { first: usize, end: usize, url: [:0]const u8 };

hints: std.ArrayList(Hint) = .empty,
prefix: [6]u8 = undefined,
typed: usize = 0,
digits: usize = 1,

pub fn active(self: *const Links) bool {
    return self.hints.items.len != 0;
}

pub fn clear(self: *Links, alloc: std.mem.Allocator) void {
    for (self.hints.items) |hint| alloc.free(hint.url);
    self.hints.deinit(alloc);
    self.* = .{};
}

const prefixes = [_][]const u8{ "https://", "http://", "www.", "mailto:", "ftp://", "file:", "ssh:", "git://", "tel:", "magnet:", "ipfs://", "ipns://", "gemini://", "gopher://", "news:" };
fn scheme(bytes: []const u8) ?[]const u8 {
    for (prefixes) |prefix| if (std.ascii.startsWithIgnoreCase(bytes, prefix)) return prefix;
    return null;
}

fn add(self: *Links, alloc: std.mem.Allocator, first: usize, end: usize, url: []const u8) !void {
    const prefix = scheme(url) orelse return;
    if (url.len <= prefix.len or url.len > max_url) return;
    const owned = if (prefix[0] == 'w') try alloc.printSentinel("https://{s}", .{url}, 0) else try alloc.dupeSentinel(u8, url, 0);
    errdefer alloc.free(owned);
    try self.hints.append(alloc, .{ .first = first, .end = end, .url = owned });
}

// Visible URLs can cross a soft wrap, but never cross a hard newline or an
// OSC 8 span. Byte offsets map back to cells, including multibyte paths.
fn scan(self: *Links, alloc: std.mem.Allocator, bytes: []const u8, cells: []const usize) !void {
    var pos: usize = 0;
    while (pos < bytes.len) {
        const start = pos;
        pos += 1;
        if (!std.ascii.isAlphabetic(bytes[start]) or (start > 0 and std.ascii.isAlphanumeric(bytes[start - 1]))) continue;
        const prefix = scheme(bytes[start..]) orelse continue;
        pos = start + prefix.len;
        var parens: usize = 0;
        var brackets: usize = 0;
        while (pos < bytes.len) : (pos += 1) switch (bytes[pos]) {
            0...32, 127, '<', '>', '"', '\'', '`', '{', '}', '\\', '|' => break,
            '(' => parens += 1,
            ')' => if (parens == 0) break else {
                parens -= 1;
            },
            '[' => brackets += 1,
            ']' => if (brackets == 0) break else {
                brackets -= 1;
            },
            else => {},
        };
        const url = std.mem.trimEnd(u8, bytes[start..pos], ".,;:!?");
        if (url.len <= prefix.len) continue;
        const end = start + url.len;
        try self.add(alloc, cells[start], if (end < cells.len) cells[end] else cells[cells.len - 1] + 1, url);
    }
}

pub fn collect(self: *Links, term: *zoot.Terminal) !void {
    const alloc = term.alloc;
    self.clear(alloc);
    errdefer self.clear(alloc);
    const screen = term.screen();
    const g = &screen.cells;
    var text: std.ArrayList(u8) = .empty;
    var cells: std.ArrayList(usize) = .empty;
    defer text.deinit(alloc);
    defer cells.deinit(alloc);
    var link: u11 = 0;
    var first: usize = 0;
    for (0..g.rows) |y| {
        const row = g.row(@as(isize, @intCast(y)) - @as(isize, @intCast(term.view)));
        // A hard line end behaves like a separator. A soft wrap is transparent.
        const hard = !row.wrapped or y + 1 == g.rows;
        for (0..g.cols + @as(usize, @intFromBool(hard))) |x| {
            const i = y * g.cols + x;
            const cell = if (x < g.cols) row.cells[x] else zoot.grid.Cell{};
            const id = if (cell.style.conceal) 0 else cell.style.link;
            if (link != id) {
                if (link != 0) try self.add(alloc, first, i, screen.links.items[link - 1]);
                first = i;
                link = id;
            }
            if (cell.width == 0 and link == 0) continue;
            if (link != 0 or cell.style.conceal or cell.cp == ' ' or cell.cp == zoot.placeholder) {
                if (text.items.len == 0) continue;
                try self.scan(alloc, text.items, cells.items);
                text.clearRetainingCapacity();
                cells.clearRetainingCapacity();
            } else {
                var buf: [16]u8 = undefined;
                const cluster = row.cluster(x, &buf);
                try text.appendSlice(alloc, cluster);
                @memset(try cells.addManyAsSlice(alloc, cluster.len), i);
            }
        }
    }
    var count: usize = letters.len;
    while (count < self.hints.items.len) : (count *= letters.len) self.digits += 1;
}

fn label(self: *const Links, index: usize, buf: *[6]u8) []const u8 {
    var n = index;
    var i = self.digits;
    while (i > 0) {
        i -= 1;
        buf[i] = letters[n % letters.len];
        n /= letters.len;
    }
    return buf[0..self.digits];
}

pub const Action = union(enum) { stay, cancel, open: [:0]const u8 };
pub fn key(self: *Links, sym: u32) Action {
    if (sym == c.XKB_KEY_Escape) return .cancel;
    if (sym == c.XKB_KEY_BackSpace) {
        self.typed -|= 1;
        return .stay;
    }
    if (sym > 127) return .stay;
    const ch = std.ascii.toLower(@intCast(sym));
    if (std.mem.findScalar(u8, letters, ch) == null) return .stay;
    self.prefix[self.typed] = ch;
    var buf: [6]u8 = undefined;
    for (self.hints.items, 0..) |hint, index| {
        if (!std.mem.startsWith(u8, self.label(index, &buf), self.prefix[0 .. self.typed + 1])) continue;
        if (self.typed + 1 == self.digits) return .{ .open = hint.url };
        self.typed += 1;
        break;
    }
    return .stay;
}

pub fn launch(url: [:0]const u8) bool {
    // No shell: query strings and shell punctuation are literal argv data.
    var argv = [_][*c]u8{ @constCast("xdg-open"), @constCast(url.ptr), null };
    return c.g_spawn_async(null, &argv, null, c.G_SPAWN_SEARCH_PATH | c.G_SPAWN_STDOUT_TO_DEV_NULL | c.G_SPAWN_STDERR_TO_DEV_NULL, null, null, null, null) != 0;
}

pub fn paint(self: *const Links, cr: *c.cairo_t, renderer: *Renderer, term: *zoot.Terminal) void {
    const g = &term.screen().cells;
    const cw = renderer.size.width;
    const ch = renderer.size.height;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_translate(cr, @floatFromInt(renderer.origin.x), @floatFromInt(renderer.origin.y));
    for (self.hints.items, 0..) |hint, index| {
        var buf: [6]u8 = undefined;
        const keys = self.label(index, &buf);
        if (!std.mem.startsWith(u8, keys, self.prefix[0..self.typed])) continue;
        const x = @min(hint.first % g.cols, g.cols -| self.digits);
        const y = hint.first / g.cols;
        var start = hint.first;
        Renderer.color(cr, term.palette.accent);
        while (start < hint.end) {
            const stop = @min(hint.end, (start / g.cols + 1) * g.cols);
            c.cairo_rectangle(cr, @floatFromInt((start % g.cols) * cw), @floatFromInt((start / g.cols + 1) * ch - 2), @floatFromInt((stop - start) * cw), 1);
            start = stop;
        }
        c.cairo_rectangle(cr, @floatFromInt(x * cw), @floatFromInt(y * ch), @floatFromInt(keys.len * cw), @floatFromInt(ch));
        c.cairo_fill(cr);
        for (buf[0..keys.len]) |*letter| letter.* = std.ascii.toUpper(letter.*);
        renderer.label(cr, keys, x, y, term.palette.bg);
    }
}

test "URL hints use soft wraps and OSC 8 targets, not printed shell syntax" {
    var t = try zoot.Terminal.init(std.testing.allocator, 16, 5, .{ .width = 8, .height = 16 }, .{});
    defer t.deinit();
    var links: Links = .{};
    defer links.clear(t.alloc);
    try t.feed("(https://e.test/a(b)?x=1&y=2).\r\n\x1b]8;;https://host/z\x1b\\here\x1b[0m!\x1b]8;;\x1b\\\r\nwww.example.org\r\n");
    try links.collect(&t);
    try std.testing.expectEqual(3, links.hints.items.len);
    try std.testing.expectEqualStrings("https://e.test/a(b)?x=1&y=2", links.key('S').open);
    try std.testing.expectEqualStrings("https://host/z", links.key('a').open);
    try std.testing.expectEqualStrings("https://www.example.org", links.key('d').open);
    try std.testing.expect(links.key(c.XKB_KEY_Escape) == .cancel);
}

test "hint prefixes can be corrected, and untrusted schemes never become actions" {
    var t = try zoot.Terminal.init(std.testing.allocator, 20, 16, .{ .width = 8, .height = 16 }, .{});
    defer t.deinit();
    var links: Links = .{};
    defer links.clear(t.alloc);
    for (0..14) |_| try t.feed("https://foo\r\n");
    try t.feed("https://last\r\n\x1b]8;;javascript:alert(1)\x07bad\x1b]8;;\x07");
    try links.collect(&t);
    try std.testing.expectEqual(15, links.hints.items.len);
    try std.testing.expect(links.key('s') == .stay);
    try std.testing.expect(links.key(c.XKB_KEY_BackSpace) == .stay);
    try std.testing.expect(links.key('a') == .stay);
    try std.testing.expectEqualStrings("https://last", links.key('s').open);
}
