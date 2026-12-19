//! Kitty graphics store, one per terminal screen. The only data retained
//! between APCs of a transfer is the first command and decoded payload.
const std = @import("std");
const c = @import("c");
const grid = @import("grid.zig");
const colors = @import("colors.zig");
const pixels = @import("pixels.zig");
const Command = @import("command.zig");
const Animation = @import("animation.zig");
const placeholder = @import("placeholder.zig");
const Placement = @import("placement.zig");
const Graphics = @This();
const Allocator = std.mem.Allocator;
pub const CellSize = Placement.CellSize;
pub const Point = Placement.Point;
pub const Context = struct {
    cursor: Point,
    size: CellSize,
    grid: *const grid.Grid,
    palette: *const colors.Palette,
};
pub const Motion = struct { cols: u32, rows: u32 };
const Image = struct {
    number: u32,
    sequence: u64,
    animation: Animation,
    refs: usize = 0,
    transient: bool,
};
const Span = struct { x: usize, y: usize, column: u32, row: u32, count: usize, next: ?usize };
const max_images = 4096;
const max_placements = 8192;
const quota = 320 * 1024 * 1024;
const anonymous = 1 << 32;

alloc: Allocator,
images: std.AutoHashMapUnmanaged(u64, Image) = .empty,
placements: std.ArrayList(Placement) = .empty,
spans: std.ArrayList(Span) = .empty,
virtuals: std.AutoHashMapUnmanaged(u64, usize) = .empty,
pending: ?Command = null,
transfer: std.ArrayList(u8) = .empty,
used: usize = 0,
sequence: u64 = 0,
next_id: u32 = 0,

pub fn deinit(self: *Graphics) void {
    var iter = self.images.valueIterator();
    while (iter.next()) |image| image.animation.deinit(self.alloc);
    self.images.deinit(self.alloc);
    self.placements.deinit(self.alloc);
    self.spans.deinit(self.alloc);
    self.virtuals.deinit(self.alloc);
    self.transfer.deinit(self.alloc);
}

pub fn reset(self: *Graphics) void {
    self.deinit();
    self.* = .{ .alloc = self.alloc };
}

pub fn cancel(self: *Graphics) void {
    self.pending = null;
    if (self.transfer.capacity > 65536) self.transfer.clearAndFree(self.alloc) else self.transfer.clearRetainingCapacity();
}

fn sequenceId(self: *Graphics) u64 {
    self.sequence += 1;
    return self.sequence;
}

fn assignId(self: *Graphics) u32 {
    while (true) {
        self.next_id +%= 1;
        if (self.next_id != 0 and !self.images.contains(self.next_id)) return self.next_id;
    }
}

fn newest(self: *const Graphics, number: u32) u32 {
    var it = self.images.iterator();
    var found: u32 = 0;
    var seq: u64 = 0;
    while (it.next()) |entry| {
        if (entry.value_ptr.number == number and entry.value_ptr.sequence > seq) {
            found = @intCast(entry.key_ptr.*);
            seq = entry.value_ptr.sequence;
        }
    }
    return found;
}

fn removeData(self: *Graphics, key: u64) void {
    var entry = self.images.fetchRemove(key) orelse return;
    std.debug.assert(entry.value.refs == 0);
    self.used -= entry.value.animation.bytes();
    entry.value.animation.deinit(self.alloc);
}

fn byUid(self: *const Graphics, uid: u64) ?*Placement {
    for (self.placements.items) |*p| if (p.uid == uid) return p;
    return null;
}

fn lookup(self: *const Graphics, image: u64, id: u32) ?usize {
    for (self.placements.items, 0..) |*p, index| {
        if (p.image == image and (id == 0 or id == p.id)) return index;
    }
    return null;
}

fn position(self: *const Graphics, p: *const Placement) ?Point {
    var pos = p.position orelse return null;
    var ancestor = p.parent;
    while (ancestor) |uid| {
        const parent = self.byUid(uid) orelse return null;
        const anchor = parent.position orelse return null;
        pos.x += anchor.x;
        pos.y += anchor.y;
        ancestor = parent.parent;
    }
    return pos;
}

