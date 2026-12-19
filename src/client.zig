const std = @import("std");
const c = @import("c");
const zoot = @import("zoot");
const Pty = @import("pty.zig");
const Renderer = @import("render.zig");
const input = @import("input.zig");
const Selection = @import("selection.zig");
const Config = @import("config.zig");
const Cursor = @import("cursor.zig");
const Window = @import("window.zig");
const Keyboard = @import("keyboard.zig");
const Pointer = @import("pointer.zig");
const Clipboard = @import("clipboard.zig");
const Buffers = @import("buffers.zig");
const Links = @import("links.zig");
const Client = @This();

pub const Options = struct {
    cols: usize = 90,
    rows: usize = 28,
    title: [:0]const u8 = "zoot",
    config: Config = .{},
    command: []const [:0]const u8 = &.{},
    hold: bool = false,
    state: enum { normal, maximized, fullscreen } = .normal,
};

options: Options,
window: Window,
surface: *c.struct_wl_surface = undefined,
buffers: Buffers = .{},
keyboard: Keyboard = .{},
pointer: Pointer = .{},
clipboard: Clipboard = .{},
seat_serial: u32 = 0,
renderer: Renderer,
cursor_state: Cursor = .{},
term: zoot.Terminal,
pty: ?Pty = null,
read_watch: c_uint = 0,
write_watch: c_uint = 0,
child_watch: c_uint = 0,
display_watch: c_uint = 0,
flush_watch: c_uint = 0,
frame_timer: c_uint = 0,
timer_due_us: i64 = 0,
next_frame_us: i64 = 0,
sync_timer: c_uint = 0,
status: u8 = 0,
closed: bool = false,
focused: bool = false,
needs_draw: bool = false,
waiting_buffer: bool = false,
selection: ?Selection = null,
drag_start: ?Selection.Point = null,
selected_text: ?*c.GBytes = null,
last_motion: ?[2]usize = null,
links: Links = .{},
frozen: ?struct { grid: zoot.grid.Grid, offset: usize, pushed: usize, alt: bool } = null,

fn client(data: ?*anyopaque) *Client {
    return @ptrCast(@alignCast(data.?));
}

pub fn run(alloc: std.mem.Allocator, options: Options, env: [*c][*c]u8) !u8 {
    var self: Client = .{ .options = options, .window = undefined, .renderer = Renderer.init(options.config.font), .term = undefined };
    defer self.renderer.deinit();
    const size = self.renderer.size;
    self.term = try zoot.Terminal.init(alloc, options.cols, options.rows, size, options.config.appearance);
    defer self.term.deinit();
    self.term.on_clipboard = Clipboard.packet;
    self.window = try Window.connect(@intCast(options.cols * size.width + 2 * Renderer.padding), @intCast(options.rows * size.height + 2 * Renderer.padding));
    defer self.window.deinit();
    defer {
        self.closed = true;
        self.detachSeat();
        self.buffers.deinit();
        self.clearSelection();
        self.links.clear(alloc);
        for ([_]c_uint{ self.display_watch, self.flush_watch, self.read_watch, self.write_watch, self.child_watch, self.frame_timer, self.sync_timer }) |source| {
            if (source != 0) _ = c.g_source_remove(source);
        }
        if (self.pty) |*pty| pty.close();
    }
    try self.window.open(&self);
    if (self.closed) return self.status;
    self.pty = try Pty.spawn(alloc, options.command, env, &self.term);
    self.child_watch = c.g_child_watch_add(self.pty.?.pid, childExited, &self);
    self.read_watch = c.g_unix_fd_add(self.pty.?.fd, c.G_IO_IN | c.G_IO_HUP | c.G_IO_ERR, readable, &self);
    const display = self.window.display;
    const fd = c.wl_display_get_fd(display);
    self.display_watch = c.g_unix_fd_add(fd, c.G_IO_IN | c.G_IO_ERR | c.G_IO_HUP, dispatch, &self);
    // Only this main context ever reads the Wayland socket. Flush requests
    // from all sources (including clipboard and IME) before sleeping.
    while (!self.closed) {
        if (self.needs_draw) try self.render();
        if (c.wl_display_flush(display) < 0) {
            if (c.__errno_location().* != c.EAGAIN) return error.WaylandConnection;
            if (self.flush_watch == 0) self.flush_watch = c.g_unix_fd_add(fd, c.G_IO_OUT, flushReady, &self);
        }
        _ = c.g_main_context_iteration(null, 1);
    }
    return self.status;
}

