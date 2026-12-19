const std = @import("std");
const c = @import("c");
const Command = @import("command.zig");
const Raster = @import("pixels.zig").Raster;
const Placement = @This();

pub const Point = struct { x: i64, y: i64 };
pub const CellSize = struct { width: u32, height: u32 };
pub const Geometry = struct { cols: u32, rows: u32, x: f64, y: f64, width: f64, height: f64 };
pub const Layer = enum { below_background, below_text, above_text };
const Rect = struct { x: u32, y: u32, width: u32, height: u32 };

uid: u64,
image: u64,
id: u32,
parent: ?u64 = null,
virtual: bool,
// For a relative placement this is an offset; for a virtual placement it
// is the top-left visible placeholder, recomputed from the character grid.
position: ?Point,
source: Rect,
cols: u32,
rows: u32,
offset_x: u32,
offset_y: u32,
z: i32,
clip_top: u32 = 0,
clip_bottom: u32 = 0,
removed: bool = false,
first_span: ?usize = null,

pub fn init(uid: u64, image: u64, cmd: Command, raster: *const Raster, cursor: Point, cell: CellSize) !Placement {
    if (cmd.U > 1 or cmd.C > 1 or cmd.X >= cell.width or cmd.Y >= cell.height or cmd.x >= raster.width or cmd.y >= raster.height or
        (cmd.U == 1 and cmd.P != 0) or (cmd.Q != 0 and cmd.P == 0) or cmd.c > 65535 or cmd.r > 65535) return error.Malformed;
    const w = raster.width - cmd.x;
    const h = raster.height - cmd.y;
    const p: Placement = .{
        .uid = uid,
        .image = image,
        .id = if (image <= std.math.maxInt(u32)) cmd.p else 0,
        .virtual = cmd.U == 1,
        .position = if (cmd.U == 1) null else if (cmd.P != 0) .{ .x = cmd.H, .y = cmd.V } else cursor,
        .source = .{ .x = cmd.x, .y = cmd.y, .width = if (cmd.w == 0) w else @min(w, cmd.w), .height = if (cmd.h == 0) h else @min(h, cmd.h) },
        .cols = cmd.c,
        .rows = cmd.r,
        .offset_x = cmd.X,
        .offset_y = cmd.Y,
        .z = cmd.z,
    };
    const g = p.geometry(cell);
    if (g.cols > 65535 or g.rows > 65535) return error.TooLarge;
    return p;
}

pub fn layer(self: *const Placement) Layer {
    if (self.z < -1073741824) return .below_background;
    return if (self.z < 0) .below_text else .above_text;
}

pub fn lessThan(_: void, lhs: Placement, rhs: Placement) bool {
    if (lhs.z != rhs.z) return lhs.z < rhs.z;
    const a: u32 = @truncate(lhs.image);
    const b: u32 = @truncate(rhs.image);
    if (a != b) return a < b;
    return lhs.uid < rhs.uid;
}

fn float(n: anytype) f64 {
    return @floatFromInt(n);
}

fn extent(pixels: f64, cell: u32) u32 {
    return @intFromFloat(@min(65536, @ceil(pixels / float(cell))));
}

/// An explicit cell rectangle is the destination for a normal placement.
/// Letterboxing each crop separately exposes the background between tiles
/// when an image's pixel dimensions aren't multiples of the cell size.
pub fn geometry(self: *const Placement, cell: CellSize) Geometry {
    const x = float(@min(self.offset_x, cell.width - 1));
    const y = float(@min(self.offset_y, cell.height - 1));
    const w = float(self.source.width);
    const h = float(self.source.height);
    const box_w = float(self.cols) * float(cell.width) - x;
    const box_h = float(self.rows) * float(cell.height) - y;
    if (self.cols != 0 and self.rows != 0 and !self.virtual) {
        return .{ .cols = self.cols, .rows = self.rows, .x = x, .y = y, .width = box_w, .height = box_h };
    }
    // Unicode placeholder grids and one-dimensional requests retain the
    // source aspect ratio. An implicit rectangle uses the native pixel size.
    const scale = if (self.cols != 0 and self.rows != 0) @min(box_w / w, box_h / h) else if (self.cols != 0) box_w / w else if (self.rows != 0) box_h / h else 1;
    const width = w * scale;
    const height = h * scale;
    return .{
        .cols = if (self.cols != 0) self.cols else extent(width + x, cell.width),
        .rows = if (self.rows != 0) self.rows else extent(height + y, cell.height),
        .x = x + @max(0, (box_w - width) / 2),
        .y = y + @max(0, (box_h - height) / 2),
        .width = width,
        .height = height,
    };
}

