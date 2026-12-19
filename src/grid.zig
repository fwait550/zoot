const std = @import("std");
const c = @import("c");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

// RGB occupies the low 24 bits verbatim. The next 256 values name palette
// entries, leaving the default distinct from both black and palette index 0.
pub const Color = enum(u25) {
    default = 0x1000100,
    _,

    pub fn rgb(v: u24) Color {
        return @fromBackingInt(v);
    }

    pub fn indexed(i: u8) Color {
        return @fromBackingInt(0x1000000 | @as(u25, i));
    }

    pub fn isIndexed(self: Color) bool {
        return @backingInt(self) >= 0x1000000 and self != .default;
    }

    pub fn value(self: Color) u24 {
        return if (self == .default) 0 else @truncate(@backingInt(self));
    }
};

pub const Style = packed struct(u96) {
    fg: Color = .default,
    bg: Color = .default,
    underline_color: Color = .default,
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: u3 = 0,
    blink: bool = false,
    inverse: bool = false,
    conceal: bool = false,
    strike: bool = false,
    link: u11 = 0,

    pub fn eql(a: Style, b: Style) bool {
        return @backingInt(a) == @backingInt(b);
    }
};

pub const Cell = packed struct(u121) {
    cp: u21 = ' ',
    width: u2 = 1,
    // Distinguish printed spaces from unused columns during reflow.
    explicit_space: bool = false,
    // A two-column glyph temporarily rendered in a one-column grid.
    narrowed: bool = false,
    style: Style = .{},

    fn empty(self: *const Cell) bool {
        return @backingInt(self.*) == @backingInt(Cell{});
    }
};

const Marks = packed struct {
    first: u21 = 0,
    second: u21 = 0,
    third: u21 = 0,
};

pub const Row = struct {
    cells: []Cell,
    // Only rows with combining characters need a parallel array of cells.len.
    marks: ?[*]Marks = null,
    /// The next physical row continues this logical line.
    wrapped: bool = false,
    dirty_start: usize = 0,
    dirty_end: usize = std.math.maxInt(usize),
    blinking: bool = false,
    // Conservative; when true every cell has the default style.
    plain: bool = true,
    // Fresh unstyled lines can travel from the PTY to scrollback as bytes.
    // A viewport read or non-linear edit materializes the cells on demand.
    ascii: ?[*]u8 = null,
    encoding: enum { cells, ascii, both } = .cells,
    // Exact byte count for ASCII, upper bound on used columns otherwise.
    extent: usize = std.math.maxInt(usize),

    fn expand(self: *Row) *Row {
        if (self.encoding == .ascii) {
            const bytes = self.ascii.?[0..self.extent];
            for (self.cells[0..bytes.len], bytes) |*cell, cp| cell.* = .{ .cp = cp, .explicit_space = cp == ' ' };
            @memset(self.cells[bytes.len..], .{});
            self.encoding = .both;
        }
        return self;
    }

    pub fn damage(self: *Row, left: usize, right: usize) void {
        self.dirty_start = @min(self.dirty_start, left);
        self.dirty_end = @max(self.dirty_end, right);
    }

    pub fn clean(self: *Row) void {
        self.dirty_start = self.cells.len;
        self.dirty_end = 0;
    }

    pub fn marksAt(self: *const Row, x: usize) [3]u21 {
        const marks = self.marks orelse return @splat(0);
        const m = marks[x];
        return .{ m.first, m.second, m.third };
    }

    pub fn asciiText(self: *const Row) ?[]const u8 {
        return if (self.encoding == .cells) null else self.ascii.?[0..self.extent];
    }

    pub fn cluster(self: *const Row, x: usize, buf: *[16]u8) []const u8 {
        var len: usize = std.unicode.utf8Encode(self.cells[x].cp, buf) catch unreachable;
        for (self.marksAt(x)) |mark| {
            if (mark == 0) break;
            len += std.unicode.utf8Encode(mark, buf[len..]) catch unreachable;
        }
        return buf[0..len];
    }

    pub fn hasMarks(self: *const Row, x: usize) bool {
        const marks = self.marks orelse return false;
        return marks[x].first != 0;
    }

    fn ensureMarks(self: *Row, allocator: Allocator) ![*]Marks {
        if (self.marks) |marks| return marks;
        const marks = try allocator.alloc(Marks, self.cells.len);
        @memset(marks, .{});
        self.marks = marks.ptr;
        return marks.ptr;
    }

    pub fn appendMark(self: *Row, allocator: Allocator, x: usize, cp: u21) !void {
        assert(x < self.cells.len and cp != 0);
        const marks = try self.ensureMarks(allocator);
        const m = &marks[x];
        if (m.first == 0) {
            m.first = cp;
        } else if (m.second == 0) {
            m.second = cp;
        } else if (m.third == 0) {
            m.third = cp;
        } else return;
        self.encoding = .cells;
        self.extent = @max(self.extent, x + 1);
        self.damage(x, x + self.cells[x].width);
    }

    fn freeMarks(self: *Row, allocator: Allocator) void {
        if (self.marks) |marks| {
            allocator.free(marks[0..self.cells.len]);
            self.marks = null;
        }
    }

    // Resize and reflow fill fresh rows from left to right. Skip unmarked
    // chunks, including those split off from an otherwise marked source row.
    fn copyMarks(self: *Row, allocator: Allocator, x: usize, src: *const Row, start: usize, count: usize) !void {
        const marks = src.marks orelse return;
        for (marks[start..][0..count], 0..) |m, i| {
            if (m.first == 0) continue;
            const dest = try self.ensureMarks(allocator);
            @memcpy(dest[x + i .. x + count], marks[start + i .. start + count]);
            break;
        }
    }

    fn used(self: *const Row) usize {
        if (self.encoding != .cells) return self.extent;
        var end = @min(self.cells.len, self.extent);
        while (end > 0 and self.cells[end - 1].empty() and !self.hasMarks(end - 1)) end -= 1;
        return end;
    }

    // Blank any orphaned halves just outside the write. Return whether the
    // operation covers the entire row (including those halves).
    fn beginWrite(self: *Row, start: usize, end: usize, style: Style) bool {
        var left = start;
        var right = end;
        if (self.cells[start].width == 0) {
            left -= 1;
            self.cells[left] = .{ .style = style };
        }
        if (end < self.cells.len and self.cells[end].width == 0) {
            self.cells[end] = .{ .style = style };
            right += 1;
        }
        if (self.marks) |marks| @memset(marks[left..right], .{});
        self.damage(left, right);
        self.encoding = .cells;
        self.extent = @max(self.extent, right);
        const whole = left == 0 and right == self.cells.len;
        self.blinking = style.blink or (!whole and self.blinking);
        self.plain = (whole or self.plain) and style.eql(.{});
        return whole;
    }

    pub fn fill(self: *Row, cp: u21) void {
        _ = self.beginWrite(0, self.cells.len, .{});
        @memset(self.cells, .{ .cp = cp, .explicit_space = cp == ' ' });
        self.wrapped = false;
    }

    pub fn erase(self: *Row, start: usize, end: usize, style: Style) void {
        if (start == end) return;
        const clear = style.eql(.{});
        if (clear and start >= self.extent) {
            if (start == 0 and end == self.cells.len) self.wrapped = false;
            return;
        }
        const previous = self.extent;
        if (self.beginWrite(start, end, style)) self.wrapped = false;
        @memset(self.cells[start..end], .{ .style = style });
        if (clear and end >= previous) self.extent = start;
    }

    pub fn putAscii(self: *Row, x: usize, bytes: []const u8, style: Style) void {
        self.putRun(x, bytes, 1, style);
    }

    pub fn putUnicode(self: *Row, x: usize, chars: []const u21, width: u2, style: Style) void {
        self.putRun(x, chars, width, style);
    }

    // Only the edges of a run can split a pre-existing wide character.
    fn putRun(self: *Row, x: usize, chars: anytype, width: u2, style: Style) void {
        if (chars.len == 0) return;
        const end = x + chars.len * width;
        assert(end <= self.cells.len and (width == 1 or width == 2));
        // A TUI may resend the entire screen on every keystroke. Skip matching
        // runs only on clean rows where this can avoid repainting pixels.
        if (self.dirty_end == 0 and self.marks == null and end <= self.extent) {
            for (chars, 0..) |cp, i| {
                const cell = self.cells[x + i * width];
                if (cell.cp != cp or cell.width != width or cell.narrowed or cell.explicit_space != (cp == ' ') or !cell.style.eql(style)) break;
            } else return;
        }
        _ = self.beginWrite(x, end, style);
        for (chars, 0..) |cp, i| {
            const col = x + i * width;
            self.cells[col] = .{ .cp = cp, .width = width, .explicit_space = cp == ' ', .style = style };
            if (width == 2) self.cells[col + 1] = .{ .width = 0, .style = style };
        }
    }

    pub fn put(self: *Row, x: usize, cell: Cell) void {
        assert(cell.width == 1 or cell.width == 2);
        const end = x + cell.width;
        assert(end <= self.cells.len);
        _ = self.beginWrite(x, end, cell.style);
        self.cells[x] = cell;
        self.cells[x].explicit_space = cell.cp == ' ';
        if (cell.width == 2) self.cells[x + 1] = .{ .width = 0, .style = cell.style };
    }

    fn restoreWide(self: *Row, x: usize) void {
        self.extent = @max(self.extent, x + 2);
        self.cells[x].width = 2;
        self.cells[x].narrowed = false;
        self.cells[x + 1] = .{ .width = 0, .style = self.cells[x].style };
    }

    fn splitAt(self: *Row, x: usize, style: Style) void {
        if (x < self.cells.len and self.cells[x].width == 0) {
            @memset(self.cells[x - 1 .. x + 1], .{ .style = style });
            if (self.marks) |marks| @memset(marks[x - 1 .. x + 1], .{});
        }
    }

    pub fn insert(self: *Row, x: usize, n: usize, style: Style) void {
        self.shift(x, n, style, true);
    }

    pub fn delete(self: *Row, x: usize, n: usize, style: Style) void {
        self.shift(x, n, style, false);
    }

    fn shift(self: *Row, x: usize, n: usize, style: Style, right: bool) void {
        const count = @min(n, self.cells.len - x);
        if (count == 0) return;
        const stop = self.cells.len - count;
        const src = if (right) x else x + count;
        const dest = if (right) x + count else x;
        const blank = if (right) x else stop;
        self.splitAt(x, style);
        self.splitAt(if (right) stop else src, style);
        const len = stop - x;
        @memmove(self.cells[dest..][0..len], self.cells[src..][0..len]);
        @memset(self.cells[blank..][0..count], .{ .style = style });
        if (self.marks) |marks| {
            @memmove(marks[dest..][0..len], marks[src..][0..len]);
            @memset(marks[blank..][0..count], .{});
        }
        self.damage(x -| 1, self.cells.len);
        self.encoding = .cells;
        self.extent = self.cells.len;
        self.plain = self.plain and style.eql(.{});
        if (count == self.cells.len) self.wrapped = false;
    }
};