fn dispatch(_: i32, events: c.GIOCondition, data: ?*anyopaque) callconv(.c) c_int {
    const self = client(data);
    if (events & (c.G_IO_HUP | c.G_IO_ERR) != 0 or c.wl_display_dispatch(self.window.display) < 0) {
        self.display_watch = 0;
        self.fail(error.WaylandConnection);
        return 0;
    }
    return 1;
}
fn flushReady(_: i32, _: c.GIOCondition, data: ?*anyopaque) callconv(.c) c_int {
    client(data).flush_watch = 0;
    return 0;
}

pub fn attachSeat(self: *Client) !void {
    const seat = self.window.seat.?;
    try self.keyboard.attach(self, seat, self.window.input_manager);
    try self.clipboard.attach(self, seat, self.window.data_manager, self.window.primary_manager);
    if (c.wl_seat_add_listener(seat, &seat_listener, self) != 0) return error.SeatListener;
}

pub fn detachSeat(self: *Client) void {
    self.pointer.deinit();
    self.keyboard.deinit();
    self.clipboard.deinit();
}
const seat_listener = c.struct_wl_seat_listener{ .capabilities = capabilities, .name = seatName };
fn capabilities(data: ?*anyopaque, _: ?*c.struct_wl_seat, caps: u32) callconv(.c) void {
    const self = client(data);
    self.keyboard.capability(caps & c.WL_SEAT_CAPABILITY_KEYBOARD != 0);
    self.pointer.capability(self, caps & c.WL_SEAT_CAPABILITY_POINTER != 0);
}
fn seatName(_: ?*anyopaque, _: ?*c.struct_wl_seat, _: [*c]const u8) callconv(.c) void {}

pub fn fail(self: *Client, err: anyerror) void {
    std.log.err("terminal: {s}", .{@errorName(err)});
    self.status = 1;
    self.closed = true;
}

pub fn bell(self: *Client) void {
    if (self.window.system_bell) |system| c.xdg_system_bell_v1_ring(system, self.surface);
}

fn childExited(_: c.GPid, status: c_int, data: ?*anyopaque) callconv(.c) void {
    const self = client(data);
    self.child_watch = 0;
    self.pty.?.pid = 0;
    const sig = status & 0x7f;
    self.status = @intCast(if (sig != 0) 128 + sig else (status >> 8) & 0xff);
    if (!self.options.hold) {
        self.closed = true;
    } else {
        self.term.screen().caret.visible = false;
        self.term.modes.synchronized = false;
        self.redraw();
    }
}

fn readable(_: c_int, _: c.GIOCondition, data: ?*anyopaque) callconv(.c) c_int {
    const self = client(data);
    const result = self.readPty() catch |err| {
        self.fail(err);
        self.read_watch = 0;
        return 0;
    };
    if (result == .closed) {
        self.read_watch = 0;
        return 0;
    }
    return 1;
}

fn readPty(self: *Client) !Pty.ReadResult {
    const g = &self.term.screen().cells;
    const pushed = g.pushed;
    const alt = self.term.using_alt;
    // Pin at most one viewport, only if new output would race a drag or a
    // label. Continue servicing PTY reads, replies and scrollback normally.
    const top = -@as(isize, @intCast(self.term.view));
    const bottom = top + @as(isize, @intCast(g.rows));
    const visible_drag = if (self.drag_start) |anchor| anchor.y >= top and anchor.y < bottom and
        (self.selection == null or (self.selection.?.end.y >= top and self.selection.?.end.y < bottom)) else false;
    if (self.frozen == null and (visible_drag or self.links.active())) {
        self.frozen = .{ .grid = try g.snapshot(self.term.view), .offset = self.term.view, .pushed = pushed, .alt = alt };
        self.shiftSelection(@intCast(self.term.view));
    }
    const result = try self.pty.?.read(&self.term);
    if (self.term.title_dirty) {
        const title = if (self.term.title[0] != 0) self.term.title[0..].ptr else self.options.title.ptr;
        c.xdg_toplevel_set_title(self.window.toplevel, title);
        self.term.title_dirty = false;
    }
    if (self.term.bell) {
        self.bell();
        self.term.bell = false;
    }
    if (self.child_watch == 0) self.term.screen().caret.visible = false;
    self.flush();
    if (self.frozen == null) {
        self.followOutput(alt, pushed, 0);
        self.redraw();
    }
    return result;
}

