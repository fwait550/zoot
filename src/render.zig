const std = @import("std");
const c = @import("c");
const zoot = @import("zoot");
const Selection = @import("selection.zig");
const Cursor = @import("cursor.zig");
const Glyphs = @import("glyphs.zig");
const box = @import("box.zig");
const Renderer = @This();
const Terminal = zoot.Terminal;
const Size = zoot.Graphics.CellSize;
const Rect = c.cairo_rectangle_t;

pub const padding = 8;
const leading = 2;
const Origin = struct { x: c_int = padding, y: c_int = padding };

/// Divide the space left after fitting whole cells evenly between the margins.
pub const Viewport = struct {
    cols: usize,
    rows: usize,
    origin: Origin,

    pub fn fit(width: c_int, height: c_int, cell: Size) Viewport {
        const w: usize = @intCast(@max(0, width));
        const h: usize = @intCast(@max(0, height));
        const cols = std.math.clamp((w -| 2 * padding) / cell.width, 1, 2048);
        const rows = std.math.clamp((h -| 2 * padding) / cell.height, 1, 1024);
        return .{
            .cols = cols,
            .rows = rows,
            .origin = .{
                .x = @intCast((w -| cols * cell.width) / 2),
                .y = @intCast((h -| rows * cell.height) / 2),
            },
        };
    }
};

origin: Origin = .{},
layout: *c.PangoLayout,
font: *c.PangoFontDescription,
base_size: c_int,
base_weight: c.PangoWeight,
base_style: c.PangoStyle,
size: Size = undefined,
baseline: f64 = 0,
variant: u2 = 0,
serial: c_uint = 0,
glyphs: Glyphs = .{},
view: usize = 0,
selection: ?Selection = null,
blink_on: bool = true,
last_cursor: ?Rect = null,
last_shape: ?Terminal.CursorStyle = null,
last_trail: ?Rect = null,

pub fn init(description: [:0]const u8) Renderer {
    const context = c.pango_font_map_create_context(c.pango_cairo_font_map_get_default()).?;
    defer c.g_object_unref(context);
    c.pango_cairo_context_set_resolution(context, 96);
    const layout = c.pango_layout_new(context).?;
    c.pango_layout_set_single_paragraph_mode(layout, 1);
    c.pango_layout_set_auto_dir(layout, 0);
    const attrs = c.pango_attr_list_new();
    c.pango_attr_list_insert(attrs, c.pango_attr_font_features_new("liga=0,clig=0,calt=0,kern=0"));
    c.pango_layout_set_attributes(layout, attrs);
    c.pango_attr_list_unref(attrs);
    const font = c.pango_font_description_from_string(description.ptr).?;
    const size = c.pango_font_description_get_size(font);
    var renderer: Renderer = .{
        .layout = layout,
        .font = font,
        .base_size = if (size > 0) size else 12 * c.PANGO_SCALE,
        .base_weight = c.pango_font_description_get_weight(font),
        .base_style = c.pango_font_description_get_style(font),
    };
    renderer.zoom(0);
    return renderer;
}

fn invalidateFont(self: *Renderer) void {
    self.glyphs.clear();
}

pub fn deinit(self: *Renderer) void {
    self.invalidateFont();
    c.g_object_unref(self.layout);
    c.pango_font_description_free(self.font);
}

pub fn zoom(self: *Renderer, step: c_int) void {
    self.invalidateFont();
    const old = c.pango_font_description_get_size(self.font);
    const next = if (step == 0) self.base_size else old + step * c.PANGO_SCALE;
    c.pango_font_description_set_size(self.font, std.math.clamp(next, 5 * c.PANGO_SCALE, 72 * c.PANGO_SCALE));
    self.setVariant(0);
    c.pango_layout_set_font_description(self.layout, self.font);
    c.pango_layout_set_text(self.layout, "M", 1);
    var w: c_int = 0;
    var h: c_int = 0;
    c.pango_layout_get_pixel_size(self.layout, &w, &h);
    self.size = .{ .width = @intCast(@max(1, w)), .height = @intCast(@max(1, h) + leading) };
    self.baseline = float(c.pango_layout_get_baseline(self.layout)) / c.PANGO_SCALE + leading / 2;
}

