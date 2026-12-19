const std = @import("std");
const c = @import("c");
const Parser = @import("parser.zig");
const grid = @import("grid.zig");
const colors = @import("colors.zig");
const Graphics = @import("graphics.zig");
const placeholder = @import("placeholder.zig");
const Allocator = std.mem.Allocator;
const Terminal = @This();
pub const version = @import("metadata").version;

pub const Cursor = struct {
    x: usize = 0,
    y: usize = 0,
    wrap: bool = false,
    style: grid.Style = .{},
    charset: u2 = 0,
    line_drawing: [4]bool = @splat(false),
};

pub const Caret = struct {
    shape: CursorStyle,
    blink: bool,
    visible: bool = true,

    fn init(appearance: Appearance) Caret {
        return .{ .shape = appearance.style, .blink = appearance.blink };
    }

    fn mode(self: Caret) u8 {
        const steady: u8 = switch (self.shape) {
            .block, .hollow => 2,
            .underline => 4,
            .beam => 6,
        };
        return steady - @intFromBool(self.blink);
    }
};

pub const KeyboardFlags = packed struct(u5) {
    disambiguate: bool = false,
    events: bool = false,
    alternate: bool = false,
    all: bool = false,
    associated: bool = false,
};

const KeyboardStack = struct {
    current: u5 = 0,
    saved: [8]u5 = @splat(0),
    depth: usize = 0,

    fn push(self: *KeyboardStack, value: u5) void {
        if (self.depth == self.saved.len) {
            std.mem.copyForwards(u5, self.saved[0 .. self.depth - 1], self.saved[1..]);
            self.depth -= 1;
        }
        self.saved[self.depth] = self.current;
        self.depth += 1;
        self.current = value;
    }

    fn pop(self: *KeyboardStack, count: usize) void {
        self.current = if (count > self.depth) 0 else self.saved[self.depth - count];
        self.depth -|= count;
    }
};

pub const Screen = struct {
    keyboard: KeyboardStack = .{},
    cells: grid.Grid,
    caret: Caret,
    graphics: Graphics,
    cursor: Cursor = .{},
    saved: Cursor = .{},
    top: usize = 0,
    bottom: usize,
    links: std.ArrayList([]const u8) = .empty,
    next_link: usize = 0,

    fn init(alloc: Allocator, cols: usize, rows: usize, history: usize, appearance: Appearance) !Screen {
        return .{ .cells = try .init(alloc, cols, rows, history), .bottom = rows, .graphics = .{ .alloc = alloc }, .caret = .init(appearance) };
    }

    fn clearLinks(self: *Screen) void {
        for (self.links.items) |url| self.cells.allocator.free(url);
        self.links.clearAndFree(self.cells.allocator);
        self.next_link = 0;
    }

    fn hyperlink(self: *Screen, url: []const u8) !void {
        self.cursor.style.link = 0;
        if (url.len == 0 or url.len > 4096 or !std.unicode.utf8ValidateSlice(url)) return;
        for (url) |ch| if (ch <= 0x20 or ch == 0x7f) return;
        const alloc = self.cells.allocator;
        const links = &self.links;
        if (self.next_link >= std.math.maxInt(u11)) {
            var used: std.StaticBitSet(2048) = .empty;
            self.cells.markLinks(&used);
            used.set(self.saved.style.link);
            for (links.items, 1..) |*old, i| {
                if (used.isSet(i)) continue;
                alloc.free(old.*);
                old.* = "";
            }
            self.next_link = 0;
        }
        while (self.next_link < links.items.len and links.items[self.next_link].len != 0) self.next_link += 1;
        if (self.next_link == std.math.maxInt(u11)) return;
        if (self.next_link == links.items.len) try links.append(alloc, "");
        links.items[self.next_link] = try alloc.dupe(u8, url);
        self.next_link += 1;
        self.cursor.style.link = @intCast(self.next_link);
    }

    fn deinit(self: *Screen) void {
        self.clearLinks();
        self.graphics.deinit();
        self.cells.deinit();
    }

    fn reset(self: *Screen, caret: Caret) void {
        self.clearLinks();
        self.caret = caret;
        self.cells.clearHistory();
        self.cells.blank(0, self.cells.rows, .{});
        self.cursor = .{};
        self.saved = .{};
        self.top = 0;
        self.bottom = self.cells.rows;
        self.graphics.reset();
    }

    fn resize(self: *Screen, cols: usize, rows: usize, size: Graphics.CellSize, normal: bool) !void {
        var shift: isize = 0;
        // Absolute pixel placements anchor to physical rows. Unicode
        // placements, like the characters containing them, can reflow.
        const reflow = normal and for (self.graphics.placements.items) |p| {
            if (!p.virtual and p.parent == null) break false;
        } else true;
        if (cols != self.cells.cols or rows != self.cells.rows) {
            shift = try self.cells.resize(cols, rows, &self.cursor.x, &self.cursor.y, reflow);
            self.top = 0;
            self.bottom = rows;
            self.cursor.wrap = false;
        }
        self.graphics.scroll(0, @intCast(rows), shift, true, self.cells.history, size);
    }

    fn current(self: *Screen) *grid.Row {
        return self.cells.row(@intCast(self.cursor.y));
    }

    fn restore(self: *Screen) void {
        self.cursor = self.saved;
        self.cursor.x = @min(self.cursor.x, self.cells.cols - 1);
        self.cursor.y = @min(self.cursor.y, self.cells.rows - 1);
        self.cursor.wrap = self.cursor.wrap and self.cursor.x == self.cells.cols - 1;
    }
};