fn shiftSelection(self: *Client, shift: isize) void {
    if (self.drag_start) |*anchor| anchor.y += shift;
    if (self.selection) |*sel| {
        sel.anchor.y += shift;
        sel.end.y += shift;
    }
}
fn followOutput(self: *Client, alt: bool, pushed: usize, offset: usize) void {
    if (self.selection == null and self.drag_start == null) return;
    const g = &self.term.screen().cells;
    if (alt != self.term.using_alt or pushed > g.pushed) {
        self.selection = null;
        self.drag_start = null;
        return;
    }
    self.shiftSelection(-@as(isize, @intCast(g.pushed - pushed + offset)));
    const oldest = -@as(isize, @intCast(g.history));
    if (self.drag_start) |*anchor| anchor.y = @max(oldest, anchor.y);
    const sel = self.selection orelse return;
    if (@min(sel.anchor.y, sel.end.y) < oldest) {
        self.selection = null;
        return;
    }
    const text = self.selected_text orelse return;
    // Don't highlight replacement text after a progress bar or TUI rewrites
    // the selected range. The original remains available for Ctrl+Shift+C.
    var y = @max(0, @min(sel.anchor.y, sel.end.y));
    while (y <= @max(sel.anchor.y, sel.end.y)) : (y += 1) {
        const range = sel.span(y, g.cols).?;
        const line = g.row(y);
        if (line.dirty_start < range.end and line.dirty_end > range.start) {
            if (!sel.matches(g, Clipboard.contents(text))) self.selection = null;
            break;
        }
    }
}
fn thaw(self: *Client) void {
    if (self.frozen) |*f| {
        self.followOutput(f.alt, f.pushed, f.offset);
        f.grid.deinit();
        self.frozen = null;
        self.term.screen().cells.dirty_all = true;
        self.redraw();
    }
}
fn clearSelection(self: *Client) void {
    self.drag_start = null;
    self.selection = null;
    if (self.selected_text) |text| c.g_bytes_unref(text);
    self.selected_text = null;
    self.thaw();
}

pub fn flush(self: *Client) void {
    const pty = if (self.pty) |*pty| pty else return;
    if (self.write_watch != 0) return;
    // Yield between batches even if the application drains the PTY immediately.
    if (self.clipboard.reply.bytes != null) self.clipboard.fill(&self.term) catch |err| return self.fail(err);
    if (self.term.replies.items.len == 0) return;
    const finished = pty.flush(&self.term) catch |err| return self.fail(err);
    if (!finished or self.clipboard.reply.bytes != null)
        self.write_watch = c.g_unix_fd_add(pty.fd, c.G_IO_OUT, writable, self);
}
fn writable(_: c_int, _: c.GIOCondition, data: ?*anyopaque) callconv(.c) c_int {
    const self = client(data);
    self.write_watch = 0;
    self.flush();
    return 0;
}
fn send(self: *Client, text: []const u8) void {
    if (text.len == 0 or self.child_watch == 0) return;
    self.term.replies.appendSlice(self.term.alloc, text) catch |err| return self.fail(err);
    self.flush();
}
pub fn typeText(self: *Client, text: []const u8) void {
    if (text.len == 0 or self.links.active()) return;
    self.toBottom();
    self.send(text);
}
fn toBottom(self: *Client) void {
    if (self.term.view != 0 or self.selection != null or self.selected_text != null or self.drag_start != null) {
        self.term.view = 0;
        self.clearSelection();
        self.redraw();
    }
}