fn setVariant(self: *Renderer, variant: u2) void {
    if (self.variant == variant) return;
    self.variant = variant;
    c.pango_font_description_set_weight(self.font, if (variant & 1 != 0) c.PANGO_WEIGHT_BOLD else self.base_weight);
    c.pango_font_description_set_style(self.font, if (variant & 2 != 0) c.PANGO_STYLE_ITALIC else self.base_style);
}

fn float(n: anytype) f64 {
    // Grid coordinates and color components fit in a signed integer. Avoid
    // the extra instructions for a full-range u64 conversion on x86-64.
    return @floatFromInt(@as(i64, @intCast(n)));
}

pub fn color(cr: *c.cairo_t, rgb: u32) void {
    c.cairo_set_source_rgb(cr, float(rgb >> 16) / 255, float(rgb >> 8 & 255) / 255, float(rgb & 255) / 255);
}

fn rect(cr: *c.cairo_t, x: f64, y: f64, w: f64, h: f64) void {
    c.cairo_rectangle(cr, x, y, w, h);
    c.cairo_fill(cr);
}

const Pair = struct { fg: u32, bg: u32, has_background: bool };
fn pair(term: *const Terminal, style: zoot.grid.Style, selected: bool) Pair {
    const p = &term.palette;
    if (selected) return .{ .fg = p.bg, .bg = p.accent, .has_background = true };
    const fg = p.resolve(style.fg, if (term.modes.reverse) p.bg else p.fg);
    const bg = p.resolve(style.bg, if (term.modes.reverse) p.fg else p.bg);
    if (style.inverse) return .{ .fg = bg, .bg = fg, .has_background = true };
    return .{ .fg = fg, .bg = bg, .has_background = style.bg != .default };
}

fn selectedAt(selection: ?Selection, x: usize, y: isize) bool {
    return if (selection) |sel| sel.contains(x, y) else false;
}

fn selectedRow(selection: ?Selection, y: isize) bool {
    const sel = selection orelse return false;
    return y >= @min(sel.anchor.y, sel.end.y) and y <= @max(sel.anchor.y, sel.end.y);
}

fn selectionDamage(area: *Damage, y: usize, live: isize, cols: usize, before: ?Selection, after: ?Selection) void {
    const old = if (before) |sel| sel.span(live, cols) else null;
    const new = if (after) |sel| sel.span(live, cols) else null;
    if (std.meta.eql(old, new)) return;
    var changed = old orelse new.?;
    if (old != null and new != null) {
        const a = old.?;
        const b = new.?;
        changed.start = if (a.start == b.start) @min(a.end, b.end) else @min(a.start, b.start);
        changed.end = if (a.end == b.end) @max(a.start, b.start) else @max(a.end, b.end);
    }
    area.add(y, changed.start -| 1, @min(cols, changed.end + 1));
}

fn liveRow(y: usize, view: usize) isize {
    return @as(isize, @intCast(y)) - @as(isize, @intCast(view));
}

fn ascii(row: *const zoot.grid.Row, x: usize) bool {
    const cell = row.cells[x];
    return cell.cp < 128 and cell.width == 1 and !row.hasMarks(x);
}

fn text(self: *Renderer, cr: *c.cairo_t, bytes: []const u8, left: f64, top: f64, width: f64, is_ascii: bool) void {
    if (is_ascii and self.glyphs.asciiRun(cr, self.layout, self.font, self.variant, bytes, left, top + self.baseline, float(self.size.width))) return;
    if (!is_ascii) {
        const entry = self.glyphs.cluster(self.layout, self.font, self.variant, bytes);
        const line = entry.line orelse return;
        if (entry.width <= 0) return;
        const fit = float(entry.width) != width;
        if (fit) {
            c.cairo_save(cr);
            c.cairo_translate(cr, left, top + self.baseline);
            c.cairo_scale(cr, width / float(entry.width), 1);
            c.cairo_move_to(cr, 0, 0);
        } else c.cairo_move_to(cr, left, top + self.baseline);
        c.pango_cairo_show_layout_line(cr, line);
        if (fit) c.cairo_restore(cr);
        return;
    }
    // The selected face may lack a printable ASCII character. Give Pango
    // the full run so it can find the appropriate fallback font.
    const measured = self.layoutText(bytes);
    drawLayout(cr, self.layout, left, top + self.layoutOffset(), width, measured);
}

