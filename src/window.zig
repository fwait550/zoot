const std = @import("std");
const c = @import("c");
const Client = @import("client.zig");
const Window = @This();
const alloc = std.heap.c_allocator;

const Output = struct {
    name: u32,
    proxy: *c.struct_wl_output,
    scale: i32 = 1,
    hz: i32 = 0,
    entered: bool = false,
};

display: *c.struct_wl_display,
registry: *c.struct_wl_registry,
compositor: ?*c.struct_wl_compositor = null,
shm: ?*c.struct_wl_shm = null,
wm: ?*c.struct_xdg_wm_base = null,
seat: ?*c.struct_wl_seat = null,
seat_name: u32 = 0,
data_manager: ?*c.struct_wl_data_device_manager = null,
primary_manager: ?*c.struct_zwp_primary_selection_device_manager_v1 = null,
input_manager: ?*c.struct_zwp_text_input_manager_v3 = null,
decorations: ?*c.struct_zxdg_decoration_manager_v1 = null,
viewporter: ?*c.struct_wp_viewporter = null,
fractional_manager: ?*c.struct_wp_fractional_scale_manager_v1 = null,
system_bell: ?*c.struct_xdg_system_bell_v1 = null,
outputs: std.ArrayList(Output) = .empty,
surface: ?*c.struct_wl_surface = null,
xdg: ?*c.struct_xdg_surface = null,
toplevel: ?*c.struct_xdg_toplevel = null,
decoration: ?*c.struct_zxdg_toplevel_decoration_v1 = null,
viewport: ?*c.struct_wp_viewport = null,
fractional: ?*c.struct_wp_fractional_scale_v1 = null,
frame: ?*c.struct_wl_callback = null,
width: i32,
height: i32,
next_width: i32 = 0,
next_height: i32 = 0,
configured: bool = false,
scale: i32 = 120,
preferred: i32 = 0,
refresh_us: i64 = 16_667,

fn from(data: ?*anyopaque) *Client {
    return @ptrCast(@alignCast(data.?));
}

pub fn connect(width: i32, height: i32) !Window {
    const display = c.wl_display_connect(null) orelse return error.WaylandConnection;
    errdefer c.wl_display_disconnect(display);
    return .{ .width = width, .height = height, .display = display, .registry = c.wl_display_get_registry(display) orelse return error.WaylandRegistry };
}