pub fn resize(self: *Client) void {
    const size = self.renderer.size;
    const viewport = Renderer.Viewport.fit(self.window.width, self.window.height, size);
    self.renderer.origin = viewport.origin;
    const g = &self.term.screen().cells;
    if (g.cols != viewport.cols or g.rows != viewport.rows or !std.meta.eql(size, self.term.size)) {
        self.clearSelection();
        self.links.clear(self.term.alloc);
        self.term.resize(viewport.cols, viewport.rows, size) catch |err| return self.fail(err);
        self.cursor_state = .{};
        if (self.pty) |*pty| pty.resize(&self.term);
        self.flush();
    }
    self.invalidate();
}
pub fn invalidate(self: *Client) void {
    self.buffers.deinit();
    self.term.screen().cells.dirty_all = true;
    if (self.frozen) |*f| f.grid.dirty_all = true;
    self.redraw();
}

pub fn redraw(self: *Client) void {
    if (!self.closed) self.needs_draw = true;
}
fn syncExpired(data: ?*anyopaque) callconv(.c) c_int {
    const self = client(data);
    self.sync_timer = 0;
    self.term.modes.synchronized = false;
    self.redraw();
    return 0;
}
fn wakeAt(self: *Client, due_us: i64) void {
    if (self.frame_timer != 0) {
        if (self.timer_due_us <= due_us) return;
        _ = c.g_source_remove(self.frame_timer);
    }
    self.timer_due_us = due_us;
    const ms = @max(1, @divTrunc(due_us - c.g_get_monotonic_time() + 999, 1000));
    self.frame_timer = c.g_timeout_add(@intCast(ms), frameReady, self);
}
fn frameReady(data: ?*anyopaque) callconv(.c) c_int {
    const self = client(data);
    self.frame_timer = 0;
    self.redraw();
    return 0;
}

fn render(self: *Client) !void {
    if (self.term.modes.synchronized and self.frozen == null) {
        if (self.sync_timer == 0) self.sync_timer = c.g_timeout_add(150, syncExpired, self);
        return;
    }
    if (self.sync_timer != 0) {
        _ = c.g_source_remove(self.sync_timer);
        self.sync_timer = 0;
    }
    if (!self.window.configured or self.window.frame != null) return;
    self.waiting_buffer = !self.buffers.available();
    if (self.waiting_buffer) return;
    const start = c.g_get_monotonic_time();
    if (start + 1000 < self.next_frame_us) return self.wakeAt(self.next_frame_us);
    self.needs_draw = false;
    if (self.frame_timer != 0) {
        _ = c.g_source_remove(self.frame_timer);
        self.frame_timer = 0;
    }
    const s = self.term.screen();
    const view = self.term.view;
    // No event callbacks run while drawing. Borrow the frozen grid for this
    // frame only; the live grid is always back in place before dispatch.
    if (self.frozen) |*f| {
        std.mem.swap(zoot.grid.Grid, &s.cells, &f.grid);
        self.term.view = 0;
    }
    defer if (self.frozen) |*f| {
        std.mem.swap(zoot.grid.Grid, &s.cells, &f.grid);
        self.term.view = view;
    };
    const now = @divTrunc(start, 1000);
    var wait = s.graphics.tick(now, &s.cells.dirty_all);
    const preedit = self.keyboard.preedit();
    const composing = preedit.len != 0;
    const caret = self.cursor_state.frame(&self.term, now, self.focused, composing or self.links.active() or self.frozen != null, self.options.config.cursor);
    var changes: Renderer.Damage = .{};
    const blinking = try self.renderer.update(&changes, &self.term, self.selection, caret, composing);
    if (changes.end != 0) {
        try self.buffers.present(self, &changes, caret, preedit);
        self.next_frame_us = start + self.window.refresh_us;
    }
    self.keyboard.cursorRect(self.renderer.origin.x + @as(i32, @intCast(s.cursor.x * self.term.size.width)), self.renderer.origin.y + @as(i32, @intCast(s.cursor.y * self.term.size.height)), @intCast(self.term.size.width), @intCast(self.term.size.height));
    if (caret.trail_wait != null) {
        self.wakeAt(self.next_frame_us);
    } else {
        if (caret.next(blinking)) |delay| wait = @min(wait orelse delay, delay);
        if (wait) |delay| self.wakeAt(start + @as(i64, delay) * 1000);
    }
}