// Scrollback is immutable. Keep only the low 25 bits of each Cell (glyph,
// width and flags), followed by a style only where it changes. Marks move
// with the line; common single-style output never needs a style table.
const Saved = struct {
    const change: u32 = 1 << 31;
    const glyph_mask = (1 << (@bitSizeOf(Cell) - @bitSizeOf(Style))) - 1;
    words: []u32 = &.{},
    marks: ?[*]Marks = null,
    used: u32 = 0,
    width: u32 = 0,
    wrapped: bool = false,
    ascii: bool = false,

    fn release(self: *Saved, allocator: Allocator, cols: usize) void {
        allocator.free(self.words);
        if (self.marks) |m| allocator.free(m[0..cols]);
        self.* = .{};
    }

    // Preflight the entire scroll before transferring ownership of any marks.
    fn reserve(self: *Saved, allocator: Allocator, src: *const Row) !void {
        const width = @min(src.extent, src.cells.len);
        var needed = if (src.encoding == .cells) width else (width + 3) / 4;
        if (!src.plain) {
            var style: Style = .{};
            for (src.cells[0..width]) |cell| {
                if (!cell.style.eql(style)) needed += 3;
                style = cell.style;
            }
        }
        if (self.words.len < needed) self.words = try allocator.realloc(self.words, needed);
    }

    fn store(self: *Saved, allocator: Allocator, src: *Row) void {
        self.width = @intCast(src.used());
        if (self.marks) |m| allocator.free(m[0..src.cells.len]);
        self.marks = src.marks;
        src.marks = null;
        self.wrapped = src.wrapped;
        self.ascii = src.encoding != .cells;
        if (self.ascii) {
            self.used = self.width;
            @memcpy(std.mem.sliceAsBytes(self.words)[0..self.width], src.ascii.?[0..self.width]);
            return;
        }
        if (src.plain) {
            self.used = self.width;
            for (src.cells[0..self.width], self.words[0..self.width]) |cell, *word|
                word.* = @truncate(@backingInt(cell) & glyph_mask);
            return;
        }
        var style: Style = .{};
        var i: usize = 0;
        for (src.cells[0..self.width]) |cell| {
            self.words[i] = @truncate(@backingInt(cell) & glyph_mask);
            if (!cell.style.eql(style)) {
                style = cell.style;
                self.words[i] |= change;
                self.words[i + 1 ..][0..3].* = @bitCast(style);
                i += 3;
            }
            i += 1;
        }
        self.used = @intCast(i);
    }

    fn load(self: *const Saved, dest: *Row) void {
        dest.* = .{ .cells = dest.cells, .marks = self.marks, .wrapped = self.wrapped, .plain = self.used == self.width, .extent = self.width };
        if (self.ascii) {
            dest.ascii = std.mem.sliceAsBytes(self.words).ptr;
            dest.encoding = .ascii;
            dest.clean();
            return;
        }
        var style: Style = .{};
        var i: usize = 0;
        @memset(dest.cells[self.width..], .{});
        for (dest.cells[0..self.width]) |*cell| {
            const glyph = self.words[i];
            i += 1;
            if (glyph & change != 0) {
                style = @bitCast(self.words[i..][0..3].*);
                dest.blinking = dest.blinking or style.blink;
                i += 3;
            }
            cell.* = @fromBackingInt(@as(u121, glyph & glyph_mask));
            cell.style = style;
        }
        dest.clean();
    }
};