pub fn label(self: *Renderer, cr: *c.cairo_t, bytes: []const u8, x: usize, y: usize, fg: u32) void {
    color(cr, fg);
    self.setVariant(1);
    self.text(cr, bytes, float(x * self.size.width), float(y * self.size.height), float(bytes.len * self.size.width), true);
}

fn layoutText(self: *Renderer, bytes: []const u8) c_int {
    c.pango_layout_set_font_description(self.layout, self.font);
    c.pango_layout_set_text(self.layout, bytes.ptr, @intCast(bytes.len));
    var width: c_int = 0;
    c.pango_layout_get_pixel_size(self.layout, &width, null);
    return width;
}

fn layoutOffset(self: *Renderer) f64 {
    return self.baseline - float(c.pango_layout_get_baseline(self.layout)) / c.PANGO_SCALE;
}

fn drawLayout(cr: *c.cairo_t, layout: *c.PangoLayout, x: f64, y: f64, width: f64, measured: c_int) void {
    if (measured <= 0) return;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_translate(cr, x, y);
    if (float(measured) != width) c.cairo_scale(cr, width / float(measured), 1);
    c.cairo_move_to(cr, 0, 0);
    c.pango_cairo_show_layout(cr, layout);
}

fn underline(cr: *c.cairo_t, style: u3, x: f64, bottom: f64, width: f64) void {
    switch (style) {
        2 => {
            rect(cr, x, bottom - 4, width, 1);
            rect(cr, x, bottom - 2, width, 1);
        },
        3 => {
            c.cairo_save(cr);
            defer c.cairo_restore(cr);
            c.cairo_set_line_width(cr, 1);
            c.cairo_move_to(cr, x, bottom - 2);
            var dx: f64 = 0;
            while (dx < width) : (dx += 4) {
                c.cairo_rel_line_to(cr, 2, -2);
                c.cairo_rel_line_to(cr, 2, 2);
            }
            c.cairo_stroke(cr);
        },
        4, 5 => {
            const dash: f64 = if (style == 4) 1 else 4;
            var dx: f64 = 0;
            while (dx < width) : (dx += dash + 2) rect(cr, x + dx, bottom - 2, @min(dash, width - dx), 1);
        },
        else => rect(cr, x, bottom - 2, width, 1),
    }
}

fn backgrounds(self: *Renderer, cr: *c.cairo_t, term: *Terminal, area: *const Damage) void {
    const cells = &term.screen().cells;
    for (area.first..area.end) |y| {
        const span = area.spans[y];
        if (span.empty()) continue;
        const live = liveRow(y, self.view);
        const row = cells.row(live);
        if (row.plain and !selectedRow(self.selection, live)) continue;
        const line = row.cells[0..span.right];
        var start: usize = span.left;
        while (start < line.len) {
            const ink = pair(term, line[start].style, selectedAt(self.selection, start, live));
            var end = start + 1;
            while (end < line.len) : (end += 1) {
                const next = pair(term, line[end].style, selectedAt(self.selection, end, live));
                if (ink.has_background != next.has_background or (ink.has_background and ink.bg != next.bg)) break;
            }
            if (ink.has_background) {
                color(cr, ink.bg);
                rect(cr, float(start * self.size.width), float(y * self.size.height), float((end - start) * self.size.width), float(self.size.height));
            }
            start = end;
        }
    }
}