pub fn focus(self: *Client, focused: bool) void {
    if (self.closed) return;
    self.focused = focused;
    if (!focused) self.clipboard.revoke();
    self.cursor_state = .{};
    if (self.term.modes.focus) self.send(if (focused) "\x1b[I" else "\x1b[O");
    self.redraw();
}
fn grid(self: *Client) *zoot.grid.Grid {
    return if (self.frozen) |*f| &f.grid else &self.term.screen().cells;
}
fn copy(self: *Client, primary: bool) void {
    if (self.selected_text == null) {
        const sel = self.selection orelse return;
        const bytes = sel.copy(std.heap.c_allocator, self.grid()) catch |err| return self.fail(err);
        if (bytes.len == 0) return;
        self.selected_text = c.g_bytes_new_take(bytes.ptr, bytes.len);
    }
    self.clipboard.copy(primary, self.selected_text.?);
}
pub fn pasted(self: *Client, bytes: []const u8) void {
    if (self.closed or self.child_watch == 0 or self.links.active()) return;
    if (bytes.len + self.term.replies.items.len > 8 * 1024 * 1024) return self.bell();
    self.toBottom();
    input.paste(self.term.alloc, &self.term.replies, bytes, self.term.modes.paste) catch |err| return self.fail(err);
    self.flush();
}
fn history(self: *Client, up: bool, count: usize) void {
    if (self.frozen != null) return;
    const g = &self.term.screen().cells;
    self.term.view = if (up) @min(self.term.view + count, g.history) else self.term.view -| count;
    self.redraw();
}
fn closeLinks(self: *Client) void {
    self.links.clear(self.term.alloc);
    self.thaw();
    self.term.screen().cells.dirty_all = true;
    self.redraw();
}
fn linkKey(self: *Client, key: u32, mods: input.Mods) void {
    const lower = c.xkb_keysym_to_lower(key);
    if (mods.ctrl and (lower == 'c' or lower == 'g' or lower == 'o')) return self.closeLinks();
    switch (self.links.key(key)) {
        .cancel => self.closeLinks(),
        .open => |url| {
            if (!Links.launch(url)) self.bell();
            self.closeLinks();
        },
        .stay => {
            self.grid().dirty_all = true;
            self.redraw();
        },
    }
}

fn showLinks(self: *Client) void {
    self.clearSelection();
    self.links.collect(&self.term) catch |err| return self.fail(err);
    if (!self.links.active()) self.bell();
    self.term.screen().cells.dirty_all = true;
    self.redraw();
}

/// Return null to forward the key, otherwise whether the local action repeats.
pub fn shortcut(self: *Client, key: u32, mods: input.Mods) ?bool {
    if (self.links.active()) {
        self.linkKey(key, mods);
        return false;
    }
    const action = self.options.config.shortcuts.match(key, mods) orelse {
        // A local application may otherwise try a text-only clipboard helper.
        // Keep Ctrl+V available to shells, editors and explicit key bindings.
        if (self.term.modes.paste_events and mods.code() == (input.Mods{ .ctrl = true }).code() and
            c.xkb_keysym_to_lower(key) == 'v' and self.options.config.shortcuts.defaultPaste() and self.clipboard.hasPng())
        {
            self.clipboard.paste(false);
            return false;
        }
        return null;
    };
    switch (action) {
        .copy => self.copy(false),
        .paste => self.clipboard.paste(false),
        .@"paste-primary" => self.clipboard.paste(true),
        .@"show-links" => self.showLinks(),
        .@"scroll-up", .@"scroll-down" => {
            self.history(action == .@"scroll-up", @max(1, self.term.screen().cells.rows -| 1));
            return true;
        },
        .@"zoom-in", .@"zoom-out", .@"zoom-reset" => {
            self.renderer.zoom(switch (action) {
                .@"zoom-in" => 1,
                .@"zoom-out" => -1,
                else => 0,
            });
            self.resize();
            return true;
        },
    }
    return false;
}

pub fn keyEvent(self: *Client, event: input.Event) bool {
    var buf: [64]u8 = undefined;
    const bytes = input.encode(&buf, event, self.term.modes, self.term.keyboardFlags());
    if (bytes.len == 0) return false;
    if (event.kind == .release) self.send(bytes) else self.typeText(bytes);
    return true;
}