const Cached = struct {
    number: ?usize = null,
    row: Row,
};

pub const Grid = struct {
    cols: usize,
    rows: usize,
    history: usize = 0,
    allocator: Allocator,
    slots: []Row,
    head: usize = 0,
    saved: []Saved,
    pushed: usize = 0,
    cache: []Cached,
    storage: []Cell,
    plain_bytes: []u8,
    dirty_all: bool = true,

    pub fn init(allocator: Allocator, cols: usize, rows: usize, history_limit: usize) !Grid {
        const saved = try allocator.alloc(Saved, history_limit);
        errdefer allocator.free(saved);
        @memset(saved, .{});
        return initViewport(allocator, cols, rows, saved);
    }

    fn initViewport(allocator: Allocator, cols: usize, rows: usize, saved: []Saved) !Grid {
        assert(cols > 0 and rows > 0);
        const history_limit = saved.len;
        const slots = try allocator.alloc(Row, rows);
        errdefer allocator.free(slots);
        // At least two scratch rows when possible: reflow peeks one row ahead.
        const cache = try allocator.alloc(Cached, @min(history_limit, @max(2, rows)));
        errdefer allocator.free(cache);
        const storage = try allocator.alloc(Cell, try std.math.mul(usize, rows + cache.len, cols));
        errdefer allocator.free(storage);
        const bytes = try allocator.alloc(u8, rows * cols);
        for (slots, 0..) |*r, i| r.* = .{
            .cells = storage[i * cols ..][0..cols],
            .ascii = bytes[i * cols ..].ptr,
            .encoding = .both,
            .extent = 0,
        };
        for (cache, rows..) |*entry, i| entry.* = .{ .row = .{ .cells = storage[i * cols ..][0..cols] } };
        @memset(storage[0 .. rows * cols], .{});
        return .{ .allocator = allocator, .cols = cols, .rows = rows, .slots = slots, .saved = saved, .cache = cache, .storage = storage, .plain_bytes = bytes };
    }

    pub fn deinit(self: *Grid) void {
        for (self.saved) |*line| line.release(self.allocator, self.cols);
        self.allocator.free(self.saved);
        self.freeViewport();
    }

    fn freeViewport(self: *Grid) void {
        for (self.slots) |*r| r.freeMarks(self.allocator);
        self.allocator.free(self.storage);
        self.allocator.free(self.plain_bytes);
        self.allocator.free(self.cache);
        self.allocator.free(self.slots);
        self.* = undefined;
    }

    // slot() and at() may return deferred rows. Only row() guarantees cells.
    fn slot(self: *const Grid, y: usize) *Row {
        assert(y < self.rows);
        const pos = self.head + y;
        return &self.slots[if (pos < self.rows) pos else pos - self.rows];
    }

    fn at(self: *const Grid, i: usize) *Row {
        if (i >= self.history) return self.slot(i - self.history);
        const number = self.pushed - self.history + i;
        const entry = &self.cache[number % self.cache.len];
        if (entry.number != number) {
            self.saved[number % self.saved.len].load(&entry.row);
            entry.number = number;
        }
        return &entry.row;
    }

    /// Screen-relative. Negative rows are borrowed scrollback views: only
    /// render metadata is writable. A viewport's worth can coexist at once.
    pub fn row(self: *const Grid, y: isize) *Row {
        if (y >= 0) return self.slot(@intCast(y)).expand();
        return self.at(self.history - @abs(y)).expand();
    }

    pub fn writeAscii(self: *Grid, y: usize, x: usize, bytes: []const u8, style: Style) void {
        const r = self.slot(y);
        const end = x + bytes.len;
        assert(end <= self.cols);
        if (x <= r.extent and (r.encoding != .cells or (x == 0 and end >= r.extent and r.plain and r.marks == null)) and style.eql(.{})) {
            const dest = r.ascii.?[x..end];
            if (r.encoding != .cells and end <= r.extent) {
                // Zig's vector comparison is fast when inlined, but expensive
                // in size-optimized builds where the loop stays out of line.
                const same = if (@import("builtin").mode == .small) c.memcmp(dest.ptr, bytes.ptr, bytes.len) == 0 else std.mem.eql(u8, dest, bytes);
                if (same) return;
            }
            @memcpy(dest, bytes);
            r.extent = @max(r.extent, end);
            r.encoding = .ascii;
            r.damage(x, end);
            return;
        }
        r.expand().putAscii(x, bytes, style);
    }

    pub fn wrap(self: *Grid, y: usize) void {
        self.slot(y).wrapped = true;
    }

    // Destination rows are either freshly allocated or recycled by resize.
    fn copyRow(self: *Grid, dest: *Row, src: *Row) !void {
        const width = @min(src.cells.len, self.cols);
        dest.wrapped = src.wrapped;
        dest.plain = src.plain;
        dest.blinking = src.blinking;
        if (src.asciiText()) |text| {
            dest.extent = @min(width, text.len);
            dest.encoding = .ascii;
            @memcpy(dest.ascii.?[0..dest.extent], text[0..dest.extent]);
            return;
        }
        dest.encoding = .cells;
        dest.extent = @min(src.extent, width);
        const count = width - @as(usize, @intFromBool(src.cells[width - 1].width == 2));
        @memcpy(dest.cells[0..count], src.cells[0..count]);
        @memset(dest.cells[count..], .{});
        try dest.copyMarks(self.allocator, 0, src, 0, count);
        if (dest.cells[0].narrowed and self.cols > 1) dest.restoreWide(0);
    }

    /// Capture just the visible cells when output races a drag or URL hints.
    /// The PTY can continue updating its own ring, even past scrollback eviction.
    pub fn snapshot(self: *const Grid, view: usize) !Grid {
        var copy = try init(self.allocator, self.cols, self.rows, 0);
        errdefer copy.deinit();
        for (copy.slots, 0..) |*dest, y| try copy.copyRow(dest, self.at(self.history - view + y));
        return copy;
    }

    // Recycle OSC 8 IDs only after all referring cells, including scrollback,
    // have gone away. Do not decode whole rows or evict the viewport cache.
    pub fn markLinks(self: *const Grid, used: *std.StaticBitSet(2048)) void {
        for (self.slots) |r| {
            if (!r.plain) for (r.cells) |cell| used.set(cell.style.link);
        }
        for (self.saved) |line| {
            if (line.used == line.width) continue;
            var i: usize = 0;
            while (i < line.used) : (i += 1) {
                if (line.words[i] & Saved.change == 0) continue;
                const style: Style = @bitCast(line.words[i + 1 ..][0..3].*);
                used.set(style.link);
                i += 3;
            }
        }
    }

    pub fn blank(self: *Grid, start: usize, end: usize, style: Style) void {
        for (start..end) |i| {
            const r = self.slot(i);
            r.freeMarks(self.allocator);
            const plain = style.eql(.{});
            if (!plain) @memset(r.cells, .{ .style = style });
            r.* = .{ .cells = r.cells, .plain = plain, .ascii = r.ascii, .encoding = if (plain) .ascii else .cells, .extent = if (plain) 0 else self.cols };
        }
    }

    pub fn clearHistory(self: *Grid) void {
        for (self.saved[0..@min(self.pushed, self.saved.len)]) |*line| line.release(self.allocator, self.cols);
        for (self.cache) |*entry| entry.number = null;
        self.pushed = 0;
        self.history = 0;
        self.dirty_all = true;
    }

    fn advance(self: *Grid, count: usize) !void {
        const first = count -| self.saved.len;
        // A successful realloc can move borrowed ASCII bytes before a later
        // reservation fails. Reload those views if the scroll is rolled back.
        errdefer for (self.cache) |*entry| {
            entry.number = null;
        };
        for (first..count) |i|
            try self.saved[(self.pushed + i) % self.saved.len].reserve(self.allocator, self.slot(i));
        for (first..count) |i|
            self.saved[(self.pushed + i) % self.saved.len].store(self.allocator, self.slot(i));
        self.pushed += count;
        self.history = @min(self.pushed, self.saved.len);
        self.head += count;
        if (self.head >= self.rows) self.head -= self.rows;
    }

    /// Scroll [top, bottom) up for positive delta, down for negative delta.
    pub fn scroll(self: *Grid, top: usize, bottom: usize, delta: isize, style: Style) !void {
        assert(top <= bottom and bottom <= self.rows);
        const count = @min(@abs(delta), bottom - top);
        if (count == 0) return;
        if (delta > 0 and top == 0 and bottom == self.rows) {
            try self.advance(count);
        } else {
            // Move row descriptors rather than copying or allocating cells.
            const kept = bottom - top - count;
            for (0..kept) |i| {
                const a = self.history + top + (if (delta > 0) i else kept - i - 1);
                std.mem.swap(Row, self.at(a), self.at(a + count));
            }
        }
        const start = if (delta > 0) bottom - count else top;
        self.blank(start, start + count, style);
        if (top == 0 and bottom == self.rows) {
            self.dirty_all = true;
        } else {
            for (top..bottom) |i| self.slot(i).damage(0, self.cols);
        }
    }

    fn contentRows(self: *const Grid, minimum: usize) usize {
        var end = self.rows;
        while (end > minimum) : (end -= 1) {
            const r = self.at(self.history + end - 1);
            if (r.wrapped or r.used() != 0) break;
        }
        return end;
    }

    // Immutable rows have no trailing padding. They can survive a width change
    // verbatim unless wrapping or a width-dependent marks array needs rebuilding.
    fn fits(self: *const Grid, cols: usize) bool {
        for (self.saved[0..self.history]) |line|
            if (line.wrapped or line.marks != null or line.width > cols) return false;
        for (self.slots) |*r|
            if (r.wrapped or r.marks != null or (cols < self.cols and r.used() > cols)) return false;
        return self.cols != 1;
    }

    /// Return the old screen origin's displacement into history. A clamped
    /// cursor cannot be used to infer this when a resize pushes it offscreen.
    /// All allocations finish before changing the old grid or the cursor.
    pub fn resize(self: *Grid, cols: usize, rows: usize, cursor_x: *usize, cursor_y: *usize, reflow: bool) !isize {
        if (self.cols == cols and self.rows == rows) return 0;
        const reuse = self.rows == rows and cursor_x.* < cols and self.fits(cols);
        // A fitting shrink leaves only empty cells outside the slices. Keep the
        // stride until the next allocation so growing back needs no copies.
        if (reuse and cols <= self.plain_bytes.len / rows) {
            for (self.slots) |*r| {
                r.cells = r.cells.ptr[0..cols];
                if (cols > self.cols) @memset(r.cells[self.cols..], .{});
            }
            for (self.cache) |*entry| {
                entry.number = null;
                entry.row.cells = entry.row.cells.ptr[0..cols];
            }
            self.cols = cols;
            self.dirty_all = true;
            return 0;
        }
        if (reflow and self.cols != cols and !reuse)
            return self.resizeReflow(cols, rows, cursor_x, cursor_y);

        const limit = self.saved.len;
        const keep = if (limit > 0 or reflow) self.contentRows(@max(rows, cursor_y.* + 1)) else @min(self.rows, rows);
        const end = self.history + keep;
        const screen = end -| rows;
        const drop = screen -| limit;
        var next = if (reuse) try initViewport(self.allocator, cols, rows, self.saved) else try init(self.allocator, cols, rows, limit);
        errdefer if (reuse) next.freeViewport() else next.deinit();
        // Height-only changes transfer the retained scrollback without
        // expanding it. Only lines crossing the viewport need conversion.
        const shared = if (reuse or cols == self.cols) @min(screen, self.history) -| drop else 0;
        next.pushed = shared;
        next.history = shared;
        for (drop + shared..end) |i| {
            const dest = next.slot(i -| screen);
            try next.copyRow(dest, self.at(i));
            if (i < screen) {
                const line = &next.saved[next.pushed];
                try line.reserve(self.allocator, dest);
                line.store(self.allocator, dest);
                next.pushed += 1;
                next.history += 1;
            }
        }
        if (reuse) {
            next.pushed = self.pushed;
            self.freeViewport();
            self.* = next;
            return 0;
        }
        for (0..shared) |i| {
            const line = &self.saved[(self.pushed - self.history + drop + i) % limit];
            next.saved[i] = line.*;
            line.* = .{};
        }
        cursor_x.* = @min(cursor_x.*, cols - 1);
        cursor_y.* = @min((self.history + cursor_y.*) -| screen, rows - 1);
        const shift = @as(isize, @intCast(screen)) - @as(isize, @intCast(self.history));
        self.deinit();
        self.* = next;
        return shift;
    }

    fn resizeReflow(self: *Grid, cols: usize, rows: usize, cursor_x: *usize, cursor_y: *usize) !isize {
        var next = try init(self.allocator, cols, rows, self.saved.len);
        errdefer next.deinit();
        var out = Reflow{ .grid = &next };
        const live_rows = self.contentRows(cursor_y.* + 1);
        const end = self.history + live_rows;
        const cursor = self.history + cursor_y.*;
        var mapped_y: usize = undefined;
        var mapped_x: usize = undefined;
        var live_start: usize = 0;
        for (0..end) |i| {
            const src = self.at(i);
            var width = src.used();
            if (src.wrapped and i + 1 < end) {
                // Keep gaps in a logical line, except the unused last column
                // when a wide glyph had to move to the following row.
                const pad = width < self.cols and self.at(i + 1).expand().cells[0].width == 2;
                width = self.cols - @as(usize, @intFromBool(pad));
            }
            if (i == cursor) width = @max(width, cursor_x.* + 1);
            if (i == self.history) live_start = out.line;
            var x: usize = 0;
            while (x < width) {
                const chunk = try out.copy(src, x, width);
                if (i == self.history and x == 0) live_start = out.line;
                if (i == cursor and cursor_x.* >= x and cursor_x.* < x + chunk.read) {
                    mapped_y = out.line;
                    mapped_x = out.col - chunk.written + @min(cursor_x.* - x, chunk.written - 1);
                }
                x += chunk.read;
            }
            if (!src.wrapped and i + 1 < end) try out.newline(false);
        }
        const total = out.line + 1;

        // Keep existing bottom padding when it still fits; don't pull history
        // into a previously empty viewport just because its width changed.
        const padding = @min(self.rows - live_rows, rows -| (total - live_start));
        const screen = (total + padding) -| rows;
        const shift = screen - (total -| rows);
        if (shift > 0) try next.scroll(0, rows, @intCast(shift), .{});
        cursor_x.* = mapped_x;
        cursor_y.* = mapped_y -| screen;
        self.deinit();
        self.* = next;
        return @as(isize, @intCast(screen)) - @as(isize, @intCast(live_start));
    }
};