fn drawGlyphs(self: *Renderer, cr: *c.cairo_t, term: *Terminal, y: usize, start: usize, end: usize, block: bool) bool {
    const live = liveRow(y, self.view);
    const row = term.screen().cells.row(live);
    const line = row.cells;
    const top = float(y * self.size.height);
    const plain = if (block or selectedRow(self.selection, live)) null else row.asciiText();
    var blink = false;
    var run: [512]u8 = undefined;
    var x = start;
    while (x < end) {
        const cell = line[x];
        if (cell.width == 0) {
            x += 1;
            continue;
        }
        const style = cell.style;
        blink = blink or style.blink;
        const selected = selectedAt(self.selection, x, live);
        var ink = pair(term, style, selected);
        var count: usize = cell.width;
        const is_ascii = ascii(row, x);
        const bytes = if (plain) |raw| blk: {
            if (x >= raw.len) break;
            count = @min(end, raw.len, x + run.len) - x;
            break :blk std.mem.trimEnd(u8, raw[x..][0..count], " ");
        } else if (is_ascii) blk: {
            run[0] = @intCast(cell.cp);
            while (x + count < end and count < run.len) : (count += 1) {
                const next = line[x + count];
                if (!ascii(row, x + count) or !next.style.eql(style) or selectedAt(self.selection, x + count, live) != selected) break;
                run[count] = @intCast(next.cp);
            }
            break :blk std.mem.trimEnd(u8, run[0..count], " ");
        } else row.cluster(x, run[0..16]);
        const left = float(x * self.size.width);
        const width = float(count * self.size.width);
        x += count;
        if (block) {
            color(cr, term.palette.caret);
            rect(cr, left, top, width, float(self.size.height));
            ink.fg = term.palette.bg;
        }
        if (style.conceal or (style.blink and !self.blink_on) or cell.cp == zoot.placeholder) continue;
        if (bytes.len == 0 and !style.strike and style.underline == 0) continue;
        if (style.dim) ink.fg = ((ink.fg & 0xfefefe) >> 1) + ((ink.bg & 0xfefefe) >> 1);
        color(cr, ink.fg);
        if (bytes.len != 0 and (is_ascii or !box.draw(cr, cell.cp, left, top, width, float(self.size.height)))) {
            self.setVariant(@as(u2, @intFromBool(style.bold)) + @as(u2, @intFromBool(style.italic)) * 2);
            self.text(cr, bytes, left, top, if (is_ascii) float(bytes.len * self.size.width) else width, is_ascii);
        }
        if (style.strike) rect(cr, left, top + float(self.size.height / 2), width, 1);
        if (style.underline != 0) {
            color(cr, term.palette.resolve(style.underline_color, ink.fg));
            underline(cr, style.underline, left, top + float(self.size.height), width);
        }
    }
    return blink;
}

// Damage is measured in cells, so partially covered wide glyphs and stale
// cursor overlays can be restored directly in a released Wayland buffer.
pub const Damage = struct {
    const Span = struct {
        left: u16 = 0,
        right: u16 = 0,

        pub fn empty(self: Span) bool {
            return self.left == self.right;
        }
    };
    spans: [1024]Span = undefined,
    first: usize = 1024,
    end: usize = 0,
    all: bool = false,

    pub fn clear(self: *Damage) void {
        self.first = self.spans.len;
        self.end = 0;
        self.all = false;
    }

    pub fn full(self: *Damage, g: *const zoot.grid.Grid) void {
        self.all = true;
        self.first = 0;
        self.end = g.rows;
        @memset(self.spans[0..g.rows], .{ .right = @intCast(g.cols) });
    }

    pub fn add(self: *Damage, y: usize, left: usize, right: usize) void {
        if (self.all or left >= right) return;
        if (self.end == 0) self.first = y;
        if (y < self.first) @memset(self.spans[y..self.first], .{});
        if (y >= self.end) @memset(self.spans[@max(self.first, self.end) .. y + 1], .{});
        self.first = @min(self.first, y);
        self.end = @max(self.end, y + 1);
        const span = &self.spans[y];
        span.left = @intCast(if (span.empty()) left else @min(left, span.left));
        span.right = @intCast(@max(right, span.right));
    }

    pub fn merge(self: *Damage, other: *const Damage) void {
        if (self.all or other.end == 0) return;
        if (other.all) {
            self.* = other.*;
            return;
        }
        for (other.first..other.end) |y| {
            const span = other.spans[y];
            self.add(y, span.left, span.right);
        }
    }
};