pub const Modes = struct {
    app_cursor: bool = false,
    app_keypad: bool = false,
    modify_other_keys: u2 = 1,
    wrap: bool = true,
    reverse_wrap: bool = false,
    origin: bool = false,
    insert: bool = false,
    newline: bool = false,
    reverse: bool = false,
    focus: bool = false,
    paste: bool = false,
    paste_events: bool = false,
    alternate_scroll: bool = true,
    synchronized: bool = false,
    report_size: bool = false,
    mouse: u16 = 0,
    mouse_format: u16 = 0,
};

pub const CursorStyle = enum { block, beam, underline, hollow };
pub const Appearance = struct {
    theme: colors.Theme = .mocha,
    accent: colors.Accent = .{ .named = .blue },
    cursor_color: u24 = 0xffffff,
    style: CursorStyle = .beam,
    blink: bool = true,
};

alloc: Allocator,
normal: Screen,
alternate: Screen,
using_alt: bool = false,
parser: Parser = .{},
size: Graphics.CellSize,
view: usize = 0,
tabs: []bool,
modes: Modes = .{},
appearance: Appearance,
palette: colors.Palette,
last_printed: u21 = 0,
single_shift: ?u2 = null,
replies: std.ArrayList(u8) = .empty,
title: [1024:0]u8 = @splat(0),
title_dirty: bool = false,
bell: bool = false,
// The frontend handles OSC 5522 synchronously while the parser buffer is
// borrowed. A null packet revokes any outstanding paste authorization.
on_clipboard: ?*const fn (*Terminal, ?[]const u8) void = null,

pub fn init(alloc: Allocator, cols: usize, rows: usize, size: Graphics.CellSize, appearance: Appearance) !Terminal {
    var normal = try Screen.init(alloc, cols, rows, 5000, appearance);
    errdefer normal.deinit();
    var alternate = try Screen.init(alloc, cols, rows, 0, appearance);
    errdefer alternate.deinit();
    const tabs = try alloc.alloc(bool, cols);
    for (tabs, 0..) |*tab, i| tab.* = i % 8 == 0;
    return .{
        .alloc = alloc,
        .normal = normal,
        .alternate = alternate,
        .tabs = tabs,
        .size = size,
        .appearance = appearance,
        .palette = .init(appearance.theme, appearance.accent, appearance.cursor_color),
    };
}

pub fn deinit(self: *Terminal) void {
    self.normal.deinit();
    self.alternate.deinit();
    self.parser.deinit(self.alloc);
    self.replies.deinit(self.alloc);
    self.alloc.free(self.tabs);
}

pub fn screen(self: *Terminal) *Screen {
    return if (self.using_alt) &self.alternate else &self.normal;
}

pub fn keyboardFlags(self: *Terminal) KeyboardFlags {
    return @bitCast(self.screen().keyboard.current);
}

pub fn resize(self: *Terminal, cols: usize, rows: usize, size: Graphics.CellSize) !void {
    const old = self.tabs.len;
    if (old != cols) {
        self.tabs = try self.alloc.realloc(self.tabs, cols);
        if (cols > old) {
            for (self.tabs[old..], old..) |*tab, i| tab.* = i % 8 == 0;
        }
    }
    try self.normal.resize(cols, rows, size, true);
    try self.alternate.resize(cols, rows, size, false);
    self.view = @min(self.view, self.screen().cells.history);
    self.size = size;
    if (self.modes.report_size) try self.reportSize();
}