// Stream logical lines directly into the bounded destination ring. Absolute
// output line numbers keep cursor tracking independent of history eviction.
const Reflow = struct {
    grid: *Grid,
    line: usize = 0,
    col: usize = 0,

    fn current(self: *const Reflow) *Row {
        return self.grid.slot(@min(self.line, self.grid.rows - 1));
    }

    fn newline(self: *Reflow, wrapped: bool) !void {
        self.current().wrapped = wrapped;
        self.col = 0;
        self.line += 1;
        if (self.line >= self.grid.rows) try self.grid.scroll(0, self.grid.rows, 1, .{});
    }

    const Chunk = struct { read: usize, written: usize };

    fn copy(self: *Reflow, row: *Row, x: usize, end: usize) !Chunk {
        const cols = self.grid.cols;
        if (self.col == cols) try self.newline(true);
        if (row.encoding != .cells and end <= row.extent and self.current().encoding != .cells) {
            const dest = self.current();
            const n = @min(cols - self.col, end - x);
            @memcpy(dest.ascii.?[self.col..][0..n], row.ascii.?[x..][0..n]);
            self.col += n;
            dest.extent = self.col;
            dest.encoding = .ascii;
            return .{ .read = n, .written = n };
        }
        const src = row.expand().cells[x..end];
        const wide = src[0].width == 2 or src[0].narrowed;
        if (wide and cols > 1 and self.col + 1 == cols) try self.newline(true);
        const dest = self.current().expand();
        dest.encoding = .cells;
        dest.plain = dest.plain and row.plain;
        dest.blinking = dest.blinking or row.blinking;
        var chunk: Chunk = undefined;
        if (src[0].narrowed) {
            dest.cells[self.col] = src[0];
            dest.restoreWide(self.col);
            chunk = .{ .read = 1, .written = 2 };
        } else if (cols == 1 and wide) {
            dest.cells[0] = src[0];
            dest.cells[0].width = 1;
            dest.cells[0].narrowed = true;
            chunk = .{ .read = 2, .written = 1 };
        } else {
            var count = @min(cols - self.col, src.len);
            if (src[count - 1].width == 2) count -= 1;
            @memcpy(dest.cells[self.col..][0..count], src[0..count]);
            chunk = .{ .read = count, .written = count };
        }
        try dest.copyMarks(self.grid.allocator, self.col, row, x, @min(chunk.read, chunk.written));
        self.col += chunk.written;
        dest.extent = self.col;
        return chunk;
    }
};