fn caretRect(self: *const Renderer, s: *const Terminal.Screen, frame: Cursor.Frame) Rect {
    const shape = frame.shape orelse s.caret.shape;
    const w = float(self.size.width);
    const h = float(self.size.height);
    if (shape == .beam) return .{
        .x = float(s.cursor.x) * w,
        .y = float(s.cursor.y) * h + @floor((h - float(frame.beam_size.height)) / 2),
        .width = float(frame.beam_size.width),
        .height = float(frame.beam_size.height),
    };
    var col = s.cursor.x;
    var width = w;
    if (shape == .block) {
        const line = s.cells.row(@intCast(s.cursor.y)).cells;
        if (line[col].width == 0) col -= 1;
        width *= float(line[col].width);
    }
    return .{
        .x = float(col) * w,
        .y = float(s.cursor.y) * h + if (shape == .underline) h - 2 else 0,
        .width = width,
        .height = if (shape == .underline) 2 else h,
    };
}

fn overlay(self: *const Renderer, damage: *Damage, g: *zoot.grid.Grid, area: ?Rect) void {
    const r = area orelse return;
    const w = float(self.size.width);
    const h = float(self.size.height);
    const left: usize = @intFromFloat(@max(0, @floor(r.x / w)));
    const right: usize = @intFromFloat(@min(float(g.cols), @max(0, @ceil((r.x + r.width) / w))));
    const first: usize = @intFromFloat(@max(0, @floor(r.y / h)));
    const end: usize = @intFromFloat(@min(float(g.rows), @max(0, @ceil((r.y + r.height) / h))));
    if (first >= end) return;
    for (first..end) |y| damage.add(y, left, right);
}

pub fn update(self: *Renderer, damage: *Damage, term: *Terminal, selection: ?Selection, cursor: Cursor.Frame, composing: bool) !bool {
    const s = term.screen();
    const g = &s.cells;
    const serial = c.pango_context_get_serial(c.pango_layout_get_context(self.layout));
    if (serial != self.serial) {
        self.invalidateFont();
        self.serial = serial;
        g.dirty_all = true;
    }
    if (self.view != term.view) g.dirty_all = true;
    self.view = term.view;
    const selection_changed = !std.meta.eql(self.selection, selection);
    var blinking = false;
    var text_changed = g.dirty_all;
    for (0..g.rows) |y| {
        const live = liveRow(y, self.view);
        const row = g.row(live);
        if (row.dirty_end != 0) {
            text_changed = true;
            if (!g.dirty_all) damage.add(y, row.dirty_start -| 1, @min(g.cols, row.dirty_end +| 1));
            row.clean();
        }
        if (!g.dirty_all) {
            if (selection_changed) selectionDamage(damage, y, live, g.cols, self.selection, selection);
            if (row.blinking and self.blink_on != cursor.blink_on) damage.add(y, 0, g.cols);
        }
        blinking = blinking or row.blinking;
    }
    self.selection = selection;
    self.blink_on = cursor.blink_on;
    if (text_changed) {
        for (s.graphics.placements.items) |p| if (p.virtual) {
            // A moved placeholder can anchor placements in another row.
            try s.graphics.prepare(g, self.view);
            g.dirty_all = true;
            break;
        };
    }
    const head = self.caretRect(s, cursor);
    const trail = cursor.trail.bounds(float(self.size.width), float(self.size.height), head);
    const caret: ?Rect = if (composing and term.view == 0) .{
        .x = 0,
        .y = float(s.cursor.y * self.size.height),
        .width = float(g.cols * self.size.width),
        .height = float(self.size.height),
    } else if (cursor.shape != null) head else null;
    if (g.dirty_all) {
        damage.full(g);
    } else {
        if (composing or !std.meta.eql(caret, self.last_cursor) or self.last_shape != cursor.shape) {
            self.overlay(damage, g, self.last_cursor);
            self.overlay(damage, g, caret);
        }
        self.overlay(damage, g, self.last_trail);
        self.overlay(damage, g, trail);
    }
    self.last_shape = cursor.shape;
    self.last_cursor = caret;
    self.last_trail = trail;
    g.dirty_all = false;
    return blinking;
}