fn context(self: *Terminal) Graphics.Context {
    const s = self.screen();
    return .{ .cursor = .{ .x = @intCast(s.cursor.x), .y = @intCast(s.cursor.y) }, .size = self.size, .grid = &s.cells, .palette = &self.palette };
}

pub fn feed(self: *Terminal, bytes: []const u8) !void {
    var rest = bytes;
    while (try self.parser.next(self.alloc, &rest)) |event| {
        switch (event) {
            .ascii => |text| try self.printAscii(text),
            .request_status => |request| {
                if (std.mem.eql(u8, request, " q")) {
                    try self.reply("\x1bP1$r{d} q\x1b\\", .{self.screen().caret.mode()});
                } else if (std.mem.eql(u8, request, "r")) {
                    try self.reply("\x1bP1$r{d};{d}r\x1b\\", .{ self.screen().top + 1, self.screen().bottom });
                } else try self.reply("\x1bP0$r\x1b\\", .{});
            },
            .unicode => |text| try self.printUnicode(text),
            .control => |b| {
                if (b == '\r' and rest.len != 0 and rest[0] == '\n') {
                    rest = rest[1..];
                    self.screen().cursor.x = 0;
                    try self.advance(1);
                } else try self.control(b);
            },
            .escape => |esc| try self.escape(esc.intermediate, esc.final),
            .csi => |seq| try self.csi(seq.params, seq.final),
            .osc => |data| try self.osc(data),
            .cancel_graphics => self.screen().graphics.cancel(),
            .graphics => |apc| {
                const s = self.screen();
                if (try s.graphics.execute(apc, self.context(), &self.replies)) |movement| {
                    // The cursor follows the last image row, with immediate
                    // (not deferred text) wrap when the placement fills it.
                    const right = s.cursor.x + movement.cols;
                    const wrap = right >= s.cells.cols;
                    try self.advance(movement.rows - 1 + @intFromBool(wrap));
                    s.cursor.x = if (wrap) 0 else right;
                }
                if (s.graphics.pending == null) s.cells.dirty_all = true;
            },
        }
    }
}

fn scroll(self: *Terminal, top: usize, bottom: usize, delta: isize) !void {
    const s = self.screen();
    const full = top == 0 and bottom == s.cells.rows and delta > 0;
    const style = grid.Style{ .bg = s.cursor.style.bg };
    const count = @min(@abs(delta), bottom - top);
    try s.cells.scroll(top, bottom, if (delta < 0) -@as(isize, @intCast(count)) else @intCast(count), style);
    if (full and self.view > 0) self.view = @min(self.view + count, s.cells.history);
    if (s.graphics.placements.items.len != 0) {
        s.graphics.scroll(@intCast(top), @intCast(bottom), delta, full, s.cells.history, self.size);
        s.cells.dirty_all = true;
    }
}

fn advance(self: *Terminal, n: usize) !void {
    const s = self.screen();
    const cur = &s.cursor;
    cur.wrap = false;
    const end = if (cur.y < s.bottom) s.bottom else s.cells.rows;
    const extra = (cur.y + n + 1) -| end;
    cur.y = @min(end - 1, cur.y + n);
    if (extra != 0 and end == s.bottom) try self.scroll(s.top, s.bottom, @intCast(extra));
}

fn tabulate(self: *Terminal, forward: bool, n: usize) void {
    const cur = &self.screen().cursor;
    var count = n;
    while (count != 0) {
        if (forward) {
            if (cur.x == self.tabs.len - 1) break;
            cur.x += 1;
        } else {
            if (cur.x == 0) break;
            cur.x -= 1;
        }
        if (self.tabs[cur.x]) count -= 1;
    }
}

fn control(self: *Terminal, b: u8) !void {
    const s = self.screen();
    const cur = &s.cursor;
    switch (b) {
        7 => self.bell = true,
        8 => {
            if (cur.wrap) {
                cur.wrap = false;
            } else if (cur.x == 0 and self.modes.reverse_wrap and cur.y > s.top) {
                cur.y -= 1;
                cur.x = s.cells.cols - 1;
            } else cur.x -|= 1;
        },
        9 => self.tabulate(true, 1),
        10...12 => {
            try self.advance(1);
            if (self.modes.newline) cur.x = 0;
        },
        13 => {
            cur.x = 0;
            cur.wrap = false;
        },
        14 => cur.charset = 1,
        15 => cur.charset = 0,
        else => {},
    }
}