const testing = std.testing;

fn putText(r: *Row, text: []const u8) void {
    for (text, 0..) |cp, x| r.put(x, .{ .cp = cp });
}

fn expectText(r: *const Row, text: []const u8) !void {
    try testing.expectEqual(text.len, r.cells.len);
    for (r.cells, text) |cell, cp| {
        try testing.expectEqual(@as(u21, cp), cell.cp);
        try testing.expectEqual(1, cell.width);
    }
}

const colored: Style = .{ .bg = .rgb(0x347810), .underline = 2 };
const wide_cell: Cell = .{ .cp = 0x754c, .width = 2, .style = colored };

test "ASCII overwrite clears marks and both split ends without disturbing neighbors" {
    var g = try Grid.init(testing.allocator, 8, 1, 0);
    defer g.deinit();
    const r = g.row(0);
    r.putAscii(0, "ABCDEFGH", .{});
    r.put(1, wide_cell);
    r.put(5, wide_cell);
    for ([_]usize{ 0, 1, 4, 5, 7 }) |x| try r.appendMark(g.allocator, x, 0x301);
    r.clean();
    r.putAscii(2, "A C!", colored);
    try testing.expectEqual(1, r.dirty_start);
    try testing.expectEqual(7, r.dirty_end);
    try expectText(r, "A A C! H");
    try testing.expect(r.hasMarks(0) and r.hasMarks(7));
    for (1..7) |x| {
        try testing.expect(!r.hasMarks(x));
        try testing.expect(r.cells[x].style.eql(colored));
        try testing.expectEqual(x == 3, r.cells[x].explicit_space);
    }
}

