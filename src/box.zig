const std = @import("std");
const c = @import("c");

// Arms in left, right, up, down order. Dashes, arcs and diagonals use
// separate paths. A double line consists of two light rails one stroke apart.
const arms = [128][4]u8{
    "ll..".*, "hh..".*, "..ll".*, "..hh".*, // ─ ━ │ ┃
    "....".*, "....".*, "....".*, "....".*, // ┄ ┅ ┆ ┇
    "....".*, "....".*, "....".*, "....".*, // ┈ ┉ ┊ ┋
    ".l.l".*, ".h.l".*, ".l.h".*, ".h.h".*, // ┌ ┍ ┎ ┏
    "l..l".*, "h..l".*, "l..h".*, "h..h".*, // ┐ ┑ ┒ ┓
    ".ll.".*, ".hl.".*, ".lh.".*, ".hh.".*, // └ ┕ ┖ ┗
    "l.l.".*, "h.l.".*, "l.h.".*, "h.h.".*, // ┘ ┙ ┚ ┛
    ".lll".*, ".hll".*, ".lhl".*, ".llh".*, // ├ ┝ ┞ ┟
    ".lhh".*, ".hhl".*, ".hlh".*, ".hhh".*, // ┠ ┡ ┢ ┣
    "l.ll".*, "h.ll".*, "l.hl".*, "l.lh".*, // ┤ ┥ ┦ ┧
    "l.hh".*, "h.hl".*, "h.lh".*, "h.hh".*, // ┨ ┩ ┪ ┫
    "ll.l".*, "hl.l".*, "lh.l".*, "hh.l".*, // ┬ ┭ ┮ ┯
    "ll.h".*, "hl.h".*, "lh.h".*, "hh.h".*, // ┰ ┱ ┲ ┳
    "lll.".*, "hll.".*, "lhl.".*, "hhl.".*, // ┴ ┵ ┶ ┷
    "llh.".*, "hlh.".*, "lhh.".*, "hhh.".*, // ┸ ┹ ┺ ┻
    "llll".*, "hlll".*, "lhll".*, "hhll".*, // ┼ ┽ ┾ ┿
    "llhl".*, "lllh".*, "llhh".*, "hlhl".*, // ╀ ╁ ╂ ╃
    "lhhl".*, "hllh".*, "lhlh".*, "hhhl".*, // ╄ ╅ ╆ ╇
    "hhlh".*, "hlhh".*, "lhhh".*, "hhhh".*, // ╈ ╉ ╊ ╋
    "....".*, "....".*, "....".*, "....".*, // ╌ ╍ ╎ ╏
    "dd..".*, "..dd".*, ".d.l".*, ".l.d".*, // ═ ║ ╒ ╓
    ".d.d".*, "d..l".*, "l..d".*, "d..d".*, // ╔ ╕ ╖ ╗
    ".dl.".*, ".ld.".*, ".dd.".*, "d.l.".*, // ╘ ╙ ╚ ╛
    "l.d.".*, "d.d.".*, ".dll".*, ".ldd".*, // ╜ ╝ ╞ ╟
    ".ddd".*, "d.ll".*, "l.dd".*, "d.dd".*, // ╠ ╡ ╢ ╣
    "dd.l".*, "ll.d".*, "dd.d".*, "ddl.".*, // ╤ ╥ ╦ ╧
    "lld.".*, "ddd.".*, "ddll".*, "lldd".*, // ╨ ╩ ╪ ╫
    "dddd".*, "....".*, "....".*, "....".*, // ╬ ╭ ╮ ╯
    "....".*, "....".*, "....".*, "....".*, // ╰ ╱ ╲ ╳
    "l...".*, "..l.".*, ".l..".*, "...l".*, // ╴ ╵ ╶ ╷
    "h...".*, "..h.".*, ".h..".*, "...h".*, // ╸ ╹ ╺ ╻
    "lh..".*, "..lh".*, "hl..".*, "..hl".*, // ╼ ╽ ╾ ╿
};

fn float(n: anytype) f64 {
    return @floatFromInt(n);
}

fn center(size: f64, thickness: f64) f64 {
    return @floor((size - thickness) / 2);
}

fn bar(cr: *c.cairo_t, vertical: bool, from: f64, to: f64, offset: f64, thickness: f64) void {
    if (vertical) {
        c.cairo_rectangle(cr, offset, from, thickness, to - from);
    } else {
        c.cairo_rectangle(cr, from, offset, to - from, thickness);
    }
}

