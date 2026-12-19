const std = @import("std");
const c = @import("c");
const Client = @import("client.zig");
const Pointer = @This();

client: *Client = undefined,
device: ?*c.struct_wl_pointer = null,
theme: ?*c.struct_wl_cursor_theme = null,
surface: ?*c.struct_wl_surface = null,
x: i32 = 0,
y: i32 = 0,
buttons: u3 = 0,
reported: u3 = 0,
last_click: ?[2]i32 = null,
last_time: u32 = 0,
clicks: u2 = 0,
pixels: f64 = 0,
steps: ?f64 = null,
fraction: f64 = 0,

pub fn capability(self: *Pointer, client: *Client, present: bool) void {
    if (present == (self.device != null)) return;
    if (!present) return self.deinit();
    self.client = client;
    self.device = c.wl_seat_get_pointer(client.window.seat) orelse return client.fail(error.OutOfMemory);
    if (c.wl_pointer_add_listener(self.device, &listener, self) != 0) return client.fail(error.PointerListener);
}

pub fn deinit(self: *Pointer) void {
    if (self.surface) |surface| c.wl_surface_destroy(surface);
    if (self.theme) |theme| c.wl_cursor_theme_destroy(theme);
    if (self.device) |device| {
        if (c.wl_pointer_get_version(device) >= 3) c.wl_pointer_release(device) else c.wl_pointer_destroy(device);
    }
    self.* = .{};
}

pub fn coords(self: *const Pointer, pixels: bool) [2]usize {
    const g = &self.client.term.screen().cells;
    const origin = self.client.renderer.origin;
    const cell = self.client.term.size;
    const x = @min(@as(usize, @intCast(@max(0, self.x - origin.x))), g.cols * cell.width - 1);
    const y = @min(@as(usize, @intCast(@max(0, self.y - origin.y))), g.rows * cell.height - 1);
    return if (pixels) .{ x, y } else .{ x / cell.width, y / cell.height };
}

fn position(self: *Pointer, x: c.wl_fixed_t, y: c.wl_fixed_t) void {
    self.x = @divFloor(x, 256);
    self.y = @divFloor(y, 256);
}

fn from(data: ?*anyopaque) *Pointer {
    return @ptrCast(@alignCast(data.?));
}

const listener = c.struct_wl_pointer_listener{
    .enter = enter,
    .leave = leave,
    .motion = motion,
    .button = button,
    .axis = axis,
    .frame = frame,
    .axis_discrete = discrete,
    .axis_source = source,
    .axis_stop = stop,
    .axis_value120 = value120,
};
fn enter(data: ?*anyopaque, device: ?*c.struct_wl_pointer, serial: u32, surface: ?*c.struct_wl_surface, x: i32, y: i32) callconv(.c) void {
    const self = from(data);
    if (surface != self.client.surface) return;
    self.position(x, y);
    const win = &self.client.window;
    if (self.surface == null) self.surface = c.wl_compositor_create_surface(win.compositor) orelse return;
    if (self.theme == null) {
        const size = c.getenv("XCURSOR_SIZE");
        const px = if (size != null) std.fmt.parseInt(i32, std.mem.span(size), 10) catch 24 else 24;
        self.theme = c.wl_cursor_theme_load(c.getenv("XCURSOR_THEME"), std.math.clamp(px, 8, 256), win.shm) orelse return;
    }
    const cursor = c.wl_cursor_theme_get_cursor(self.theme, "text") orelse c.wl_cursor_theme_get_cursor(self.theme, "xterm") orelse return;
    if (cursor.*.image_count == 0) return;
    const image = cursor.*.images[0];
    const buffer = c.wl_cursor_image_get_buffer(image) orelse return;
    c.wl_pointer_set_cursor(device, serial, self.surface, @intCast(image.*.hotspot_x), @intCast(image.*.hotspot_y));
    c.wl_surface_attach(self.surface, buffer, 0, 0);
    c.wl_surface_damage(self.surface, 0, 0, @intCast(image.*.width), @intCast(image.*.height));
    c.wl_surface_commit(self.surface);
}
fn leave(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: ?*c.struct_wl_surface) callconv(.c) void {
    const self = from(data);
    self.last_click = null;
    self.client.last_motion = null;
    self.fraction = 0;
    self.buttons = 0;
    self.reported = 0;
}
fn motion(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, x: i32, y: i32) callconv(.c) void {
    const self = from(data);
    self.position(x, y);
    self.client.motion(if (self.buttons == 0) 3 else @ctz(self.buttons));
}
fn button(data: ?*anyopaque, _: ?*c.struct_wl_pointer, serial: u32, time: u32, code: u32, state: u32) callconv(.c) void {
    const self = from(data);
    const client = self.client;
    client.seat_serial = serial;
    const index: u2 = switch (code) {
        c.BTN_LEFT => 0,
        c.BTN_MIDDLE => 1,
        c.BTN_RIGHT => 2,
        else => return,
    };
    const mask = @as(u3, 1) << index;
    const release = state == c.WL_POINTER_BUTTON_STATE_RELEASED;
    if (!release and self.windowAction(index, serial)) return;
    if (release) {
        if (self.buttons & mask == 0) return;
        self.buttons &= ~mask;
    } else {
        self.buttons |= mask;
        if (index == 0) {
            const close = if (self.last_click) |pos| @abs(self.x - pos[0]) <= 4 and @abs(self.y - pos[1]) <= 4 else false;
            self.clicks = if (close and time -% self.last_time <= 400 and self.clicks < 3) self.clicks + 1 else 1;
            self.last_time = time;
            self.last_click = .{ self.x, self.y };
        } else self.last_click = null;
    }
    client.button(index, release, self.clicks);
}