test "marked wide glyphs shift with edits and disappear when split" {
    var g = try Grid.init(testing.allocator, 7, 1, 0);
    defer g.deinit();
    const r = g.row(0);
    r.put(1, wide_cell);
    r.put(4, wide_cell);
    try r.appendMark(g.allocator, 1, 0x301);
    try r.appendMark(g.allocator, 4, 0x302);
    r.insert(0, 2, .{});
    try testing.expectEqual(0x301, r.marksAt(3)[0]);
    try testing.expect(!r.hasMarks(1) and !r.hasMarks(6));
    r.delete(0, 2, .{});
    try testing.expectEqual(0x301, r.marksAt(1)[0]);
    r.delete(2, 1, .{});
    try expectText(r, "       ");
    for (0..g.cols) |x| try testing.expect(!r.hasMarks(x));
    r.put(1, wide_cell);
    try r.appendMark(g.allocator, 1, 0x303);
    r.erase(2, 3, .{});
    try testing.expect(!r.hasMarks(1));
}

test "editing across either half of a wide glyph leaves no detached cells" {
    var cells: [7]Cell = @splat(.{});
    var r: Row = .{ .cells = &cells };
    r.put(0, wide_cell);
    r.put(2, wide_cell);
    r.put(1, wide_cell);
    try testing.expectEqual(1, cells[0].width);
    try testing.expectEqual(1, cells[3].width);
    try testing.expectEqual(0, cells[2].width);
    try testing.expectEqualDeep(colored, cells[2].style);
    r.erase(2, 3, .{});
    try expectText(&r, "       ");

    r.put(1, wide_cell);
    r.put(3, .{ .cp = 'a' });
    r.put(4, wide_cell);
    r.insert(2, 2, colored);
    try expectText(&r, "     a ");
    try testing.expectEqualDeep(colored, cells[1].style);
    r.put(2, wide_cell);
    r.put(4, wide_cell);
    r.delete(3, 2, colored);
    try expectText(&r, "       ");
    r.put(4, wide_cell);
    r.insert(3, 1, .{});
    r.delete(1, 3, .{});
    try testing.expectEqualDeep(wide_cell, cells[2]);
    try testing.expectEqual(0, cells[3].width);
    r.delete(3, 99, .{});
    try expectText(&r, "       ");
}

test "full scroll evicts only oldest history, margins and reverse scroll leave it alone" {
    var g = try Grid.init(testing.allocator, 3, 3, 2);
    defer g.deinit();
    putText(g.row(0), "ABC");
    putText(g.row(1), "DEF");
    putText(g.row(2), "GHI");
    try g.row(0).appendMark(g.allocator, 0, 0x301);
    try g.row(2).appendMark(g.allocator, 1, 0x302);
    g.row(2).wrapped = true;
    g.dirty_all = false;
    try g.scroll(0, 3, 1, .{});
    try testing.expect(g.dirty_all);
    putText(g.row(2), "JKL");
    try g.scroll(0, 3, 2, colored);
    try testing.expect(!g.row(2).hasMarks(0));
    try testing.expectEqual(0x302, g.row(-1).marksAt(1)[0]);
    try testing.expectEqual(2, g.history);
    try expectText(g.row(-2), "DEF");
    try expectText(g.row(-1), "GHI");
    try testing.expect(g.row(-1).wrapped);
    try expectText(g.row(0), "JKL");
    try testing.expectEqualDeep(colored, g.row(2).cells[2].style);
    try testing.expect(!g.row(2).wrapped);
    putText(g.row(1), "MNO");
    putText(g.row(2), "PQR");
    try g.row(2).appendMark(g.allocator, 2, 0x303);
    g.dirty_all = false;
    g.row(0).clean();
    try g.scroll(1, 3, 1, .{});
    try testing.expect(!g.dirty_all and g.row(0).dirty_end == 0 and g.row(1).dirty_end != 0);
    try testing.expectEqual(0x303, g.row(1).marksAt(2)[0]);
    try g.scroll(0, 3, -1, .{});
    try testing.expectEqual(0x303, g.row(2).marksAt(2)[0]);
    try expectText(g.row(-1), "GHI");
    try expectText(g.row(0), "   ");
    try expectText(g.row(1), "JKL");
    try expectText(g.row(2), "PQR");
    g.dirty_all = false;
    g.clearHistory();
    try testing.expect(g.dirty_all);
    try testing.expectEqual(0, g.history);
    try g.scroll(0, 3, 99, .{});
    try expectText(g.row(-2), "JKL");
    try expectText(g.row(-1), "PQR");
    try expectText(g.row(2), "   ");
}

test "fixed-width history movement ignores unused bottom padding, even without reflow" {
    var g = try Grid.init(testing.allocator, 4, 4, 2);
    defer g.deinit();
    putText(g.row(0), "ABCD");
    putText(g.row(1), "EFGH");
    putText(g.row(2), "IJKL");
    var x: usize = 3;
    var y: usize = 2;
    try testing.expectEqual(1, try g.resize(3, 2, &x, &y, false));
    try testing.expectEqual(2, x);
    try testing.expectEqual(1, y);
    try testing.expectEqual(1, g.history);
    try expectText(g.row(-1), "ABC");
    try expectText(g.row(0), "EFG");
    try testing.expectEqual(-1, try g.resize(3, 4, &x, &y, true));
    try testing.expectEqual(0, g.history);
    try testing.expectEqual(2, y);
    try expectText(g.row(0), "ABC");
    try expectText(g.row(2), "IJK");
    try expectText(g.row(3), "   ");
}