const Axis = struct {
    size: f64,
    ends: [2]u8,

    fn bars(axis: Axis, cr: *c.cairo_t, vertical: bool, cross: Axis, thin: f64) void {
        const a, const b = cross.ends;
        const straight = a == '.' and b == '.';
        const weight = if (a == 'h' or b == 'h') thin * 2 else thin;
        for (axis.ends, 0..) |style, side| {
            if (style == '.') continue;
            const thickness = if (style == 'h') thin * 2 else thin;
            const start = center(cross.size, thickness);
            const rails: usize = if (style == 'd') 2 else 1;
            for (0..rails) |rail| {
                var offset = start;
                if (style == 'd') offset += if (rail == 0) -thin else thin;
                var join = if (straight) @round(axis.size / 2) else center(axis.size, weight) + (if (side == 0) weight else 0);
                if (a == 'd' or b == 'd') {
                    // Turn each rail into its matching corner. A lone single
                    // arm meets the near rail of a through double line (╟).
                    const near = if (style == 'd') cross.ends[rail] == 'd' else a == b and axis.ends[1 - side] == '.';
                    join += if (near == (side == 0)) -thin else thin;
                }
                bar(cr, vertical, if (side == 0) 0 else join, if (side == 0) join else axis.size, offset, thickness);
            }
        }
    }
};

fn dashes(cr: *c.cairo_t, cp: u21, w: f64, h: f64, thin: f64) void {
    const vertical = cp & 2 != 0;
    const length = if (vertical) h else w;
    const thickness = if (cp & 1 != 0) thin * 2 else thin;
    const offset = center(if (vertical) w else h, thickness);
    const requested: usize = if (cp >= 0x254c) 2 else if (cp >= 0x2508) 4 else 3;
    // At minimum zoom, keep at least one pixel per dash and per gap.
    const count = @min(requested, @max(1, @as(usize, @intFromFloat((length + 1) / 2))));
    const gap = @max(1, @round(length / (3 * float(count))));
    const step = (length + gap) / float(count);
    for (0..count) |i| {
        const from = @round(step * float(i));
        const to = @round(step * float(i + 1)) - gap;
        if (to > from) bar(cr, vertical, from, to, offset, thickness);
    }
}

fn stroke(cr: *c.cairo_t, cp: u21, w: f64, h: f64, thin: f64) void {
    c.cairo_set_line_width(cr, thin);
    c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_SQUARE);
    c.cairo_set_dash(cr, null, 0, 0);
    if (cp >= 0x2571) {
        if (cp != '╲') {
            c.cairo_move_to(cr, w, 0);
            c.cairo_line_to(cr, 0, h);
        }
        if (cp != '╱') {
            c.cairo_move_to(cr, 0, 0);
            c.cairo_line_to(cr, w, h);
        }
    } else {
        const x = center(w, thin) + thin / 2;
        const y = center(h, thin) + thin / 2;
        const right = cp == '╭' or cp == '╰';
        const down = cp == '╭' or cp == '╮';
        const radius = @min(x, w - x, y, h - y);
        const dx = if (right) radius else -radius;
        const dy = if (down) radius else -radius;
        // Quarter circle with tangents parallel to the two incoming arms.
        const k = 1 - 0.5522847498;
        c.cairo_move_to(cr, if (right) w else 0, y);
        c.cairo_line_to(cr, x + dx, y);
        c.cairo_curve_to(cr, x + k * dx, y, x, y + k * dy, x, y + dy);
        c.cairo_line_to(cr, x, if (down) h else 0);
    }
    c.cairo_stroke(cr);
}

fn split(size: f64, eighths: u21) f64 {
    // Snap complementary blocks to the same boundary, even for tiny cells.
    return @min(@max(1, size - 1), @max(1, @round(size * float(eighths) / 8)));
}

fn block(cr: *c.cairo_t, cp: u21, w: f64, h: f64) void {
    const mx = @round(w / 2);
    const my = @round(h / 2);
    switch (cp) {
        0x2580 => c.cairo_rectangle(cr, 0, 0, w, my),
        0x2581...0x2587 => {
            const y = split(h, 0x2588 - cp);
            c.cairo_rectangle(cr, 0, y, w, h - y);
        },
        0x2588 => c.cairo_rectangle(cr, 0, 0, w, h),
        0x2589...0x258f => c.cairo_rectangle(cr, 0, 0, split(w, 0x2590 - cp), h),
        0x2590 => c.cairo_rectangle(cr, mx, 0, w - mx, h),
        0x2591...0x2593 => c.cairo_paint_with_alpha(cr, float(cp - 0x2590) / 4),
        0x2594 => c.cairo_rectangle(cr, 0, 0, w, split(h, 1)),
        0x2595 => {
            const x = split(w, 7);
            c.cairo_rectangle(cr, x, 0, w - x, h);
        },
        else => {
            // Quadrants in reading order, least significant bit first.
            const masks = [_]u4{ 4, 8, 1, 13, 9, 7, 11, 2, 6, 14 };
            const mask = masks[cp - 0x2596];
            if (mask & 1 != 0) c.cairo_rectangle(cr, 0, 0, mx, my);
            if (mask & 2 != 0) c.cairo_rectangle(cr, mx, 0, w - mx, my);
            if (mask & 4 != 0) c.cairo_rectangle(cr, 0, my, mx, h - my);
            if (mask & 8 != 0) c.cairo_rectangle(cr, mx, my, w - mx, h - my);
        },
    }
}