pub fn draw(self: *Renderer, cr: *c.cairo_t, term: *Terminal, frame: Cursor.Frame, preedit: []const u8, area: *const Damage) void {
    const s = term.screen();
    const g = &s.cells;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    // Clip and fill cells on the same device-pixel boundaries. Antialiasing
    // adjacent rows separately leaves a dark seam at fractional scales.
    c.cairo_translate(cr, float(self.origin.x), float(self.origin.y));
    color(cr, if (term.modes.reverse) term.palette.fg else term.palette.bg);
    c.cairo_set_antialias(cr, c.CAIRO_ANTIALIAS_NONE);
    if (area.all) {
        // Clear the margins too. Partial damage is already inside the grid.
        c.cairo_paint(cr);
        c.cairo_rectangle(cr, 0, 0, float(g.cols * self.size.width), float(g.rows * self.size.height));
        c.cairo_clip(cr);
    } else {
        for (area.first..area.end) |y| {
            const span = area.spans[y];
            if (!span.empty()) c.cairo_rectangle(cr, float(span.left * self.size.width), float(y * self.size.height), float((span.right - span.left) * self.size.width), float(self.size.height));
        }
        c.cairo_clip(cr);
        c.cairo_paint(cr);
    }
    s.graphics.paint(cr, .below_background, g, self.view, self.size);
    self.backgrounds(cr, term, area);
    c.cairo_set_antialias(cr, c.CAIRO_ANTIALIAS_DEFAULT);
    s.graphics.paint(cr, .below_text, g, self.view, self.size);
    for (area.first..area.end) |y| {
        const span = area.spans[y];
        if (span.empty()) continue;
        const row = g.row(liveRow(y, self.view));
        var start = span.left -| 1;
        if (row.cells[start].width == 0) start -= 1;
        const stop = @min(g.cols, span.right + 1);
        const blink = self.drawGlyphs(cr, term, y, start, stop, false);
        if (blink or (start == 0 and stop == g.cols)) row.blinking = blink;
    }
    s.graphics.paint(cr, .above_text, g, self.view, self.size);
    const caret = self.caretRect(s, frame);
    frame.trail.draw(cr, float(self.size.width), float(self.size.height), caret, term.palette.caret);
    if (frame.shape) |shape| {
        color(cr, term.palette.caret);
        switch (shape) {
            .hollow => {
                c.cairo_set_line_width(cr, 1);
                c.cairo_rectangle(cr, caret.x + 0.5, caret.y + 0.5, caret.width - 1, caret.height - 1);
                c.cairo_stroke(cr);
            },
            .underline, .beam => rect(cr, caret.x, caret.y, caret.width, caret.height),
            .block => {
                const x: usize = @intFromFloat(caret.x / float(self.size.width));
                _ = self.drawGlyphs(cr, term, s.cursor.y, x, x + 1, true);
            },
        }
    }
    if (preedit.len != 0 and term.view == 0) {
        self.setVariant(0);
        const width = float(self.layoutText(preedit));
        const left = @max(0, @min(float(s.cursor.x * self.size.width), float(g.cols * self.size.width) - width));
        const top = float(s.cursor.y * self.size.height);
        color(cr, term.palette.fg);
        rect(cr, left, top, width, float(self.size.height));
        color(cr, term.palette.bg);
        drawLayout(cr, self.layout, left, top + self.layoutOffset(), width, @intFromFloat(width));
        underline(cr, 1, left, top + float(self.size.height), width);
    }
}