// VT100 special graphics, indexed by the original ASCII character '_'...'~'.
const dec_graphics = blk: {
    var chars = std.unicode.Utf8View.initComptime(" ◆▒␉␌␍␊°±␤␋┘┐┌└┼⎺⎻─⎼⎽├┤┴┬│≤≥π≠£·").iterator();
    var table: [32]u21 = undefined;
    for (&table) |*cp| cp.* = chars.nextCodepoint().?;
    break :blk table;
};

fn printAscii(self: *Terminal, text: []const u8) !void {
    const s = self.screen();
    const cur = &s.cursor;
    if (self.modes.insert or self.single_shift != null or cur.line_drawing[cur.charset]) {
        for (text) |ch| try self.print(ch);
        return;
    }
    var rest = text;
    self.last_printed = text[text.len - 1];
    while (rest.len != 0) {
        if (cur.wrap) {
            s.cells.wrap(cur.y);
            cur.x = 0;
            try self.advance(1);
        }
        const count = @min(rest.len, s.cells.cols - cur.x);
        s.cells.writeAscii(cur.y, cur.x, rest[0..count], cur.style);
        rest = rest[count..];
        cur.x += count;
        if (cur.x == s.cells.cols) {
            cur.x -= 1;
            cur.wrap = self.modes.wrap;
            if (!cur.wrap) {
                if (rest.len != 0) s.cells.writeAscii(cur.y, cur.x, rest[rest.len - 1 ..], cur.style);
                break;
            }
        }
    }
}

// Use the Unicode tables already provided by GLib. Terminal spacing marks
// combine with the preceding cell unless they have an explicit wide form.
fn cellWidth(cp: u21) u2 {
    if (cp < 0x80 or cp == placeholder.character or cp == 0xad) return 1;
    // These assigned, contiguous blocks have invariant East Asian width W.
    // Keep combining marks, punctuation and emoji on GLib's Unicode tables.
    switch (cp) {
        0x3000...0x3003, 0x3400...0x4dbf, 0x4e00...0x9fff, 0xac00...0xd7a3, 0xff01...0xff60 => return 2,
        else => {},
    }
    const category = c.g_unichar_type(cp);
    switch (category) {
        c.G_UNICODE_CONTROL,
        c.G_UNICODE_FORMAT,
        c.G_UNICODE_LINE_SEPARATOR,
        c.G_UNICODE_PARAGRAPH_SEPARATOR,
        c.G_UNICODE_NON_SPACING_MARK,
        c.G_UNICODE_ENCLOSING_MARK,
        => return 0,
        else => {},
    }
    if (c.g_unichar_iswide(cp) != 0) return 2;
    return @intFromBool(category != c.G_UNICODE_SPACING_MARK);
}

fn printUnicode(self: *Terminal, text: []const u21) !void {
    const s = self.screen();
    const cur = &s.cursor;
    var rest = text;
    while (rest.len > 0) {
        const cp = rest[0];
        const width = cellWidth(cp);
        // Zero-width and joined characters need the previous cell. Let the
        // scalar path also handle inserts, deferred wrap and the right edge.
        if (width == 0 or cp >= 0x1f000 or self.modes.insert or cur.wrap or cur.x + width > s.cells.cols) {
            try self.writeScalar(cp, width);
            rest = rest[1..];
            continue;
        }
        const limit = @min(rest.len, (s.cells.cols - cur.x) >> @intFromBool(width == 2));
        var n: usize = 1;
        while (n < limit and rest[n] < 0x1f000 and cellWidth(rest[n]) == width) n += 1;
        self.single_shift = null;
        self.last_printed = rest[n - 1];
        s.current().putUnicode(cur.x, rest[0..n], width, cur.style);
        cur.x += n * width;
        if (cur.x == s.cells.cols) {
            cur.x -= 1;
            cur.wrap = self.modes.wrap;
        }
        rest = rest[n..];
    }
}

fn print(self: *Terminal, input: u21) !void {
    const s = self.screen();
    const cur = &s.cursor;
    const dec = cur.line_drawing[self.single_shift orelse cur.charset];
    const cp = if (dec and input >= '_' and input <= '~') dec_graphics[input - '_'] else input;
    return self.writeScalar(cp, cellWidth(cp));
}