pub fn draw(cr: *c.cairo_t, cp: u21, x: f64, y: f64, width: f64, height: f64) bool {
    if ((cp < 0x2500 or cp > 0x259f) and cp != 0xe0b4 and cp != 0xe0b6) return false;
    // Cairo save/restore does not include the current path.
    const path = if (c.cairo_has_current_point(cr) != 0) c.cairo_copy_path(cr) else null;
    if (path != null) c.cairo_new_path(cr);
    defer if (path != null) {
        c.cairo_append_path(cr, path);
        c.cairo_path_destroy(path);
    };
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_translate(cr, x, y);
    c.cairo_rectangle(cr, 0, 0, width, height);
    c.cairo_clip(cr);
    c.cairo_set_fill_rule(cr, c.CAIRO_FILL_RULE_WINDING);
    const thin = @max(1, @round(@min(width, height) / 10));
    switch (cp) {
        0x2504...0x250b, 0x254c...0x254f => dashes(cr, cp, width, height, thin),
        0x256d...0x2573 => stroke(cr, cp, width, height, thin),
        0x2580...0x259f => block(cr, cp, width, height),
        0xe0b4, 0xe0b6 => {
            // Powerline caps must join the complete cell background, not
            // just the font's ink box (which changes with zoom and fallback).
            if (cp == 0xe0b6) {
                c.cairo_translate(cr, width, 0);
                c.cairo_scale(cr, -1, 1);
            }
            c.cairo_scale(cr, width, height / 2);
            c.cairo_arc(cr, 0, 1, 1, -std.math.pi / 2.0, std.math.pi / 2.0);
        },
        else => {
            const left, const right, const up, const down = arms[cp - 0x2500];
            const horizontal = Axis{ .size = width, .ends = .{ left, right } };
            const vertical = Axis{ .size = height, .ends = .{ up, down } };
            horizontal.bars(cr, false, vertical, thin);
            vertical.bars(cr, true, horizontal, thin);
        },
    }
    c.cairo_fill(cr);
    return true;
}

test "box strokes meet across cell edges and only turn right and down at the corner" {
    inline for (.{ 8, 9 }, .{ 17, 18 }) |w, h| {
        const stride = 32;
        var pixels: [3 * h + 2][stride]u8 = @splat(@splat(0));
        const surface = c.cairo_image_surface_create_for_data(@ptrCast(&pixels), c.CAIRO_FORMAT_A8, stride, pixels.len, stride).?;
        defer c.cairo_surface_destroy(surface);
        const cr = c.cairo_create(surface).?;
        defer c.cairo_destroy(cr);
        c.cairo_set_source_rgb(cr, 1, 1, 1);
        try std.testing.expect(draw(cr, '┌', 1, 1, w, h));
        for (1..3) |i| {
            try std.testing.expect(draw(cr, '─', 1 + float(i * w), 1, w, h));
            try std.testing.expect(draw(cr, '│', 1, 1 + float(i * h), w, h));
        }
        c.cairo_surface_flush(surface);
        const cx = 1 + (w - 1) / 2;
        const cy = 1 + (h - 1) / 2;
        for (&pixels, 0..) |*row, y| {
            for (row, 0..) |alpha, x| {
                const horizontal = y == cy and x >= cx and x <= 3 * w;
                const vertical = x == cx and y >= cy and y <= 3 * h;
                try std.testing.expectEqual(@as(u8, if (horizontal or vertical) 255 else 0), alpha);
            }
        }
    }
}

test "Powerline caps meet both sides of an odd height selection without gaps" {
    var pixels: [21][24]u8 = @splat(@splat(0));
    const surface = c.cairo_image_surface_create_for_data(@ptrCast(&pixels), c.CAIRO_FORMAT_A8, 24, 21, 24).?;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface).?;
    defer c.cairo_destroy(cr);
    c.cairo_set_source_rgb(cr, 1, 1, 1);
    try std.testing.expect(draw(cr, 0xe0b6, 0, 0, 8, 21));
    try std.testing.expect(draw(cr, '█', 8, 0, 8, 21));
    try std.testing.expect(draw(cr, 0xe0b4, 16, 0, 8, 21));
    c.cairo_surface_flush(surface);
    for (pixels) |row| try std.testing.expect(row[7] >= 220 and row[16] >= 220);
    try std.testing.expect(pixels[0][0] == 0 and pixels[0][23] == 0);
    try std.testing.expect(pixels[10][0] > 220 and pixels[10][23] > 220);
}

test "complementary eighth blocks do not overlap or leave gaps on rounding ties" {
    var pixels: [12]u8 = @splat(0);
    const surface = c.cairo_image_surface_create_for_data(&pixels, c.CAIRO_FORMAT_A8, 12, 1, 12).?;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface).?;
    defer c.cairo_destroy(cr);
    c.cairo_set_source_rgba(cr, 1, 1, 1, 0.5);
    try std.testing.expect(draw(cr, '▉', 0, 0, 12, 1));
    try std.testing.expect(draw(cr, '▕', 0, 0, 12, 1));
    c.cairo_surface_flush(surface);
    for (pixels) |alpha| try std.testing.expectEqual(@as(u8, 128), alpha);
}