test "fractional scale leaves no seams in selected or colored rows" {
    var renderer = Renderer.init("Monospace 12");
    defer renderer.deinit();
    // Odd cell dimensions put internal edges between device pixels.
    renderer.size = .{ .width = 9, .height = 19 };
    var term = try Terminal.init(std.testing.allocator, 4, 4, renderer.size, .{});
    defer term.deinit();
    try term.feed("\x1b[?25l\x1b[48;2;32;96;160m");
    try term.feed(&@as([16]u8, @splat(' ')));
    var cursor: Cursor = .{};
    const frame = cursor.frame(&term, 0, true, false, .{});
    const selection: Selection = .{ .anchor = .{ .x = 0, .y = 0 }, .end = .{ .x = 3, .y = 3 } };
    const width = 4 * 9 + 2 * padding;
    const height = 4 * 19 + 2 * padding;
    var pixels: [width * height * 4]u32 = undefined;
    for ([_]f64{ 1, 1.25, 1.5, 2 }) |scale| {
        const w: usize = @intFromFloat(width * scale);
        const h: usize = @intFromFloat(height * scale);
        const margin: usize = @intFromFloat(padding * scale);
        const surface = c.cairo_image_surface_create_for_data(@ptrCast(&pixels), c.CAIRO_FORMAT_RGB24, @intCast(w), @intCast(h), @intCast(w * 4));
        defer c.cairo_surface_destroy(surface);
        c.cairo_surface_set_device_scale(surface, scale, scale);
        const cr = c.cairo_create(surface).?;
        defer c.cairo_destroy(cr);
        term.screen().cells.dirty_all = true;
        for ([_]?Selection{ null, selection, null }) |sel| {
            var damage: Damage = .{};
            _ = try renderer.update(&damage, &term, sel, frame, false);
            renderer.draw(cr, &term, frame, "", &damage);
            c.cairo_surface_flush(surface);
            const fill = if (sel != null) term.palette.accent else @as(u32, 0x2060a0);
            for (0..h) |y| {
                for (pixels[y * w ..][0..w], 0..) |pixel, x| {
                    const inside = x >= margin and x < w - margin and y >= margin and y < h - margin;
                    try std.testing.expectEqual(if (inside) fill else term.palette.bg, pixel & 0xffffff);
                }
            }
        }
    }
}

test "growing a reverse drag leaves unchanged rows out of the next frame" {
    const a: Selection = .{ .anchor = .{ .x = 8, .y = 1 }, .end = .{ .x = 9, .y = 0 } };
    const b: Selection = .{ .anchor = a.anchor, .end = .{ .x = 5, .y = 0 } };
    var changes: Damage = .{};
    selectionDamage(&changes, 0, 0, 100, a, b);
    selectionDamage(&changes, 1, 1, 100, a, b);
    try std.testing.expect(changes.first == 0 and changes.end == 1);
    try std.testing.expect(changes.spans[0].left == 4 and changes.spans[0].right == 10);
}

test "disjoint row changes survive reuse of an older display buffer" {
    var previous: Damage = .{};
    var changes: Damage = .{};
    previous.add(8, 2, 5);
    changes.add(3, 0, 2);
    changes.add(8, 9, 10);
    changes.add(11, 16, 19);
    previous.merge(&changes);
    try std.testing.expect(previous.first == 3 and previous.end == 12);
    try std.testing.expect(previous.spans[4].empty() and previous.spans[9].empty());
    try std.testing.expect(previous.spans[8].left == 2 and previous.spans[8].right == 10);
    previous.clear();
    previous.add(8, 10, 12);
    try std.testing.expect(previous.spans[8].left == 10 and previous.spans[8].right == 12);
}

test "zoom and sub-cell resizes keep margins balanced and the grid in bounds" {
    for ([_]Size{ .{ .width = 7, .height = 18 }, .{ .width = 8, .height = 22 }, .{ .width = 10, .height = 23 } }) |size| {
        const view = Viewport.fit(1906, 1045, size);
        const left: usize = @intCast(view.origin.x);
        const top: usize = @intCast(view.origin.y);
        const right = 1906 - view.cols * size.width - left;
        const bottom = 1045 - view.rows * size.height - top;
        try std.testing.expect(left >= padding and right >= left and right - left <= 1);
        try std.testing.expect(top >= padding and bottom >= top and bottom - top <= 1);
    }
    const tiny = Viewport.fit(1, 1, .{ .width = 8, .height = 22 });
    try std.testing.expect(tiny.cols == 1 and tiny.rows == 1 and tiny.origin.x == 0 and tiny.origin.y == 0);
}