fn writeScalar(self: *Terminal, cp: u21, w: u2) !void {
    const s = self.screen();
    const cur = &s.cursor;
    self.single_shift = null;
    if (w == 0 or cp >= 0x1f000) {
        if (cur.x > 0 or cur.wrap) {
            const row = s.current();
            var x = if (cur.wrap) cur.x else cur.x - 1;
            if (row.cells[x].width == 0) x -|= 1;
            const prev = &row.cells[x];
            const marks = row.marksAt(x);
            const end = std.mem.findScalar(u21, &marks, 0) orelse marks.len;
            const joined = end != 0 and marks[end - 1] == 0x200d;
            const skin_tone = cp >= 0x1f3fb and cp <= 0x1f3ff;
            const flag = cp >= 0x1f1e6 and cp <= 0x1f1ff and prev.cp >= 0x1f1e6 and prev.cp <= 0x1f1ff and end == 0;
            if (w == 0 or joined or skin_tone or flag) {
                if (end < marks.len) try row.appendMark(self.alloc, x, cp);
                return;
            }
        }
        if (w == 0) return;
    }
    self.last_printed = cp;
    const wide = w == 2;
    const width: u2 = if (wide and s.cells.cols > 1) 2 else 1;
    if (cur.wrap or cur.x + width > s.cells.cols) {
        if (self.modes.wrap) {
            s.cells.wrap(cur.y);
            cur.x = 0;
            try self.advance(1);
        } else cur.x = @min(cur.x, s.cells.cols - width);
    }
    const row = s.current();
    if (self.modes.insert) row.insert(cur.x, width, .{ .bg = cur.style.bg });
    row.put(cur.x, .{ .cp = cp, .width = width, .style = cur.style, .narrowed = wide and width == 1 });
    cur.x += width;
    cur.wrap = cur.x == s.cells.cols and self.modes.wrap;
    cur.x = @min(cur.x, s.cells.cols - 1);
}

fn reset(self: *Terminal, hard: bool) void {
    if (self.on_clipboard) |handle| handle(self, null);
    self.modes = .{};
    self.normal.keyboard = .{};
    self.alternate.keyboard = .{};
    const caret = Caret.init(self.appearance);
    self.normal.cells.dirty_all = true;
    self.alternate.cells.dirty_all = true;
    self.last_printed = 0;
    self.single_shift = null;
    if (hard) {
        self.normal.reset(caret);
        self.alternate.reset(caret);
        self.using_alt = false;
        self.view = 0;
        self.palette = .init(self.appearance.theme, self.appearance.accent, self.appearance.cursor_color);
        for (self.tabs, 0..) |*tab, i| tab.* = i % 8 == 0;
    } else {
        const s = self.screen();
        s.caret = caret;
        s.top = 0;
        s.bottom = s.cells.rows;
        s.cursor.style = .{};
        s.cursor.wrap = false;
        s.saved = .{};
    }
}

fn escape(self: *Terminal, intermediate: u8, b: u8) !void {
    const s = self.screen();
    if (intermediate != 0) {
        if (intermediate >= '(' and intermediate <= '+') s.cursor.line_drawing[intermediate - '('] = b == '0';
        if (intermediate == '#' and b == '8') {
            for (0..s.cells.rows) |y| s.cells.row(@intCast(y)).fill('E');
        }
        return;
    }
    switch (b) {
        '7' => s.saved = s.cursor,
        '8' => s.restore(),
        'c' => self.reset(true),
        'D', 'E' => {
            try self.advance(1);
            if (b == 'E') s.cursor.x = 0;
        },
        'M' => {
            s.cursor.wrap = false;
            if (s.cursor.y == s.top) try self.scroll(s.top, s.bottom, -1) else s.cursor.y -|= 1;
        },
        'H' => self.tabs[s.cursor.x] = true,
        'N', 'O' => self.single_shift = if (b == 'N') 2 else 3,
        '=', '>' => self.modes.app_keypad = b == '=',
        'Z' => try self.reply("\x1b[?62;22c", .{}),
        else => {},
    }
}

fn reply(self: *Terminal, comptime fmt: []const u8, args: anytype) !void {
    try self.replies.print(self.alloc, fmt, args);
}

fn reportSize(self: *Terminal) !void {
    const g = &self.screen().cells;
    try self.reply("\x1b[48;{d};{d};{d};{d}t", .{ g.rows, g.cols, g.rows * self.size.height, g.cols * self.size.width });
}

