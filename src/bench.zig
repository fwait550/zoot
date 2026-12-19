//! Median wall time per operation. Warm each workload and include the cost
//! of parsing the exact bytes a PTY would deliver, without compositor pacing.
const std = @import("std");
const c = @import("c");
const Terminal = @import("zoot").Terminal;
const Renderer = @import("render.zig");
const Cursor = @import("cursor.zig");

fn batch(comptime text: []const u8, comptime count: usize) [text.len * count]u8 {
    var bytes: [text.len * count]u8 = undefined;
    for (0..count) |i| @memcpy(bytes[i * text.len ..][0..text.len], text);
    return bytes;
}

const line = "2026-01-01T01:23:45Z INFO worker completed request /index.html in 14ms\r\n";
const Work = enum { ascii, color, cjk, repeat, ignored_dcs, resize, wrapped_resize, repaint, edit, dashboard, tiles };

fn measure(work: Work, renderer: *Renderer, cr: *c.cairo_t) !void {
    var term = try Terminal.init(std.heap.c_allocator, 160, 48, renderer.size, .{});
    defer term.deinit();
    var cursor: Cursor = .{};
    const logs = batch(line, 256);
    const color = batch("\x1b[32mINFO\x1b[0m GET \x1b[1;34m/api/test\x1b[0m 200 128 bytes\r\n", 256);
    const cjk = batch("终端输出测试，快速滚动中英文混合日志和宽字符。\r\n", 256);
    var dcs: [32773]u8 = undefined;
    dcs[0..3].* = "\x1bPq".*;
    dcs[3..32771].* = batch("0123456789abcdef", 2048);
    dcs[32771..].* = "\x1b\\".*;
    var frame: [3 + line.len * 46]u8 = undefined;
    frame[0..3].* = "\x1b[H".*;
    frame[3..].* = batch(line, 46);
    const status = "\x1b[1;34mstatus\x1b[0m   \x1b[32mready\x1b[0m  " ++ line[0 .. line.len - 2] ++ "\x1b[K\r\n";
    var dashboard: [3 + status.len * 46]u8 = undefined;
    dashboard[0..3].* = "\x1b[H".*;
    dashboard[3..].* = batch(status, 46);
    const bytes: []const u8 = switch (work) {
        .ascii => &logs,
        .color => &color,
        .cjk => &cjk,
        .repeat => "\x1b[H-\x1b[7679b",
        .ignored_dcs => &dcs,
        .repaint, .edit => &frame,
        .dashboard => &dashboard,
        .resize, .wrapped_resize, .tiles => "",
    };
    if (work == .resize or work == .wrapped_resize) {
        for (0..21) |_| try term.feed(if (work == .resize) &logs else &batch(line[0 .. line.len - 2], 256));
    }
    if (work == .tiles) {
        try term.feed("\x1b_Ga=t,i=42,s=1,v=1,f=24,q=2;/wAA\x1b\\");
        var buf: [128]u8 = undefined;
        for (1..1025) |p| try term.feed(try std.fmt.bufPrint(&buf, "\x1b_Ga=p,i=42,p={d},U=1,c=16,r=8,q=2\x1b\\", .{p}));
        try term.feed("\x1b[38;5;42m");
        for (0..48) |y| for (0..10) |x| {
            const id = 1 + ((y / 8 * 10 + x) * 17) % 1024;
            try term.feed(try std.fmt.bufPrint(&buf, "\x1b[58;2;0;{d};{d}m", .{ id >> 8, id & 255 }));
            try term.feed(&batch("\u{10eeee}", 16));
        };
    }
    const count: usize = switch (work) {
        .tiles => 8,
        .resize, .wrapped_resize => 16,
        .repaint, .edit, .dashboard => 60,
        else => 400,
    };
    const paint = work == .repaint or work == .edit or work == .dashboard;
    if (paint) try term.feed("\x1b[?1049h\x1b[2J");
    var touched: usize = 0;
    var times: [7]i64 = undefined;
    for (0..times.len + 1) |pass| {
        const start = c.g_get_monotonic_time();
        for (0..count) |i| {
            if (work == .tiles) {
                const s = term.screen();
                try s.graphics.prepare(&s.cells, 0);
                continue;
            }
            if (bytes.len == 0) {
                try term.resize(159 + i % 2, 48, renderer.size);
                continue;
            }
            try term.feed(bytes);
            if (paint) {
                if (work == .edit) try term.feed(if (i % 2 == 0) "\x1b[24;9HX" else "\x1b[24;9HY");
                const caret = cursor.frame(&term, 0, true, false, .{ .trail = .{ .duration_ms = 0 } });
                var changes: Renderer.Damage = .{};
                _ = try renderer.update(&changes, &term, null, caret, false);
                if (changes.end != 0) {
                    renderer.draw(cr, &term, caret, "", &changes);
                    if (pass == 1) touched += changes.end - changes.first;
                }
            }
        }
        if (pass != 0) times[pass - 1] = c.g_get_monotonic_time() - start;
    }
    if (paint) std.debug.print("  {d} rows/frame\n", .{touched / count});
    std.mem.sort(i64, &times, {}, std.sort.asc(i64));
    const g = &term.screen().cells;
    var checksum: u64 = term.screen().graphics.spans.items.len;
    if (work == .tiles and checksum != 480) return error.InvalidPlacementCount;
    for (0..g.history + g.rows) |i| {
        const row = g.row(@as(isize, @intCast(i)) - @as(isize, @intCast(g.history)));
        for (row.cells) |cell| checksum = checksum *% 31 +% cell.cp;
    }
    if (paint) {
        c.cairo_surface_flush(c.cairo_get_target(cr));
        const pixels = c.cairo_image_surface_get_data(c.cairo_get_target(cr));
        const len = c.cairo_image_surface_get_stride(c.cairo_get_target(cr)) * c.cairo_image_surface_get_height(c.cairo_get_target(cr));
        checksum ^= std.hash.Wyhash.hash(0, pixels[0..@intCast(len)]);
    }
    std.debug.print("{s} {d} ns/op ({d} bytes, checksum {x})\n", .{ @tagName(work), @divTrunc(times[times.len / 2] * 1000, @as(i64, @intCast(count))), bytes.len, checksum });
}

pub fn main() !void {
    var renderer = Renderer.init("Monospace 12");
    defer renderer.deinit();
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_RGB24, @intCast(160 * renderer.size.width + 32), @intCast(48 * renderer.size.height + 32)) orelse return error.OutOfMemory;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface) orelse return error.OutOfMemory;
    defer c.cairo_destroy(cr);
    for (std.enums.values(Work)) |work| try measure(work, &renderer, cr);
    if (c.cairo_status(cr) != c.CAIRO_STATUS_SUCCESS) return error.RenderFailed;
}