pub fn draw(self: *const Placement, cr: *c.cairo_t, image: *const Raster, point: Point, cell: CellSize, g: Geometry) void {
    const y = float(point.y) * float(cell.height);
    const x = float(point.x) * float(cell.width);
    const src = self.source;
    const first = @as(usize, src.y) * image.width + src.x;
    const surface = c.cairo_image_surface_create_for_data(@ptrCast(image.pixels[first..].ptr), c.CAIRO_FORMAT_ARGB32, @intCast(src.width), @intCast(src.height), @intCast(image.width * 4));
    defer c.cairo_surface_destroy(surface);
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_set_antialias(cr, c.CAIRO_ANTIALIAS_NONE);
    if (self.clip_top != 0 or self.clip_bottom != 0) {
        const rows = g.rows -| self.clip_top -| self.clip_bottom;
        c.cairo_rectangle(cr, x, y + float(self.clip_top) * float(cell.height), float(g.cols) * float(cell.width), float(rows) * float(cell.height));
        c.cairo_clip(cr);
    }
    c.cairo_translate(cr, x + g.x, y + g.y);
    c.cairo_scale(cr, g.width / float(src.width), g.height / float(src.height));
    c.cairo_rectangle(cr, 0, 0, float(src.width), float(src.height));
    c.cairo_set_source_surface(cr, surface, 0, 0);
    c.cairo_pattern_set_extend(c.cairo_get_source(cr), c.CAIRO_EXTEND_PAD);
    c.cairo_fill(cr);
}

test "explicit placements fill cells, virtual and single-dimension placements preserve aspect" {
    const cell: CellSize = .{ .width = 10, .height = 20 };
    const img: Raster = .{ .width = 90, .height = 40, .pixels = &.{} };
    var p = try init(1, 9, .{ .x = 10, .w = 100, .c = 4, .r = 4 }, &img, .{ .x = 0, .y = 0 }, cell);
    const full = p.geometry(cell);
    try std.testing.expect(full.width == 40 and full.height == 80 and full.y == 0);
    p.virtual = true;
    const g = p.geometry(cell);
    try std.testing.expect(g.width == 40 and g.height == 20 and g.y == 30);
    p.cols = 0;
    try std.testing.expectEqual(@as(u32, 16), p.geometry(cell).cols);
}

test "adjacent translucent Kitty crops cover every destination pixel exactly once" {
    const cell: CellSize = .{ .width = 10, .height = 23 };
    var pixels: [19 * 45]u32 = @splat(0x80402010);
    const image: Raster = .{ .width = 19, .height = 45, .pixels = &pixels };
    var output: [20 * 46]u32 = @splat(0);
    const surface = c.cairo_image_surface_create_for_data(@ptrCast(&output), c.CAIRO_FORMAT_ARGB32, 20, 46, 80);
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface).?;
    defer c.cairo_destroy(cr);
    for (0..2) |row| {
        for (0..2) |col| {
            const pos = Point{ .x = @intCast(col), .y = @intCast(row) };
            const p = try init(1, 9, .{
                .x = @intCast(col * 10),
                .y = @intCast(row * 22),
                .w = if (col == 0) 10 else 9,
                .h = if (row == 0) 22 else 23,
                .c = 1,
                .r = 1,
            }, &image, pos, cell);
            p.draw(cr, &image, pos, cell, p.geometry(cell));
        }
    }
    c.cairo_surface_flush(surface);
    for (output) |pixel| try std.testing.expectEqual(@as(u32, 0x80402010), pixel);
}