fn modeFlag(self: *Terminal, private: bool, mode: usize) ?*bool {
    const m = &self.modes;
    if (!private) return switch (mode) {
        4 => &m.insert,
        20 => &m.newline,
        else => null,
    };
    return switch (mode) {
        1 => &m.app_cursor,
        5 => &m.reverse,
        6 => &m.origin,
        7 => &m.wrap,
        12 => &self.screen().caret.blink,
        25 => &self.screen().caret.visible,
        45 => &m.reverse_wrap,
        66 => &m.app_keypad,
        1004 => &m.focus,
        1007 => &m.alternate_scroll,
        2004 => &m.paste,
        2026 => &m.synchronized,
        2048 => &m.report_size,
        5522 => &m.paste_events,
        else => null,
    };
}

fn setMode(self: *Terminal, private: bool, mode: usize, enabled: bool) !void {
    const s = self.screen();
    if (self.modeFlag(private, mode)) |flag| {
        flag.* = enabled;
        if (private) switch (mode) {
            5 => s.cells.dirty_all = true,
            6 => {
                s.cursor.x = 0;
                s.cursor.y = if (enabled) s.top else 0;
                s.cursor.wrap = false;
            },
            7 => if (!enabled) {
                s.cursor.wrap = false;
            },
            2048 => if (enabled) try self.reportSize(),
            5522 => if (!enabled) {
                if (self.on_clipboard) |handle| handle(self, null);
            },
            else => {},
        };
    } else if (private) switch (mode) {
        9, 1000, 1002, 1003 => self.modes.mouse = if (enabled) @intCast(mode) else 0,
        1006, 1015, 1016 => self.modes.mouse_format = if (enabled) @intCast(mode) else 0,
        47, 1047, 1049 => {
            if (self.using_alt == enabled) return;
            self.view = 0;
            self.using_alt = enabled;
            // The alternate screen inherits the caller's cursor, but programs
            // changing it (DECSCUSR / DEC modes 12 and 25) must not change the
            // cursor that will be shown when the main screen is restored.
            if (mode != 47) self.alternate.reset(self.normal.caret);
            self.screen().cells.dirty_all = true;
        },
        1048 => if (enabled) {
            s.saved = s.cursor;
        } else s.restore(),
        else => {},
    };
}

fn getMode(self: *Terminal, private: bool, mode: usize) ?bool {
    if (self.modeFlag(private, mode)) |flag| return flag.*;
    if (!private) return null;
    return switch (mode) {
        9, 1000, 1002, 1003 => self.modes.mouse == mode,
        1006, 1015, 1016 => self.modes.mouse_format == mode,
        47, 1047, 1049 => self.using_alt,
        else => null,
    };
}

fn eraseDisplay(self: *Terminal, mode: usize) void {
    const s = self.screen();
    const cur = &s.cursor;
    const style = grid.Style{ .bg = cur.style.bg };
    if (mode == 3) {
        self.view = 0;
        s.cells.clearHistory();
        s.graphics.scroll(0, @intCast(s.cells.rows), 0, true, 0, self.size);
        return;
    }
    if (mode > 2) return;
    if (mode == 2) s.graphics.clearVisible(self.context());
    if (mode == 0) s.current().erase(cur.x, s.cells.cols, style);
    if (mode == 1) s.current().erase(0, cur.x + 1, style);
    s.cells.blank(if (mode == 0) cur.y + 1 else 0, if (mode == 1) cur.y else s.cells.rows, style);
}