fn point(self: *Client) Selection.Point {
    const xy = self.pointer.coords(false);
    const view = if (self.frozen != null) 0 else self.term.view;
    return .{ .x = xy[0], .y = @as(isize, @intCast(xy[1])) - @as(isize, @intCast(view)) };
}
fn reportMouse(self: *Client, btn: u8, release: bool) void {
    const xy = self.pointer.coords(self.term.modes.mouse_format == 1016);
    if (btn >= 32 and btn < 64 and self.last_motion != null and std.meta.eql(self.last_motion.?, xy)) return;
    self.last_motion = xy;
    var buf: [64]u8 = undefined;
    self.send(input.mouse(&buf, btn, release, xy[0], xy[1], self.keyboard.mods(), self.term.modes));
}

pub fn button(self: *Client, btn: u2, release: bool, clicks: u2) void {
    // Route the entire gesture to the owner of the press, even if Shift changes.
    const mask = @as(u3, 1) << btn;
    if (release and self.pointer.reported & mask != 0) {
        self.pointer.reported &= ~mask;
        return self.reportMouse(btn, true);
    }
    if (self.links.active()) return self.closeLinks();
    if (!release and self.term.modes.mouse != 0 and !self.keyboard.mods().shift and self.drag_start == null) {
        self.pointer.reported |= mask;
        return self.reportMouse(btn, false);
    }
    if (btn == 1 and !release) self.clipboard.paste(true);
    if (btn != 0) return;
    if (release) {
        self.drag_start = null;
        self.copy(true);
        self.thaw();
    } else {
        self.clearSelection();
        const pos = self.point();
        self.drag_start = pos;
        self.selection = switch (clicks) {
            2 => .word(self.grid(), pos),
            3 => .line(self.grid(), pos.y),
            else => null,
        };
    }
    self.redraw();
}
pub fn motion(self: *Client, btn: u8) void {
    if (self.links.active()) return;
    if (self.drag_start) |anchor| {
        const end = self.point();
        if (self.selection) |sel| if (std.meta.eql(sel.end, end)) return;
        if (self.selected_text) |text| c.g_bytes_unref(text);
        self.selected_text = null;
        self.selection = .{ .anchor = anchor, .end = end };
        self.redraw();
    } else if (self.term.modes.mouse >= 1002) {
        if (self.pointer.reported != 0) {
            self.reportMouse(32 + @as(u8, @ctz(self.pointer.reported)), false);
        } else if (btn == 3 and self.term.modes.mouse == 1003 and !self.keyboard.mods().shift) {
            self.reportMouse(35, false);
        }
    }
}
pub fn scroll(self: *Client, up: bool, count: usize) void {
    if (self.links.active()) return;
    if (self.term.modes.mouse != 0 and !self.keyboard.mods().shift) {
        for (0..count) |_| self.reportMouse(if (up) 64 else 65, false);
    } else if (self.term.using_alt and self.term.modes.alternate_scroll) {
        var buf: [64]u8 = undefined;
        const arrow = input.key(&buf, if (up) c.XKB_KEY_Up else c.XKB_KEY_Down, .{}, self.term.modes);
        for (0..count * 3) |_| self.send(arrow);
    } else self.history(up, count * 3);
}

test "a change in Shift during a drag does not swallow or invent mouse releases" {
    var self: Client = .{
        .term = try zoot.Terminal.init(std.testing.allocator, 10, 5, .{ .width = 8, .height = 16 }, .{}),
        .options = .{},
        .window = undefined,
        .renderer = undefined,
        .child_watch = 1,
    };
    defer self.term.deinit();
    self.renderer.origin = .{ .x = 0, .y = 0 };
    self.pointer.client = &self;
    try self.term.feed("\x1b[?1002h\x1b[?1006h");
    self.button(0, false, 1);
    self.keyboard.modifiers.shift = true;
    self.pointer.x = 8;
    self.motion(0);
    self.button(0, true, 1);
    try std.testing.expectEqualStrings("\x1b[<0;1;1M\x1b[<36;2;1M\x1b[<4;2;1m", self.term.replies.items);
    self.term.replies.clearRetainingCapacity();
    self.button(2, false, 1);
    self.keyboard.modifiers.shift = false;
    self.button(2, true, 1);
    try std.testing.expectEqualStrings("", self.term.replies.items);
}