pub fn open(self: *Window, client: *Client) !void {
    if (c.wl_registry_add_listener(self.registry, &registry_listener, client) != 0 or c.wl_display_roundtrip(self.display) < 0) return error.WaylandRegistry;
    if (self.shm == null or self.wm == null or self.compositor == null) return error.MissingWaylandGlobals;
    const surface = c.wl_compositor_create_surface(self.compositor) orelse return error.CreateWindow;
    self.surface = surface;
    client.surface = surface;
    if (c.wl_surface_add_listener(surface, &surface_listener, client) != 0) return error.SurfaceListener;
    if (self.viewporter != null and self.fractional_manager != null) {
        self.viewport = c.wp_viewporter_get_viewport(self.viewporter, surface) orelse return error.CreateViewport;
        self.fractional = c.wp_fractional_scale_manager_v1_get_fractional_scale(self.fractional_manager, surface) orelse return error.CreateViewport;
        if (c.wp_fractional_scale_v1_add_listener(self.fractional, &fractional_listener, client) != 0) return error.ScaleListener;
    }
    self.xdg = c.xdg_wm_base_get_xdg_surface(self.wm, surface) orelse return error.CreateWindow;
    if (c.xdg_surface_add_listener(self.xdg, &xdg_listener, client) != 0) return error.SurfaceListener;
    self.toplevel = c.xdg_surface_get_toplevel(self.xdg) orelse return error.CreateWindow;
    if (c.xdg_toplevel_add_listener(self.toplevel, &top_listener, client) != 0) return error.SurfaceListener;
    c.xdg_toplevel_set_app_id(self.toplevel, "zoot");
    c.xdg_toplevel_set_title(self.toplevel, client.options.title.ptr);
    c.xdg_toplevel_set_min_size(self.toplevel, 32, 40);
    if (self.decorations) |manager| {
        self.decoration = c.zxdg_decoration_manager_v1_get_toplevel_decoration(manager, self.toplevel) orelse return error.CreateDecoration;
        if (c.zxdg_toplevel_decoration_v1_add_listener(self.decoration, &decoration_listener, null) != 0) return error.DecorationListener;
        c.zxdg_toplevel_decoration_v1_set_mode(self.decoration, c.ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
    }
    switch (client.options.state) {
        .maximized => c.xdg_toplevel_set_maximized(self.toplevel),
        .fullscreen => c.xdg_toplevel_set_fullscreen(self.toplevel, null),
        .normal => {},
    }
    if (self.seat != null) try client.attachSeat();
    c.wl_surface_commit(surface);
    // Wait for the compositor's chosen size before giving a PTY to the child.
    while (!self.configured and !client.closed) {
        if (c.wl_display_dispatch(self.display) < 0) return error.WaylandConnection;
    }
}

pub fn deinit(self: *Window) void {
    // Release children before their factories and the registry.
    const surfaces = .{ self.frame, self.decoration, self.toplevel, self.xdg, self.fractional, self.viewport, self.surface };
    const globals = .{ self.system_bell, self.fractional_manager, self.viewporter, self.decorations, self.input_manager, self.primary_manager, self.data_manager, self.seat };
    inline for (surfaces ++ globals) |handle| if (handle) |proxy| proxy.destroy();
    for (self.outputs.items) |o| c.wl_output_destroy(o.proxy);
    self.outputs.deinit(alloc);
    inline for (.{ self.wm, self.shm, self.compositor }) |handle| if (handle) |proxy| proxy.destroy();
    c.wl_registry_destroy(self.registry);
    c.wl_display_disconnect(self.display);
}

pub fn pixels(self: *const Window, logical: i32) i32 {
    return @intCast(@divTrunc(@as(i64, logical) * self.scale + 60, 120));
}

pub fn commit(self: *Window, client: *Client) !void {
    const surface = client.surface;
    if (self.viewport) |vp| {
        c.wp_viewport_set_destination(vp, self.width, self.height);
    } else if (c.wl_surface_get_version(surface) >= 3) c.wl_surface_set_buffer_scale(surface, @divExact(self.scale, 120));
    self.frame = c.wl_surface_frame(surface) orelse return error.FrameCallback;
    if (c.wl_callback_add_listener(self.frame, &frame_listener, client) != 0) return error.FrameCallback;
    c.wl_surface_commit(surface);
}

const frame_listener = c.struct_wl_callback_listener{ .done = frameDone };
fn frameDone(data: ?*anyopaque, callback: ?*c.struct_wl_callback, _: u32) callconv(.c) void {
    const client = from(data);
    c.wl_callback_destroy(callback);
    client.window.frame = null;
    if (client.needs_draw) client.redraw();
}

const registry_listener = c.struct_wl_registry_listener{ .global = global, .global_remove = remove };
fn global(data: ?*anyopaque, registry: ?*c.struct_wl_registry, name: u32, interface: [*c]const u8, version: u32) callconv(.c) void {
    const client = from(data);
    const w = &client.window;
    const kind = std.mem.span(interface);
    // Bind only event versions implemented by the corresponding listeners.
    inline for (.{
        .{ "wl_compositor", &w.compositor, 6 },                .{ "wl_shm", &w.shm, 1 },
        .{ "wl_seat", &w.seat, 8 },                            .{ "xdg_wm_base", &w.wm, 2 },
        .{ "wl_data_device_manager", &w.data_manager, 3 },     .{ "zwp_primary_selection_device_manager_v1", &w.primary_manager, 1 },
        .{ "zwp_text_input_manager_v3", &w.input_manager, 1 }, .{ "zxdg_decoration_manager_v1", &w.decorations, 1 },
        .{ "wp_viewporter", &w.viewporter, 1 },                .{ "wp_fractional_scale_manager_v1", &w.fractional_manager, 1 },
        .{ "xdg_system_bell_v1", &w.system_bell, 1 },
    }) |spec| {
        if (spec[1].* == null and std.mem.eql(u8, kind, spec[0])) {
            const desc = &@field(c, spec[0] ++ "_interface");
            spec[1].* = @ptrCast(c.wl_registry_bind(registry, name, desc, @min(version, spec[2])) orelse return client.fail(error.BindGlobal));
            if (comptime std.mem.eql(u8, spec[0], "wl_seat")) {
                w.seat_name = name;
                if (w.surface != null) client.attachSeat() catch |err| client.fail(err);
            } else if (comptime std.mem.eql(u8, spec[0], "xdg_wm_base")) {
                if (c.xdg_wm_base_add_listener(w.wm, &wm_listener, null) != 0) client.fail(error.WmListener);
            }
            return;
        }
    }
    if (std.mem.eql(u8, kind, "wl_output")) {
        const out: *c.struct_wl_output = @ptrCast(c.wl_registry_bind(registry, name, &c.wl_output_interface, @min(version, 2)) orelse return client.fail(error.BindOutput));
        w.outputs.append(alloc, .{ .name = name, .proxy = out }) catch |err| {
            c.wl_output_destroy(out);
            return client.fail(err);
        };
        if (c.wl_output_add_listener(out, &output_listener, client) != 0) client.fail(error.OutputListener);
    }
}
fn remove(data: ?*anyopaque, _: ?*c.struct_wl_registry, name: u32) callconv(.c) void {
    const client = from(data);
    const w = &client.window;
    if (w.seat != null and w.seat_name == name) {
        client.detachSeat();
        c.wl_seat_destroy(w.seat);
        w.seat = null;
    }
    for (w.outputs.items, 0..) |out, i| if (out.name == name) {
        c.wl_output_destroy(out.proxy);
        _ = w.outputs.swapRemove(i);
        updateScale(client);
        break;
    };
}

const wm_listener = c.struct_xdg_wm_base_listener{ .ping = ping };
fn ping(_: ?*anyopaque, wm: ?*c.struct_xdg_wm_base, serial: u32) callconv(.c) void {
    c.xdg_wm_base_pong(wm, serial);
}
const top_listener = c.struct_xdg_toplevel_listener{ .configure = proposed, .close = close };
fn proposed(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel, width: i32, height: i32, _: [*c]c.struct_wl_array) callconv(.c) void {
    const w = &from(data).window;
    w.next_width = width;
    w.next_height = height;
}
fn close(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel) callconv(.c) void {
    from(data).closed = true;
}
const decoration_listener = c.struct_zxdg_toplevel_decoration_v1_listener{ .configure = decorated };
fn decorated(_: ?*anyopaque, _: ?*c.struct_zxdg_toplevel_decoration_v1, _: u32) callconv(.c) void {}
const xdg_listener = c.struct_xdg_surface_listener{ .configure = configure };
fn configure(data: ?*anyopaque, xdg: ?*c.struct_xdg_surface, serial: u32) callconv(.c) void {
    const client = from(data);
    const w = &client.window;
    c.xdg_surface_ack_configure(xdg, serial);
    const width = if (w.next_width > 0) w.next_width else w.width;
    const height = if (w.next_height > 0) w.next_height else w.height;
    const changed = !w.configured or width != w.width or height != w.height;
    w.configured = true;
    w.width = width;
    w.height = height;
    if (changed) client.resize();
}

const output_listener = c.struct_wl_output_listener{ .geometry = geometry, .mode = mode, .scale = outputScale, .done = done };
fn geometry(_: ?*anyopaque, _: ?*c.struct_wl_output, _: i32, _: i32, _: i32, _: i32, _: i32, _: [*c]const u8, _: [*c]const u8, _: i32) callconv(.c) void {}
fn mode(data: ?*anyopaque, out: ?*c.struct_wl_output, flags: u32, _: i32, _: i32, mhz: i32) callconv(.c) void {
    if (flags & c.WL_OUTPUT_MODE_CURRENT == 0) return;
    for (from(data).window.outputs.items) |*o| if (o.proxy == out) {
        o.hz = mhz;
    };
}
fn outputScale(data: ?*anyopaque, out: ?*c.struct_wl_output, factor: i32) callconv(.c) void {
    for (from(data).window.outputs.items) |*o| if (o.proxy == out) {
        o.scale = factor;
    };
}
fn done(data: ?*anyopaque, _: ?*c.struct_wl_output) callconv(.c) void {
    updateScale(from(data));
}
const surface_listener = c.struct_wl_surface_listener{ .enter = enter, .leave = leave, .preferred_buffer_scale = preferredScale, .preferred_buffer_transform = transform };
fn enter(data: ?*anyopaque, _: ?*c.struct_wl_surface, out: ?*c.struct_wl_output) callconv(.c) void {
    for (from(data).window.outputs.items) |*o| if (o.proxy == out) {
        o.entered = true;
    };
    updateScale(from(data));
}
fn leave(data: ?*anyopaque, _: ?*c.struct_wl_surface, out: ?*c.struct_wl_output) callconv(.c) void {
    for (from(data).window.outputs.items) |*o| if (o.proxy == out) {
        o.entered = false;
    };
    updateScale(from(data));
}
fn transform(_: ?*anyopaque, _: ?*c.struct_wl_surface, _: u32) callconv(.c) void {}
fn preferredScale(data: ?*anyopaque, _: ?*c.struct_wl_surface, factor: i32) callconv(.c) void {
    const client = from(data);
    if (client.window.fractional != null) return;
    client.window.preferred = factor * 120;
    updateScale(client);
}
const fractional_listener = c.struct_wp_fractional_scale_v1_listener{ .preferred_scale = fractionalScale };
fn fractionalScale(data: ?*anyopaque, _: ?*c.struct_wp_fractional_scale_v1, scale: u32) callconv(.c) void {
    const client = from(data);
    client.window.preferred = @intCast(scale);
    updateScale(client);
}
fn updateScale(client: *Client) void {
    const w = &client.window;
    var scale: i32 = 1;
    var mhz: i32 = 0;
    for (w.outputs.items) |o| if (o.entered) {
        scale = @max(scale, o.scale);
        mhz = @max(mhz, o.hz);
    };
    w.refresh_us = if (mhz > 0) @divTrunc(1_000_000_000, mhz) else 16_667;
    const next = if (w.preferred > 0) w.preferred else scale * 120;
    if (next != w.scale and w.surface != null and c.wl_surface_get_version(w.surface) >= 3) {
        w.scale = next;
        if (w.configured) client.invalidate();
    }
}