fn csi(self: *Terminal, params: []const u8, final: u8) !void {
    var data = params;
    const prefix = if (data.len > 0 and data[0] >= '<' and data[0] <= '?') data[0] else 0;
    if (prefix != 0) data = data[1..];
    const intermediate = if (data.len != 0 and data[data.len - 1] < '0') data[data.len - 1] else 0;
    if (intermediate != 0) data = data[0 .. data.len - 1];
    const s = self.screen();
    const cur = &s.cursor;
    if (final == 'm' and prefix == 0 and intermediate == 0) {
        const link = cur.style.link;
        colors.sgr(&cur.style, data);
        cur.style.link = link;
        return;
    }
    var values: [32]usize = @splat(0);
    var len: usize = 0;
    var iter = std.mem.splitScalar(u8, data, ';');
    while (iter.next()) |val| {
        if (len == values.len) return;
        if (val.len > 0) values[len] = std.fmt.parseInt(u32, val, 10) catch return;
        len += 1;
    }
    const first = values[0];
    const n = @max(1, first);
    const private = prefix == '?';
    const cols = s.cells.cols;
    const rows = s.cells.rows;
    if (intermediate != 0) {
        if (intermediate == '$' and final == 'p') {
            const status: u8 = if (self.getMode(private, first)) |on| if (on) 1 else 2 else 0;
            try self.reply("\x1b[{s}{d};{d}$y", .{ if (private) "?" else "", first, status });
        } else if (intermediate == ' ' and final == 'q' and first <= 6) {
            s.caret.shape = switch (first) {
                0 => self.appearance.style,
                3, 4 => .underline,
                5, 6 => .beam,
                else => .block,
            };
            s.caret.blink = if (first == 0) self.appearance.blink else first % 2 == 1;
        } else if (intermediate == '!' and final == 'p') self.reset(false);
        return;
    }
    if (final == 'c') {
        if (first != 0) return;
        switch (prefix) {
            0 => try self.reply("\x1b[?62;22c", .{}),
            '>' => try self.reply("\x1b[>1;100;0c", .{}),
            '=' => try self.reply("\x1bP!|5A4F4F54\x1b\\", .{}),
            else => {},
        }
        return;
    }
    if (prefix == '>' and final == 'q') return self.reply("\x1bP>|zoot(" ++ version ++ ")\x1b\\", .{});
    if (final == 'u' and prefix != 0) {
        const keyboard = &s.keyboard;
        const flags: u5 = @truncate(first);
        switch (prefix) {
            '?' => if (data.len == 0) try self.reply("\x1b[?{d}u", .{keyboard.current}),
            '>' => if (len == 1) keyboard.push(flags),
            '<' => if (len == 1) keyboard.pop(n),
            '=' => if (len <= 2) {
                switch (if (len == 1) 1 else values[1]) {
                    1 => keyboard.current = flags,
                    2 => keyboard.current |= flags,
                    3 => keyboard.current &= ~flags,
                    else => {},
                }
            },
            else => {},
        }
        return;
    }
    if (first == 4 and prefix == '?' and final == 'm')
        return self.reply("\x1b[>4;{d}m", .{self.modes.modify_other_keys});
    if (first == 4 and prefix == '>') {
        if (final == 'm' and len <= 2 and values[1] <= 2)
            self.modes.modify_other_keys = if (len == 1) 1 else @intCast(values[1]);
        if (final == 'n') self.modes.modify_other_keys = 1;
        return;
    }
    if (prefix != 0 and !private) return;
    if (final == 'h' or final == 'l') {
        for (values[0..len]) |mode| try self.setMode(private, mode, final == 'h');
        return;
    }
    if (final == 'n') {
        if (first == 5 and !private) try self.reply("\x1b[0n", .{});
        if (first == 6) try self.reply("\x1b[{s}{d};{d}R", .{ if (private) "?" else "", cur.y + 1 -| (if (self.modes.origin) s.top else 0), cur.x + 1 });
        if (first == 996 and private) try self.reply("\x1b[?997;{d}n", .{@as(u8, if (self.appearance.theme == .latte) 2 else 1)});
        return;
    }
    if (private) return;
    const style = grid.Style{ .bg = cur.style.bg };
    const top = if (self.modes.origin) s.top else 0;
    const bottom = if (self.modes.origin) s.bottom else rows;
    const y_min = if (cur.y >= s.top) s.top else 0;
    const y_max = if (cur.y < s.bottom) s.bottom else rows;
    switch (final) {
        'A', 'F' => cur.y = @max(y_min, cur.y -| n),
        'B', 'e', 'E' => cur.y = @min(y_max - 1, cur.y + n),
        'C', 'a' => cur.x = @min(cols - 1, cur.x + n),
        'D' => cur.x -|= n,
        'H', 'f' => {
            cur.y = @min(bottom - 1, top + n - 1);
            cur.x = @min(cols - 1, values[1] -| 1);
        },
        'G', '`' => cur.x = @min(cols - 1, n - 1),
        'd' => cur.y = @min(bottom - 1, top + n - 1),
        'I', 'Z' => self.tabulate(final == 'I', n),
        'g' => if (first == 0) {
            self.tabs[cur.x] = false;
        } else if (first == 3) {
            @memset(self.tabs, false);
        },
        'J' => self.eraseDisplay(first),
        'K' => if (first <= 2) s.current().erase(if (first == 0) cur.x else 0, if (first == 1) cur.x + 1 else cols, style),
        'X' => s.current().erase(cur.x, @min(cols, cur.x + n), style),
        '@' => s.current().insert(cur.x, n, style),
        'P' => s.current().delete(cur.x, n, style),
        'L', 'M', 'S', 'T' => {
            const line_op = final == 'L' or final == 'M';
            if (line_op and (cur.y < s.top or cur.y >= s.bottom)) return;
            const start = if (line_op) cur.y else s.top;
            const amount: isize = @intCast(@min(n, s.bottom - start));
            try self.scroll(start, s.bottom, if (final == 'L' or final == 'T') -amount else amount);
            if (line_op) cur.x = 0;
        },
        'r' => {
            const last = if (values[1] == 0) rows else @min(values[1], rows);
            if (n >= last) return;
            s.top = n - 1;
            s.bottom = last;
            cur.x = 0;
            cur.y = if (self.modes.origin) s.top else 0;
        },
        'b' => {
            if (self.last_printed == 0) return;
            var left = @min(n, cols * rows);
            if (self.last_printed < 128 and self.single_shift == null and !cur.line_drawing[cur.charset]) {
                var run: [1024]u8 = undefined;
                @memset(run[0..@min(run.len, left)], @intCast(self.last_printed));
                while (left != 0) {
                    const count = @min(left, run.len);
                    try self.printAscii(run[0..count]);
                    left -= count;
                }
            } else for (0..left) |_| try self.print(self.last_printed);
            return;
        },
        's' => {
            s.saved = cur.*;
            return;
        },
        'u' => return s.restore(),
        't' => return switch (first) {
            11 => self.reply("\x1b[1t", .{}),
            13 => self.reply("\x1b[3;0;0t", .{}),
            14, 15 => self.reply("\x1b[{d};{d};{d}t", .{ first - 10, rows * self.size.height, cols * self.size.width }),
            16 => self.reply("\x1b[6;{d};{d}t", .{ self.size.height, self.size.width }),
            18, 19 => self.reply("\x1b[{d};{d};{d}t", .{ first - 10, rows, cols }),
            else => {},
        },
        else => return,
    }
    if (final == 'E' or final == 'F') cur.x = 0;
    cur.wrap = false;
}