// Cascading removals are resolved before compacting the sorted placement
// array. Stable uids let a parent move without detaching its descendants.
fn sweep(self: *Graphics, free_data: bool) void {
    var kept: usize = 0;
    for (self.placements.items) |*p| {
        var parent = p.parent;
        while (parent) |uid| {
            const ancestor = self.byUid(uid) orelse break;
            if (ancestor.removed) {
                p.removed = true;
                break;
            }
            parent = ancestor.parent;
        }
    }
    for (self.placements.items) |p| {
        if (!p.removed) {
            self.placements.items[kept] = p;
            kept += 1;
            continue;
        }
        const image = self.images.getPtr(p.image).?;
        image.refs -= 1;
        if (image.refs == 0 and (p.image >= anonymous or free_data or p.parent != null)) self.removeData(p.image);
    }
    self.placements.items.len = kept;
}

fn removeImage(self: *Graphics, key: u64) void {
    const image = self.images.getPtr(key) orelse return;
    if (image.refs != 0) {
        for (self.placements.items) |*p| {
            if (p.image == key) p.removed = true;
        }
        self.sweep(true);
    } else self.removeData(key);
}

fn reserve(self: *Graphics, bytes: usize) !void {
    if (bytes > quota) return error.NoSpace;
    while (self.images.count() >= max_images or self.used > quota - bytes) {
        var oldest: u64 = 0;
        var priority: u8 = 255;
        var seq: u64 = std.math.maxInt(u64);
        var iter = self.images.iterator();
        while (iter.next()) |entry| {
            const im = entry.value_ptr;
            const rank = @as(u8, @intFromBool(im.refs != 0)) * 2 + @as(u8, @intFromBool(!im.transient));
            if (rank < priority or (rank == priority and im.sequence < seq)) {
                oldest = entry.key_ptr.*;
                priority = rank;
                seq = im.sequence;
            }
        }
        self.removeImage(oldest);
    }
}

fn place(self: *Graphics, key: u64, cmd: Command, ctx: Context) !?Motion {
    const im = self.images.getPtr(key) orelse return error.NoImage;
    const old = if (cmd.p != 0 and key < anonymous) self.lookup(key, cmd.p) else null;
    const uid = if (old) |index| self.placements.items[index].uid else self.sequenceId();
    var p = try Placement.init(uid, key, cmd, im.animation.raster(), ctx.cursor, ctx.size);
    if (cmd.P != 0) {
        var parent = &self.placements.items[self.lookup(cmd.P, cmd.Q) orelse return error.NoParent];
        p.parent = parent.uid;
        var depth: usize = 0;
        while (true) {
            if (parent.uid == uid) return error.Cycle;
            depth += 1;
            if (depth > 32) return error.TooDeep;
            parent = self.byUid(parent.parent orelse break) orelse return error.NoParent;
        }
    }
    if (old) |index| {
        _ = self.placements.orderedRemove(index);
    } else {
        if (self.placements.items.len >= max_placements) return error.NoSpace;
        try self.placements.ensureUnusedCapacity(self.alloc, 1);
        im.refs += 1;
    }
    var idx = self.placements.items.len;
    while (idx > 0 and Placement.lessThan({}, p, self.placements.items[idx - 1])) idx -= 1;
    self.placements.insertAssumeCapacity(idx, p);
    if (cmd.C != 0 or p.parent != null or p.virtual) return null;
    const g = p.geometry(ctx.size);
    return .{ .cols = g.cols, .rows = g.rows };
}