test "alternate screen clips at the right and bottom without retaining half a glyph" {
    var g = try Grid.init(testing.allocator, 4, 2, 0);
    defer g.deinit();
    putText(g.row(0), "AB");
    g.row(0).put(2, wide_cell);
    try g.row(0).appendMark(g.allocator, 1, 0x301);
    try g.row(0).appendMark(g.allocator, 2, 0x302);
    putText(g.row(1), "CDEF");
    var x: usize = 3;
    var y: usize = 1;
    try testing.expectEqual(0, try g.resize(3, 1, &x, &y, false));
    try expectText(g.row(0), "AB ");
    try testing.expectEqual(0x301, g.row(0).marksAt(1)[0]);
    try testing.expect(!g.row(0).hasMarks(2));
    try testing.expectEqual(2, x);
    try testing.expectEqual(0, y);
    try g.scroll(0, 1, 1, .{});
    try testing.expectEqual(0, g.history);
    try expectText(g.row(0), "   ");
}

test "reflow spans history and removes only wide-glyph padding, not styled blanks" {
    var g = try Grid.init(testing.allocator, 5, 3, 3);
    defer g.deinit();
    putText(g.row(0), "ABCD");
    g.row(0).wrapped = true;
    g.row(1).put(0, wide_cell);
    try g.row(1).appendMark(g.allocator, 0, 0x301);
    g.row(1).put(2, .{});
    g.row(1).put(3, .{ .cp = 'Z' });
    g.row(1).erase(4, 5, colored);
    putText(g.row(2), "K");
    try g.scroll(0, 3, 1, .{});
    var x: usize = 3;
    var y: usize = 0;
    g.dirty_all = false;
    _ = try g.resize(3, 3, &x, &y, true);
    try testing.expect(g.dirty_all);
    try expectText(g.row(-1), "ABC");
    try testing.expect(g.row(-1).wrapped and g.row(0).wrapped);
    try testing.expectEqualDeep(wide_cell, g.row(0).cells[1]);
    try testing.expectEqual(0x301, g.row(0).marksAt(1)[0]);
    try expectText(g.row(1), " Z ");
    try testing.expectEqualDeep(colored, g.row(1).cells[2].style);
    try testing.expectEqual(1, x);
    try testing.expectEqual(1, y);
    _ = try g.resize(5, 3, &x, &y, true);
    try expectText(g.row(0), "ABCD ");
    try testing.expect(g.row(0).wrapped);
    _ = try g.resize(9, 3, &x, &y, true);
    try testing.expectEqualDeep(wide_cell, g.row(0).cells[4]);
    try testing.expectEqual(0x301, g.row(0).marksAt(4)[0]);
    try testing.expectEqualDeep(colored, g.row(0).cells[8].style);
    try testing.expect(!g.row(0).wrapped);
    try expectText(g.row(1), "K        ");
    try testing.expectEqual(7, x);
    try testing.expectEqual(0, y);
}

test "printed trailing spaces survive reflow and old history eviction" {
    var g = try Grid.init(testing.allocator, 6, 2, 1);
    defer g.deinit();
    g.row(0).putAscii(0, "abcd  ", .{});
    try g.row(0).appendMark(g.allocator, 0, 0x301);
    try g.row(0).appendMark(g.allocator, 3, 0x302);
    try g.row(0).appendMark(g.allocator, 5, 0x303);
    putText(g.row(1), "Z");
    var x: usize = 0;
    var y: usize = 1;
    _ = try g.resize(2, 2, &x, &y, true);
    try expectText(g.row(-1), "cd");
    try expectText(g.row(0), "  ");
    try expectText(g.row(1), "Z ");
    try testing.expect(!g.row(1).hasMarks(0));
    try testing.expectEqual(0x302, g.row(-1).marksAt(1)[0]);
    _ = try g.resize(4, 2, &x, &y, true);
    try expectText(g.row(0), "cd  ");
    try testing.expectEqual(0x302, g.row(0).marksAt(1)[0]);
    try testing.expectEqual(0x303, g.row(0).marksAt(3)[0]);
    try testing.expectEqual(1, y);
}

test "a one-column reflow preserves the wide glyph for a later resize" {
    var g = try Grid.init(testing.allocator, 3, 2, 2);
    defer g.deinit();
    g.row(0).put(0, wide_cell);
    g.row(0).put(2, .{ .cp = 'z' });
    const marks = [3]u21{ 0x301, 0x1d185, 0xe0100 };
    g.row(0).clean();
    for (marks) |cp| try g.row(0).appendMark(g.allocator, 0, cp);
    try testing.expectEqual(2, g.row(0).dirty_end);
    var x: usize = 2;
    var y: usize = 0;
    _ = try g.resize(1, 2, &x, &y, true);
    try testing.expectEqual(wide_cell.cp, g.row(0).cells[0].cp);
    try testing.expectEqual(1, g.row(0).cells[0].width);
    try testing.expectEqual(marks, g.row(0).marksAt(0));
    try testing.expectEqual(1, y);
    _ = try g.resize(3, 2, &x, &y, true);
    try testing.expectEqualDeep(wide_cell, g.row(0).cells[0]);
    try testing.expectEqual(marks, g.row(0).marksAt(0));
    try testing.expect(!g.row(0).hasMarks(1));
    try testing.expectEqual(0, g.row(0).cells[1].width);
    try testing.expectEqual(2, x);
    try testing.expectEqual(0, y);
}

fn failingGrowth(allocator: Allocator) !void {
    var g = try Grid.init(allocator, 4, 2, 3);
    defer g.deinit();
    putText(g.row(0), "ABCD");
    putText(g.row(1), "EFGH");
    g.row(0).clean();
    g.row(0).appendMark(allocator, 2, 0x301) catch |err| {
        try testing.expect(!g.row(0).hasMarks(2) and g.row(0).dirty_end == 0);
        return err;
    };
    g.scroll(0, 2, 2, .{}) catch |err| {
        try testing.expectEqual(0, g.history);
        try expectText(g.row(0), "ABCD");
        return err;
    };
    var x: usize = 3;
    var y: usize = 0;
    _ = g.resize(2, 2, &x, &y, true) catch |err| {
        try testing.expectEqual(3, x);
        try testing.expectEqual(0, y);
        try expectText(g.row(-2), "ABCD");
        try expectText(g.row(-1), "EFGH");
        try testing.expectEqual(0x301, g.row(-2).marksAt(2)[0]);
        return err;
    };
    _ = g.resize(3, 2, &x, &y, false) catch |err| {
        try testing.expectEqual(0x301, g.row(-3).marksAt(0)[0]);
        return err;
    };
}

