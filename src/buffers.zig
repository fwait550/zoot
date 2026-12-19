const std = @import("std");
const c = @import("c");
const Client = @import("client.zig");
const Renderer = @import("render.zig");
const Damage = Renderer.Damage;
const Buffers = @This();

// Each buffer remembers only the damage accumulated while it was displayed.
// No copies between buffers, and never draw into a compositor-owned buffer.
const Buffer = struct {
    handle: ?*c.struct_wl_buffer = null,
    cr: *c.cairo_t = undefined,
    pixels: []u8 = &.{},
    busy: bool = false,
    pending: Damage = .{},
    owner: *Client = undefined,

    fn deinit(self: *Buffer) void {
        if (self.handle) |handle| {
            c.wl_buffer_destroy(handle);
            c.cairo_destroy(self.cr);
            _ = c.munmap(self.pixels.ptr, self.pixels.len);
            self.* = .{};
        }
    }

    fn release(data: ?*anyopaque, _: ?*c.struct_wl_buffer) callconv(.c) void {
        const self: *Buffer = @ptrCast(@alignCast(data.?));
        self.busy = false;
        if (self.owner.waiting_buffer) self.owner.redraw();
    }
    const listener = c.struct_wl_buffer_listener{ .release = release };

    fn create(self: *Buffer, client: *Client) !void {
        const win = &client.window;
        const w = win.pixels(win.width);
        const h = win.pixels(win.height);
        const stride = c.cairo_format_stride_for_width(c.CAIRO_FORMAT_RGB24, w);
        if (stride <= 0 or h <= 0 or h > @divTrunc(std.math.maxInt(i32), stride)) return error.InvalidBufferSize;
        const bytes = h * stride;
        const fd = c.memfd_create("zoot", c.MFD_CLOEXEC);
        if (fd < 0) return error.CreateBuffer;
        defer _ = c.close(fd);
        if (c.ftruncate(fd, bytes) < 0) return error.CreateBuffer;
        const map = c.mmap(null, @intCast(bytes), c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, 0);
        if (map == c.MAP_FAILED) return error.OutOfMemory;
        errdefer _ = c.munmap(map, @intCast(bytes));
        const pool = c.wl_shm_create_pool(win.shm.?, fd, bytes) orelse return error.CreateBuffer;
        defer c.wl_shm_pool_destroy(pool);
        const handle = c.wl_shm_pool_create_buffer(pool, 0, w, h, stride, c.WL_SHM_FORMAT_XRGB8888) orelse return error.CreateBuffer;
        errdefer c.wl_buffer_destroy(handle);
        const pixels: [*]u8 = @ptrCast(map.?);
        const surface = c.cairo_image_surface_create_for_data(pixels, c.CAIRO_FORMAT_RGB24, w, h, stride).?;
        defer c.cairo_surface_destroy(surface);
        if (c.cairo_surface_status(surface) != c.CAIRO_STATUS_SUCCESS) return error.CreateBuffer;
        c.cairo_surface_set_device_scale(surface, ratio(w, win.width), ratio(h, win.height));
        if (c.wl_buffer_add_listener(handle, &listener, self) != 0) return error.BufferListener;
        self.* = .{ .handle = handle, .cr = c.cairo_create(surface).?, .pixels = pixels[0..@intCast(bytes)], .owner = client };
        self.pending.full(&client.term.screen().cells);
    }

    fn ratio(a: i32, b: i32) f64 {
        return @as(f64, @floatFromInt(a)) / @as(f64, @floatFromInt(b));
    }
};

slots: [2]Buffer = @splat(.{}),

pub fn deinit(self: *Buffers) void {
    for (&self.slots) |*slot| slot.deinit();
}

pub fn available(self: *const Buffers) bool {
    for (&self.slots) |*slot| if (!slot.busy) return true;
    return false;
}

pub fn present(self: *Buffers, client: *Client, changes: *const Damage, cursor: @import("cursor.zig").Frame, preedit: []const u8) !void {
    var target: ?*Buffer = null;
    for (&self.slots) |*slot| {
        if (!slot.busy and target == null) target = slot;
        if (slot.handle != null) slot.pending.merge(changes);
    }
    const dst = target.?;
    if (dst.handle == null) try dst.create(client);
    client.renderer.draw(dst.cr, &client.term, cursor, preedit, &dst.pending);
    if (client.links.active()) client.links.paint(dst.cr, &client.renderer, &client.term);
    c.cairo_surface_flush(c.cairo_get_target(dst.cr));
    if (c.cairo_status(dst.cr) != c.CAIRO_STATUS_SUCCESS) return error.RenderFailed;
    dst.pending.clear();
    dst.busy = true;
    const surface = client.surface;
    c.wl_surface_attach(surface, dst.handle, 0, 0);
    if (changes.all) {
        c.wl_surface_damage(surface, 0, 0, client.window.width, client.window.height);
    } else {
        const origin = client.renderer.origin;
        const cell = client.term.size;
        var y = changes.first;
        while (y < changes.end) {
            const span = changes.spans[y];
            const start = y;
            y += 1;
            if (span.empty()) continue;
            while (y < changes.end and std.meta.eql(span, changes.spans[y])) y += 1;
            c.wl_surface_damage(surface, origin.x + @as(i32, @intCast(span.left * cell.width)), origin.y + @as(i32, @intCast(start * cell.height)), @intCast((span.right - span.left) * cell.width), @intCast((y - start) * cell.height));
        }
    }
    try client.window.commit(client);
}