fn colorRequest(self: *Terminal, op: u16, idx: ?u8, color: *u32, spec: []const u8) !bool {
    if (std.mem.eql(u8, spec, "?")) {
        const rgb = color.*;
        try self.reply("\x1b]{d};", .{op});
        if (idx) |i| try self.reply("{d};", .{i});
        try self.reply("rgb:{x:0>4}/{x:0>4}/{x:0>4}\x1b\\", .{ (rgb >> 16) * 257, (rgb >> 8 & 255) * 257, (rgb & 255) * 257 });
        return false;
    }
    color.* = colors.parse(spec) orelse return false;
    return true;
}

fn osc(self: *Terminal, data: []const u8) !void {
    const semi = std.mem.findScalar(u8, data, ';') orelse data.len;
    const op = std.fmt.parseInt(u16, data[0..semi], 10) catch return;
    const text = if (semi < data.len) data[semi + 1 ..] else "";
    var changed = true;
    switch (op) {
        0, 2 => {
            if (text.len > self.title.len or !std.unicode.utf8ValidateSlice(text)) return;
            @memcpy(self.title[0..text.len], text);
            self.title[text.len] = 0;
            self.title_dirty = true;
            return;
        },
        8 => {
            const sep = std.mem.findScalar(u8, text, ';') orelse return;
            return self.screen().hyperlink(text[sep + 1 ..]);
        },
        4, 104 => {
            var parts = std.mem.tokenizeScalar(u8, text, ';');
            if (op == 104 and text.len == 0) self.palette.table = self.palette.base.table;
            changed = op == 104;
            while (parts.next()) |index| {
                const idx = std.fmt.parseInt(u8, index, 10) catch break;
                if (op == 104) {
                    self.palette.table[idx] = self.palette.base.table[idx];
                } else if (try self.colorRequest(op, idx, &self.palette.table[idx], parts.next() orelse break)) changed = true;
            }
        },
        10, 11, 12 => {
            const ptr = switch (op) {
                10 => &self.palette.fg,
                11 => &self.palette.bg,
                else => &self.palette.caret,
            };
            changed = try self.colorRequest(op, null, ptr, text);
        },
        110 => self.palette.fg = self.palette.base.fg,
        111 => self.palette.bg = self.palette.base.bg,
        112 => self.palette.caret = self.appearance.cursor_color,
        5522 => {
            if (self.on_clipboard) |handle| handle(self, text);
            return;
        },
        else => return,
    }
    if (changed) {
        self.normal.cells.dirty_all = true;
        self.alternate.cells.dirty_all = true;
        const palette = self.palette.imageColors();
        self.normal.graphics.recolor(&palette);
        self.alternate.graphics.recolor(&palette);
    }
}