fn transmit(self: *Graphics, cmd: *Command, payload: []const u8, ctx: Context) !?Motion {
    if (cmd.o != 0 and cmd.o != 'z') return error.Unsupported;
    if (cmd.m != 0 and (payload.len % 4 != 0 or cmd.t != 'd')) return error.Malformed;
    const decoder = if (payload.len % 4 == 0) &std.base64.standard.Decoder else &std.base64.standard_no_pad.Decoder;
    const len = decoder.calcSizeForSlice(payload) catch return error.Malformed;
    if (self.transfer.items.len + len > pixels.max_bytes) return error.TooLarge;
    const data = try self.transfer.addManyAsSlice(self.alloc, len);
    decoder.decode(data, payload) catch return error.Malformed;
    if (cmd.m != 0) {
        self.pending = cmd.*;
        return null;
    }
    var palette: [256]u32 = undefined;
    if (cmd.f == 8 or cmd.f == 16) palette = ctx.palette.imageColors();
    var raster = try pixels.decode(self.alloc, cmd.source(), self.transfer.items, &palette);
    var owned = true;
    defer if (owned) raster.deinit(self.alloc);
    if (cmd.a == 'q') return null;
    if (cmd.a == 'f') {
        if (cmd.I != 0) cmd.i = self.newest(cmd.I);
        const im = self.images.getPtr(cmd.i) orelse return error.NoImage;
        if (cmd.r > im.animation.frames.items.len) cmd.r = 0;
        const extra = if (cmd.r == 0) im.animation.raster().bytes() else 0;
        if (extra > quota - self.used) return error.NoSpace;
        try im.animation.add(self.alloc, cmd.*, &raster);
        if (cmd.r == 0) cmd.r = @intCast(im.animation.frames.items.len);
        self.used += extra;
        return null;
    }
    if (cmd.I != 0) cmd.i = self.assignId();
    if (cmd.a == 't' and cmd.i == 0) return null;
    const seq = self.sequenceId();
    const key: u64 = if (cmd.i == 0) anonymous + seq else cmd.i;
    const cost = raster.bytes();
    var im: Image = .{ .number = cmd.I, .sequence = seq, .animation = .{}, .transient = cmd.N & 1 != 0 };
    try im.animation.frames.append(self.alloc, .{ .raster = raster, .delay = 0 });
    owned = false;
    {
        errdefer im.animation.deinit(self.alloc);
        self.removeImage(key);
        try self.reserve(cost);
        try self.images.put(self.alloc, key, im);
        self.used += cost;
    }
    if (cmd.a == 'T') {
        errdefer self.removeImage(key);
        return try self.place(key, cmd.*, ctx);
    }
    return null;
}

pub fn execute(self: *Graphics, apc: []const u8, ctx: Context, output: *std.ArrayList(u8)) !?Motion {
    const split = std.mem.findScalar(u8, apc, ';') orelse apc.len;
    const control = apc[0..split];
    const payload = if (split == apc.len) "" else apc[split + 1 ..];
    var cmd: Command = .{};
    cmd.parse(control) catch |err| {
        if (self.pending) |original| cmd = original;
        self.cancel();
        try cmd.reply(self.alloc, output, err);
        return null;
    };
    if (cmd.e != 0) {
        try cmd.reply(self.alloc, output, null);
        return null;
    }
    if (self.pending) |original| {
        if (Command.isContinuation(control, original.a == 'f')) {
            const more = cmd.m;
            const quiet = cmd.q;
            cmd = original;
            cmd.m = more;
            if (quiet != 0) cmd.q = quiet;
            self.pending = null;
        } else self.cancel();
    }
    defer if (self.pending == null) self.cancel();
    const motion = self.dispatch(&cmd, payload, ctx) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try cmd.reply(self.alloc, output, err);
        return null;
    };
    if (self.pending == null and cmd.a != 'd' and cmd.a != 'a') try cmd.reply(self.alloc, output, null);
    return motion;
}

