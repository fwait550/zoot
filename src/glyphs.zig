//! Resolve printable ASCII once per font face. Non-ASCII clusters still use
//! Pango's shaping and font fallback, with bounded reuse across redraws.
const std = @import("std");
const c = @import("c");
const Glyphs = @This();

const Face = struct {
    loaded: bool = false,
    font: ?*c.cairo_scaled_font_t = null,
    indices: [95]c_ulong = undefined,

    fn load(self: *Face, context: *c.PangoContext, description: *c.PangoFontDescription) void {
        self.loaded = true;
        const font = c.pango_context_load_font(context, description) orelse return;
        defer c.g_object_unref(font);
        const scaled = c.pango_cairo_font_get_scaled_font(@ptrCast(font)) orelse return;
        var ascii: [95]u8 = undefined;
        for (&ascii, 32..) |*ch, cp| ch.* = @intCast(cp);
        var storage: [95]c.cairo_glyph_t = undefined;
        const local: [*c]c.cairo_glyph_t = &storage;
        var glyphs = local;
        var count: c_int = storage.len;
        const status = c.cairo_scaled_font_text_to_glyphs(scaled, 0, 0, &ascii, ascii.len, &glyphs, &count, null, null, null);
        defer if (glyphs != local) c.cairo_glyph_free(glyphs);
        if (status != c.CAIRO_STATUS_SUCCESS or count != ascii.len) return;
        for (&self.indices, glyphs[0..ascii.len]) |*index, glyph| index.* = glyph.index;
        self.font = c.cairo_scaled_font_reference(scaled);
    }
};

const Cluster = struct {
    layout: ?*c.PangoLayout = null,
    bytes: [16]u8 = undefined,
    len: u8 = 0,
    variant: u2 = 0,
    width: c_int = 0,
    line: ?*c.PangoLayoutLine = null,
};

// Collision-heavy paths (box symbols, CJK, Nerd Fonts) should not evict
// each other on every consecutive frame. Layouts are still allocated lazily.
const Set = struct {
    ways: [4]Cluster = @splat(.{}),
    victim: u2 = 0,
};
faces: [4]Face = @splat(.{}),
clusters: [64]Set = @splat(.{}),

pub fn clear(self: *Glyphs) void {
    for (&self.faces) |*face| {
        if (face.font) |font| c.cairo_scaled_font_destroy(font);
        face.* = .{};
    }
    for (&self.clusters) |*set| {
        for (&set.ways) |*entry| if (entry.layout) |layout| c.g_object_unref(layout);
        set.* = .{};
    }
}

pub fn asciiRun(self: *Glyphs, cr: *c.cairo_t, layout: *c.PangoLayout, desc: *c.PangoFontDescription, variant: u2, bytes: []const u8, left: f64, baseline: f64, advance: f64) bool {
    const face = &self.faces[variant];
    if (!face.loaded) face.load(c.pango_layout_get_context(layout).?, desc);
    const font = face.font orelse return false;
    var glyphs: [512]c.cairo_glyph_t = undefined;
    var x = left;
    var count: usize = 0;
    for (bytes) |ch| {
        if (ch != ' ') {
            const index = face.indices[ch - 32];
            if (index == 0) return false;
            glyphs[count] = .{ .index = index, .x = x, .y = baseline };
            count += 1;
        }
        x += advance;
    }
    if (count != 0) {
        c.cairo_set_scaled_font(cr, font);
        c.cairo_show_glyphs(cr, &glyphs, @intCast(count));
    }
    return true;
}

pub fn cluster(self: *Glyphs, base: *c.PangoLayout, desc: *c.PangoFontDescription, variant: u2, bytes: []const u8) *const Cluster {
    var hash: u32 = variant;
    for (bytes) |ch| hash = (hash *% 16777619) ^ ch;
    const set = &self.clusters[(hash ^ (hash >> 16)) % self.clusters.len];
    for (&set.ways, 0..) |*entry, way| {
        if (entry.variant == variant and std.mem.eql(u8, entry.bytes[0..entry.len], bytes)) {
            if (set.victim == way) set.victim +%= 1;
            return entry;
        }
    }
    const entry = &set.ways[set.victim];
    set.victim +%= 1;
    if (entry.layout == null) entry.layout = c.pango_layout_copy(base).?;
    c.pango_layout_set_font_description(entry.layout, desc);
    c.pango_layout_set_text(entry.layout, bytes.ptr, @intCast(bytes.len));
    c.pango_layout_get_pixel_size(entry.layout, &entry.width, null);
    // The line is owned by the unchanged cached layout. Paint at the common
    // baseline without asking Pango to walk an entire layout on each hit.
    entry.line = c.pango_layout_get_line_readonly(entry.layout, 0);
    @memcpy(entry.bytes[0..bytes.len], bytes);
    entry.len = @intCast(bytes.len);
    entry.variant = variant;
    return entry;
}