// On a compositor without server decorations keep a narrow resize border and
// let the remaining top margin act as a title bar, outside the text grid.
fn windowAction(self: *Pointer, index: u2, serial: u32) bool {
    const w = &self.client.window;
    const edge_x: u32 = if (self.x < 3) c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT else if (self.x >= w.width - 3) c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT else 0;
    const edge_y: u32 = if (self.y < 3) c.XDG_TOPLEVEL_RESIZE_EDGE_TOP else if (self.y >= w.height - 3) c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM else 0;
    if (index == 0 and edge_x | edge_y != 0) {
        c.xdg_toplevel_resize(w.toplevel, w.seat, serial, edge_x | edge_y);
    } else if (self.y < self.client.renderer.origin.y and index == 0) {
        c.xdg_toplevel_move(w.toplevel, w.seat, serial);
    } else if (self.y < self.client.renderer.origin.y and index == 2) {
        c.xdg_toplevel_show_window_menu(w.toplevel, w.seat, serial, self.x, self.y);
    } else return false;
    return true;
}
fn axis(data: ?*anyopaque, device: ?*c.struct_wl_pointer, _: u32, direction: u32, value: i32) callconv(.c) void {
    if (direction != c.WL_POINTER_AXIS_VERTICAL_SCROLL) return;
    const self = from(data);
    self.pixels += @as(f64, @floatFromInt(value)) / (256 * 10);
    if (c.wl_pointer_get_version(device) < 5) frame(data, device);
}
fn discrete(data: ?*anyopaque, _: ?*c.struct_wl_pointer, direction: u32, value: i32) callconv(.c) void {
    if (direction == c.WL_POINTER_AXIS_VERTICAL_SCROLL) from(data).steps = @floatFromInt(value);
}
fn value120(data: ?*anyopaque, _: ?*c.struct_wl_pointer, direction: u32, value: i32) callconv(.c) void {
    if (direction == c.WL_POINTER_AXIS_VERTICAL_SCROLL) from(data).steps = @as(f64, @floatFromInt(value)) / 120;
}
fn source(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32) callconv(.c) void {}
fn stop(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, direction: u32) callconv(.c) void {
    if (direction == c.WL_POINTER_AXIS_VERTICAL_SCROLL) from(data).fraction = 0;
}
fn frame(data: ?*anyopaque, _: ?*c.struct_wl_pointer) callconv(.c) void {
    const self = from(data);
    const delta = self.steps orelse self.pixels;
    if (delta == 0) return;
    self.pixels = 0;
    self.steps = null;
    self.fraction += delta;
    const count: usize = @intFromFloat(@min(32, @abs(self.fraction)));
    if (count != 0) self.client.scroll(self.fraction < 0, count);
    self.fraction = @rem(self.fraction, 1);
}