test "scrolling without reading a row preserves gaps, marks, wrapping and later reflow" {
    var g = try Grid.init(testing.allocator, 6, 2, 5);
    defer g.deinit();
    try g.scroll(0, 2, 2, .{});
    g.writeAscii(0, 0, "abcd  ", .{});
    g.wrap(0);
    g.writeAscii(1, 0, "EF", .{});
    try g.scroll(0, 2, 1, .{});
    try g.row(0).appendMark(g.allocator, 1, 0x301);
    g.writeAscii(0, 0, "G", .{});
    g.writeAscii(1, 3, "!", colored);
    try g.scroll(0, 2, 1, .{});
    try expectText(g.row(0), "   !  ");
    try testing.expect(g.row(0).cells[3].style.eql(colored));
    var x: usize = 0;
    var y: usize = 0;
    _ = try g.resize(9, 3, &x, &y, true);
    try expectText(g.row(0), "abcd  GF ");
    try testing.expectEqual(0x301, g.row(0).marksAt(7)[0]);
    try expectText(g.row(1), "   !     ");
}

test "streamed scrollback handles split ASCII, carriage return, spaces, edits and UTF-8" {
    var g = try Grid.init(testing.allocator, 9, 1, 3);
    defer g.deinit();
    try g.scroll(0, 1, 1, .{});
    g.writeAscii(0, 0, "test", .{});
    g.writeAscii(0, 4, "  1 ", .{});
    g.writeAscii(0, 0, "x", .{});
    try g.scroll(0, 1, 1, .{});
    g.writeAscii(0, 0, "1234567", .{});
    g.row(0).delete(2, 3, .{});
    try g.scroll(0, 1, 1, .{});
    g.writeAscii(0, 0, "AB", .{});
    g.row(0).put(2, wide_cell);
    try g.scroll(0, 1, 1, .{});
    try expectText(g.row(-3), "xest  1  ");
    try testing.expect(g.row(-3).cells[7].explicit_space and !g.row(-3).cells[8].explicit_space);
    try expectText(g.row(-2), "1267     ");
    try testing.expectEqualDeep(wide_cell, g.row(-1).cells[2]);
    var x: usize = 0;
    var y: usize = 0;
    _ = try g.resize(9, 4, &x, &y, false);
    try expectText(g.row(0), "xest  1  ");
    try expectText(g.row(1), "1267     ");
}

test "rich history survives cache rotation, style resets, height changes and slot reuse" {
    var g = try Grid.init(testing.allocator, 6, 1, 4);
    defer g.deinit();
    const style: Style = .{ .fg = .indexed(11), .bg = .rgb(0x123456), .underline_color = .rgb(1), .underline = 3, .blink = true, .strike = true };
    for ("abcdef") |ch| {
        const line = g.row(0);
        line.put(0, .{ .cp = ch });
        line.put(1, wide_cell);
        line.putAscii(3, " X", style);
        try line.appendMark(g.allocator, 1, 0x301);
        try g.scroll(0, 1, 1, .{});
    }
    for ("cdef", 0..) |ch, i| {
        const line = g.row(@as(isize, @intCast(i)) - 4);
        try testing.expectEqual(ch, line.cells[0].cp);
        try testing.expectEqualDeep(wide_cell, line.cells[1]);
        try testing.expectEqual(0x301, line.marksAt(1)[0]);
        try testing.expect(line.cells[3].explicit_space and line.cells[4].style.eql(style));
        try testing.expect(line.cells[5].style.eql(.{}));
    }
    var x: usize = 0;
    var y: usize = 0;
    _ = try g.resize(6, 3, &x, &y, true);
    try testing.expectEqual('d', g.row(-1).cells[0].cp);
    try testing.expectEqual('e', g.row(0).cells[0].cp);
    try testing.expectEqual(0x301, g.row(1).marksAt(1)[0]);
    g.clearHistory();
    try g.scroll(0, 3, 1, .{});
    try testing.expectEqual('e', g.row(-1).cells[0].cp);
}

test "fitting resizes preserve ring order, clipped tails, cached styles and links" {
    var g = try Grid.init(testing.allocator, 10, 2, 3);
    defer g.deinit();
    for ("ABCDE") |ch| {
        g.row(0).put(0, .{ .cp = ch, .style = .{ .link = 42 } });
        try g.scroll(0, 2, 1, .{});
    }
    try expectText(g.row(-3), "C         ");
    g.writeAscii(0, 0, "live ", .{});
    const storage = g.storage.ptr;
    var x: usize = 1;
    var y: usize = 0;
    for ([_]usize{ 6, 10, 5, 9, 17 }) |width| {
        _ = try g.resize(width, 2, &x, &y, true);
        if (width <= 10) try testing.expect(g.storage.ptr == storage);
        for ("CDE", 0..) |ch, i| {
            const row = g.row(@as(isize, @intCast(i)) - 3);
            try testing.expect(row.cells[0].cp == ch and row.cells[0].style.link == 42);
            try testing.expect(row.cells.len == width and row.cells[width - 1].empty());
        }
        try testing.expect(g.row(0).cells[4].explicit_space);
    }
    var links: std.StaticBitSet(2048) = .empty;
    g.markLinks(&links);
    try testing.expect(links.isSet(42));
    try g.scroll(0, 2, 2, .{});
    try expectText(g.row(-2), "live             ");
}

fn failingHistoryReuse(allocator: Allocator) !void {
    var g = try Grid.init(allocator, 32, 2, 2);
    defer g.deinit();
    g.writeAscii(0, 0, "a", .{});
    g.writeAscii(1, 0, "b", .{});
    try g.scroll(0, 2, 2, .{});
    _ = g.row(-2);
    _ = g.row(-1);
    for (0..2) |y| g.writeAscii(y, 0, "needs a bigger allocation", .{});
    g.scroll(0, 2, 2, .{}) catch |err| {
        try testing.expectEqualStrings("a", g.row(-2).asciiText().?);
        try testing.expectEqualStrings("b", g.row(-1).asciiText().?);
        return err;
    };
}

test "failed growth does not destroy the live screen or its history" {
    try testing.checkAllAllocationFailures(testing.allocator, failingGrowth, .{});
    try testing.checkAllAllocationFailures(testing.allocator, failingHistoryReuse, .{});
}
