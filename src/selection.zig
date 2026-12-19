const std = @import("std");
const zoot = @import("zoot");
const Selection = @This();
const Grid = zoot.grid.Grid;

pub const Point = struct {
    x: usize,
    y: isize,

    fn before(a: Point, b: Point) bool {
        return a.y < b.y or (a.y == b.y and a.x < b.x);
    }
};

anchor: Point,
end: Point,

pub fn contains(self: Selection, x: usize, y: isize) bool {
    const p: Point = .{ .x = x, .y = y };
    if (self.end.before(self.anchor)) return !p.before(self.end) and !self.anchor.before(p);
    return !p.before(self.anchor) and !self.end.before(p);
}

pub fn line(g: *const Grid, y: isize) Selection {
    return .{ .anchor = .{ .x = 0, .y = y }, .end = .{ .x = g.cols - 1, .y = y } };
}

fn wordClass(cp: u21) u2 {
    if (cp == ' ' or cp == '\t') return 0;
    if (cp >= 128 or std.ascii.isAlphanumeric(@intCast(cp)) or cp == '_') return 1;
    return 2;
}

pub fn word(g: *const Grid, point: Point) Selection {
    const cells = g.row(point.y).cells;
    var start = point.x;
    if (cells[start].width == 0) start -= 1;
    var last = start;
    const class = wordClass(cells[start].cp);
    while (start > 0) {
        const prev = start - @as(usize, if (cells[start - 1].width == 0) 2 else 1);
        if (wordClass(cells[prev].cp) != class) break;
        start = prev;
    }
    while (last + 1 < g.cols and (cells[last + 1].width == 0 or wordClass(cells[last + 1].cp) == class)) last += 1;
    return .{ .anchor = .{ .x = start, .y = point.y }, .end = .{ .x = last, .y = point.y } };
}

pub const Span = struct { start: usize, end: usize };

pub fn span(self: Selection, y: isize, cols: usize) ?Span {
    var first = self.anchor;
    var last = self.end;
    if (last.before(first)) std.mem.swap(Point, &first, &last);
    if (y < first.y or y > last.y) return null;
    return .{ .start = if (y == first.y) first.x else 0, .end = if (y == last.y) last.x + 1 else cols };
}

// Use the same text stream to copy and to check whether the live highlight
// still describes what was selected. Unrelated PTY output allocates nothing.
fn extract(self: Selection, cells: *const Grid, out: anytype) !void {
    var y = @min(self.anchor.y, self.end.y);
    const last = @max(self.anchor.y, self.end.y);
    while (y <= last) : (y += 1) {
        const row = cells.row(y);
        var range = self.span(y, cells.cols).?;
        if (row.cells[range.start].width == 0) range.start -= 1;
        const hard = !row.wrapped or y == last;
        if (hard) while (range.end > range.start) {
            const x = range.end - 1;
            const cell = row.cells[x];
            if (cell.width != 0 and cell.cp != zoot.placeholder and (cell.cp != ' ' or row.hasMarks(x))) break;
            range.end -= 1;
        };
        const bytes = row.asciiText();
        if (bytes != null and range.end <= bytes.?.len) {
            try out.writeAll(bytes.?[range.start..range.end]);
        } else for (row.cells[range.start..range.end], range.start..) |cell, x| {
            if (cell.width == 0 or cell.cp == zoot.placeholder) continue;
            var buf: [16]u8 = undefined;
            try out.writeAll(row.cluster(x, &buf));
        }
        if (hard and y < last) try out.writeAll("\n");
    }
}

pub fn copy(self: Selection, alloc: std.mem.Allocator, cells: *const Grid) ![]u8 {
    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    self.extract(cells, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub fn matches(self: Selection, cells: *const Grid, original: []const u8) bool {
    const Compare = struct {
        remaining: []const u8,
        fn writeAll(out: *@This(), bytes: []const u8) !void {
            if (!std.mem.startsWith(u8, out.remaining, bytes)) return error.Replaced;
            out.remaining = out.remaining[bytes.len..];
        }
    };
    var out: Compare = .{ .remaining = original };
    self.extract(cells, &out) catch return false;
    return out.remaining.len == 0;
}

test "selection keeps visible text through concurrent overwrites and history eviction" {
    const alloc = std.testing.allocator;
    var g = try Grid.init(alloc, 6, 2, 1);
    defer g.deinit();
    g.row(0).putAscii(0, "before", .{});
    g.row(1).put(0, .{ .cp = '界', .width = 2 });
    try g.row(1).appendMark(alloc, 0, 0x301);
    try g.scroll(0, 2, 1, .{});
    var frozen = try g.snapshot(1);
    defer frozen.deinit();
    g.row(0).putAscii(0, "after!", .{});
    try g.scroll(0, 2, 2, .{});
    const range: Selection = .{ .anchor = .{ .x = 0, .y = 0 }, .end = .{ .x = 1, .y = 1 } };
    const bytes = try range.copy(alloc, &frozen);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("before\n界\u{301}", bytes);
    try std.testing.expect(range.matches(&frozen, bytes));
    try std.testing.expect(!range.matches(&g, bytes));
}

test "reverse drag joins wrapped rows and includes both halves of wide glyphs once" {
    const alloc = std.testing.allocator;
    var term = try zoot.Terminal.init(alloc, 4, 3, .{ .width = 8, .height = 16 }, .{});
    defer term.deinit();
    try term.feed("ab中\u{301}D\r\nE");
    const range: Selection = .{ .anchor = .{ .x = 1, .y = 2 }, .end = .{ .x = 3, .y = 0 } };
    const text = try range.copy(alloc, &term.screen().cells);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("中\u{301}D\nE", text);
}