fn dispatch(self: *Graphics, cmd: *Command, payload: []const u8, ctx: Context) !?Motion {
    switch (cmd.a) {
        'T', 't', 'q', 'f' => return self.transmit(cmd, payload, ctx),
        'p', 'd', 'a', 'c' => {},
        else => return error.Malformed,
    }
    if (cmd.I != 0) cmd.i = self.newest(cmd.I);
    if (cmd.a == 'p') return self.place(cmd.i, cmd.*, ctx);
    if (cmd.a == 'd' and std.ascii.toLower(cmd.d) != 'f') {
        self.delete(cmd.*, ctx);
        return null;
    }
    const im = self.images.getPtr(cmd.i) orelse return error.NoImage;
    switch (cmd.a) {
        'a' => try im.animation.control(cmd.*),
        'c' => try im.animation.compose(cmd.*),
        'd' => {
            if (im.animation.frames.items.len == 1) {
                if (cmd.r > 1) return error.NoImage;
                if (cmd.d == 'F') self.removeImage(cmd.i);
            } else {
                try im.animation.remove(self.alloc, @max(1, cmd.r));
                self.used -= im.animation.raster().bytes();
            }
        },
        else => unreachable,
    }
    return null;
}

fn delete(self: *Graphics, cmd: Command, ctx: Context) void {
    const kind = std.ascii.toLower(cmd.d);
    const free = kind != cmd.d;
    const rows: i64 = @intCast(ctx.grid.rows);
    const x = @as(i64, cmd.x) - 1;
    const y = @as(i64, cmd.y) - 1;
    const targeted = kind == 'i' or kind == 'n' or kind == 'r';
    for (self.placements.items) |*p| {
        if (targeted) {
            p.removed = if (kind == 'r') p.image >= cmd.x and p.image <= cmd.y else p.image == cmd.i and (cmd.p == 0 or cmd.p == p.id);
            continue;
        }
        if (p.virtual) continue;
        const pos = self.position(p) orelse continue;
        const g = p.geometry(ctx.size);
        const left = pos.x;
        const right = pos.x + g.cols;
        const top = pos.y + p.clip_top;
        const bottom = pos.y + g.rows - p.clip_bottom;
        const at_x = left <= x and x < right;
        const at_y = top <= y and y < bottom;
        p.removed = switch (kind) {
            'a' => top < rows and bottom > 0,
            'c' => left <= ctx.cursor.x and ctx.cursor.x < right and top <= ctx.cursor.y and ctx.cursor.y < bottom,
            'p', 'q' => at_x and at_y and (kind != 'q' or p.z == cmd.z),
            'x' => at_x,
            'y' => at_y,
            'z' => p.z == cmd.z,
            else => false,
        };
    }
    self.sweep(free);
    if (free and targeted and cmd.p == 0) {
        var it = self.images.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const match = if (kind == 'r') key >= cmd.x and key <= cmd.y else key == cmd.i;
            if (match and entry.value_ptr.refs == 0) self.removeData(key);
        }
    }
}

pub fn clearVisible(self: *Graphics, ctx: Context) void {
    self.delete(.{ .a = 'd', .d = 'a' }, ctx);
}

/// Only fully enclosed graphics participate in a margin scroll. Clipping is
/// recorded in source-relative cell rows, so a reverse scroll cannot reveal
/// pixels which were previously scrolled out of the region.
pub fn scroll(self: *Graphics, top: i64, bottom: i64, delta: i64, full: bool, history: usize, size: CellSize) void {
    const first = if (full) -@as(i64, @intCast(history)) else top;
    var removed = false;
    for (self.placements.items) |*p| {
        if (p.virtual or p.parent != null) continue;
        const y = &p.position.?.y;
        const height = p.geometry(size).rows;
        if (!full and (y.* + p.clip_top < top or y.* + height - p.clip_bottom > bottom)) continue;
        y.* -= delta;
        if (y.* + height <= first or y.* >= bottom) {
            p.removed = true;
            removed = true;
        } else {
            p.clip_top = @intCast(@max(p.clip_top, first - y.*));
            if (!full) p.clip_bottom = @intCast(@max(p.clip_bottom, y.* + height - bottom));
            if (p.clip_top + p.clip_bottom >= height) {
                p.removed = true;
                removed = true;
            }
        }
    }
    if (removed) self.sweep(false);
}

pub fn recolor(self: *Graphics, palette: *const [256]u32) void {
    var it = self.images.valueIterator();
    while (it.next()) |image| image.animation.raster().recolor(palette);
}

pub fn tick(self: *Graphics, now: i64, dirty: *bool) ?u32 {
    var result: ?u32 = null;
    var it = self.images.valueIterator();
    while (it.next()) |image| {
        if (image.refs == 0) continue;
        const previous = image.animation.current;
        if (image.animation.tick(now)) |ms| result = @min(result orelse ms, ms);
        if (previous != image.animation.current) dirty.* = true;
    }
    return result;
}

/// Build clipped runs of adjacent Unicode placeholders once per frame.
/// A virtual placement is a template: the grid, not an APC, owns each run.
pub fn prepare(self: *Graphics, screen: *const grid.Grid, view: usize) !void {
    self.spans.clearRetainingCapacity();
    // Walk backwards so a wildcard placement id selects the first matching
    // template in paint order. Anonymous image ids cannot appear in a cell.
    self.virtuals.clearRetainingCapacity();
    var i = self.placements.items.len;
    while (i > 0) {
        i -= 1;
        const p = &self.placements.items[i];
        if (!p.virtual) continue;
        p.position = null;
        p.first_span = null;
        if (p.image >= anonymous) continue;
        try self.virtuals.put(self.alloc, p.image << 32, i);
        if (p.id != 0) try self.virtuals.put(self.alloc, p.image << 32 | p.id, i);
    }
    if (self.virtuals.count() == 0) return;
    for (0..screen.rows) |y| {
        const live = @as(isize, @intCast(y)) - @as(isize, @intCast(view));
        var previous: ?placeholder.Tile = null;
        const row = screen.row(live);
        if (row.asciiText() != null) continue;
        for (row.cells, 0..) |*cell, x| {
            if (cell.cp != placeholder.character) {
                previous = null;
                continue;
            }
            const tile = placeholder.Tile.decode(cell, row.marksAt(x), previous);
            previous = tile;
            const key = @as(u64, tile.id) << 32 | tile.placement;
            const p = &self.placements.items[self.virtuals.get(key) orelse continue];
            const col: i64 = @intCast(x);
            if (p.position) |*pos| {
                pos.x = @min(pos.x, col);
                pos.y = @min(pos.y, live);
            } else p.position = .{ .x = col, .y = live };
            if (p.first_span) |index| {
                const span = &self.spans.items[index];
                if (span.y == y and span.x + span.count == x and span.row == tile.row and span.column + span.count == tile.column) {
                    span.count += 1;
                    continue;
                }
            }
            try self.spans.append(self.alloc, .{ .x = x, .y = y, .column = tile.column, .row = tile.row, .count = 1, .next = p.first_span });
            p.first_span = self.spans.items.len - 1;
        }
    }
}

pub fn paint(self: *const Graphics, cr: *c.cairo_t, layer: Placement.Layer, screen: *const grid.Grid, view: usize, size: CellSize) void {
    for (self.placements.items) |*p| {
        if (p.layer() != layer) continue;
        const g = p.geometry(size);
        const raster = self.images.getPtr(p.image).?.animation.raster();
        if (p.virtual) {
            var head = p.first_span;
            while (head) |index| {
                const span = self.spans.items[index];
                head = span.next;
                if (span.row >= g.rows or span.column >= g.cols) continue;
                c.cairo_save(cr);
                defer c.cairo_restore(cr);
                c.cairo_set_antialias(cr, c.CAIRO_ANTIALIAS_NONE);
                c.cairo_rectangle(cr, @floatFromInt(span.x * size.width), @floatFromInt(span.y * size.height), @floatFromInt(span.count * size.width), @floatFromInt(size.height));
                c.cairo_clip(cr);
                p.draw(cr, raster, .{ .x = @as(i64, @intCast(span.x)) - span.column, .y = @as(i64, @intCast(span.y)) - span.row }, size, g);
            }
        } else {
            var pos = self.position(p) orelse continue;
            pos.y += @intCast(view);
            if (pos.x >= screen.cols or pos.y >= screen.rows or pos.x + g.cols <= 0 or pos.y + g.rows <= 0) continue;
            p.draw(cr, raster, pos, size, g);
        }
    }
}
