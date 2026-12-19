const std = @import("std");
const c = @import("c");
const Client = @import("client.zig");
const input = @import("input.zig");
const Keyboard = @This();
const alloc = std.heap.c_allocator;
const no_mods: input.Mods = .{ .shift = false, .ctrl = false, .alt = false };

client: *Client = undefined,
seat: *c.struct_wl_seat = undefined,
device: ?*c.struct_wl_keyboard = null,
context: ?*c.struct_xkb_context = null,
state: ?*c.struct_xkb_state = null,
compose: ?*c.struct_xkb_compose_state = null,
mask: struct { depressed: u32 = 0, latched: u32 = 0, locked: u32 = 0, group: u32 = 0 } = .{},
modifiers: input.Mods = no_mods,
repeat_timer: c_uint = 0,
repeat_key: u32 = 0,
// Only keys delivered to the PTY can generate matching release events.
forwarded: std.StaticBitSet(c.KEY_CNT) = .empty,
repeat_delay: u32 = 500,
repeat_interval: u32 = 40,

ime: ?*c.struct_zwp_text_input_v3 = null,
ime_enabled: bool = false,
ime_serial: u32 = 0,
ime_in_sync: bool = true,
rect: ?[4]i32 = null,
rect_dirty: bool = false,
visible: std.ArrayList(u8) = .empty,
pending_preedit: std.ArrayList(u8) = .empty,
pending_commit: std.ArrayList(u8) = .empty,

pub fn attach(self: *Keyboard, client: *Client, seat: *c.struct_wl_seat, manager: ?*c.struct_zwp_text_input_manager_v3) !void {
    self.client = client;
    self.seat = seat;
    errdefer self.deinit();
    self.context = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return error.XkbContext;
    if (manager) |m| {
        self.ime = c.zwp_text_input_manager_v3_get_text_input(m, seat) orelse return error.OutOfMemory;
        if (c.zwp_text_input_v3_add_listener(self.ime, &ime_listener, self) != 0) return error.TextInputListener;
    }
}

pub fn capability(self: *Keyboard, present: bool) void {
    if (present == (self.device != null)) return;
    if (present) {
        self.device = c.wl_seat_get_keyboard(self.seat) orelse return self.client.fail(error.OutOfMemory);
        if (c.wl_keyboard_add_listener(self.device, &listener, self) != 0) return self.client.fail(error.KeyboardListener);
        if (self.compose == null) {
            if (c.xkb_compose_table_new_from_locale(self.context, locale(), c.XKB_COMPOSE_COMPILE_NO_FLAGS)) |table| {
                defer c.xkb_compose_table_unref(table);
                self.compose = c.xkb_compose_state_new(table, c.XKB_COMPOSE_STATE_NO_FLAGS);
            }
        }
    } else {
        self.loseFocus();
        if (self.state) |state| c.xkb_state_unref(state);
        self.state = null;
        if (c.wl_keyboard_get_version(self.device) >= c.WL_KEYBOARD_RELEASE_SINCE_VERSION)
            c.wl_keyboard_release(self.device)
        else
            c.wl_keyboard_destroy(self.device);
        self.device = null;
    }
}

pub fn deinit(self: *Keyboard) void {
    self.capability(false);
    if (self.ime) |ime| {
        if (self.ime_enabled) {
            c.zwp_text_input_v3_disable(ime);
            c.zwp_text_input_v3_commit(ime);
        }
        c.zwp_text_input_v3_destroy(ime);
    }
    self.visible.deinit(alloc);
    self.pending_preedit.deinit(alloc);
    self.pending_commit.deinit(alloc);
    if (self.compose) |compose| c.xkb_compose_state_unref(compose);
    if (self.context) |ctx| c.xkb_context_unref(ctx);
    self.* = .{};
}

fn locale() [*c]const u8 {
    for ([_][*:0]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |name| {
        const value = c.getenv(name);
        if (value != null and value[0] != 0) return value;
    }
    return "C";
}

fn keyboard(data: ?*anyopaque) *Keyboard {
    return @ptrCast(@alignCast(data.?));
}

const listener: c.struct_wl_keyboard_listener = .{
    .keymap = keymap,
    .enter = enter,
    .leave = leave,
    .key = key,
    .modifiers = modifierEvent,
    .repeat_info = repeatInfo,
};

fn keymap(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, format: u32, fd: i32, size: u32) callconv(.c) void {
    defer _ = c.close(fd);
    const self = keyboard(data);
    self.stopRepeat();
    if (self.compose) |compose| c.xkb_compose_state_reset(compose);
    if (self.state) |state| c.xkb_state_unref(state);
    self.state = null;
    self.modifiers = no_mods;
    self.forwarded = .empty;
    if (format != c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1) return;
    if (size < 2) return self.client.fail(error.InvalidKeymap);
    const mapping = c.mmap(null, size, c.PROT_READ, c.MAP_PRIVATE, fd, 0);
    if (mapping == c.MAP_FAILED) return self.client.fail(error.MapKeymap);
    defer _ = c.munmap(mapping, size);
    // The Wayland length includes the trailing NUL; xkb expects just the text.
    const map = c.xkb_keymap_new_from_buffer(self.context, @ptrCast(mapping), size - 1, c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return self.client.fail(error.InvalidKeymap);
    defer c.xkb_keymap_unref(map);
    self.state = c.xkb_state_new(map) orelse return self.client.fail(error.OutOfMemory);
    self.applyMask();
}

fn enter(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, serial: u32, surface: ?*c.struct_wl_surface, _: [*c]c.struct_wl_array) callconv(.c) void {
    const self = keyboard(data);
    if (surface != self.client.surface) return;
    self.client.seat_serial = serial;
    self.client.focus(true);
}

fn leave(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, surface: ?*c.struct_wl_surface) callconv(.c) void {
    const self = keyboard(data);
    if (surface == self.client.surface) self.loseFocus();
}

fn loseFocus(self: *Keyboard) void {
    self.stopRepeat();
    if (self.compose) |compose| c.xkb_compose_state_reset(compose);
    self.mask = .{};
    self.forwarded = .empty;
    self.applyMask();
    if (self.client.focused) self.client.focus(false);
}

fn modifierEvent(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
    const self = keyboard(data);
    // Compositors can send modifiers for pointer focus alone.
    self.mask = .{ .depressed = depressed, .latched = latched, .locked = locked, .group = group };
    self.applyMask();
}

fn applyMask(self: *Keyboard) void {
    const state = self.state orelse return;
    const m = self.mask;
    _ = c.xkb_state_update_mask(state, m.depressed, m.latched, m.locked, 0, 0, m.group);
    self.modifiers = .{
        .shift = c.xkb_state_mod_name_is_active(state, c.XKB_MOD_NAME_SHIFT, c.XKB_STATE_MODS_EFFECTIVE) == 1,
        .ctrl = c.xkb_state_mod_name_is_active(state, c.XKB_MOD_NAME_CTRL, c.XKB_STATE_MODS_EFFECTIVE) == 1,
        .super = c.xkb_state_mod_name_is_active(state, c.XKB_MOD_NAME_LOGO, c.XKB_STATE_MODS_EFFECTIVE) == 1,
        .alt = c.xkb_state_mod_name_is_active(state, c.XKB_MOD_NAME_ALT, c.XKB_STATE_MODS_EFFECTIVE) == 1,
    };
}

pub fn mods(self: *const Keyboard) input.Mods {
    return self.modifiers;
}

fn key(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, serial: u32, _: u32, raw: u32, action: u32) callconv(.c) void {
    const self = keyboard(data);
    if (!self.client.focused) return;
    self.client.seat_serial = serial;
    if (raw >= c.KEY_CNT) return;
    const state = self.state orelse return;
    const code = raw + 8;
    if (action == c.WL_KEYBOARD_KEY_STATE_RELEASED) {
        if (code == self.repeat_key) self.stopRepeat();
        if (self.forwarded.isSet(raw) and self.client.term.keyboardFlags().events)
            _ = self.dispatchKey(code, .release);
        self.forwarded.unset(raw);
        return;
    }
    if (!self.press(code, .press)) return self.stopRepeat();
    if (self.repeat_interval == 0 or c.xkb_keymap_key_repeats(c.xkb_state_get_keymap(state), code) == 0) return;
    self.stopRepeat();
    self.repeat_key = code;
    self.repeat_timer = c.g_timeout_add(self.repeat_delay, repeatStart, self);
}

// Preserve Ctrl shortcuts when a non-Latin group is active, using an ASCII
// symbol at the same physical key and shift level if the keymap has one.
fn ctrlSymbol(state: *c.struct_xkb_state, code: u32, sym: u32) u32 {
    if (c.xkb_keysym_to_utf32(sym) <= 0x7f) return sym;
    const map = c.xkb_state_get_keymap(state);
    const count = c.xkb_keymap_num_layouts_for_key(map, code);
    var group: u32 = 0;
    while (group < count) : (group += 1) {
        const level = c.xkb_state_key_get_level(state, code, group);
        var symbols: [*c]const u32 = null;
        if (c.xkb_keymap_key_get_syms_by_level(map, code, group, level, &symbols) == 1 and symbols[0] >= ' ' and symbols[0] <= '~') return symbols[0];
    }
    return sym;
}

// Only ordinary presses repeat. In particular, don't restart a dead-key
// sequence or repeat the last unaccented letter of a composed character.
fn press(self: *Keyboard, code: u32, kind: input.Event.Kind) bool {
    const state = self.state.?;
    const sym = c.xkb_state_key_get_one_sym(state, code);
    const m = self.modifiers;
    if (self.compose) |compose| {
        if (m.ctrl or m.alt or m.super) {
            c.xkb_compose_state_reset(compose);
        } else if (c.xkb_compose_state_feed(compose, sym) == c.XKB_COMPOSE_FEED_ACCEPTED) {
            switch (c.xkb_compose_state_get_status(compose)) {
                c.XKB_COMPOSE_COMPOSING => return false,
                c.XKB_COMPOSE_CANCELLED => {
                    c.xkb_compose_state_reset(compose);
                    return false;
                },
                c.XKB_COMPOSE_COMPOSED => {
                    self.emitCompose(compose);
                    c.xkb_compose_state_reset(compose);
                    return false;
                },
                else => {},
            }
        }
    }
    return self.dispatchKey(code, kind);
}

fn levelZero(map: ?*c.struct_xkb_keymap, code: u32, group: u32) u32 {
    var symbols: [*c]const u32 = null;
    if (c.xkb_keymap_key_get_syms_by_level(map, code, group, 0, &symbols) != 1) return 0;
    return c.xkb_keysym_to_utf32(symbols[0]);
}

fn keyEvent(state: *c.struct_xkb_state, code: u32, sym: u32, m: input.Mods, kind: input.Event.Kind) input.Event {
    const map = c.xkb_state_get_keymap(state);
    const group = c.xkb_state_key_get_layout(state, code);
    const level = c.xkb_state_key_get_level(state, code, group);
    const shift = c.xkb_keymap_mod_get_index(map, c.XKB_MOD_NAME_SHIFT);
    var locks: u8 = 0;
    if (c.xkb_state_mod_name_is_active(state, c.XKB_MOD_NAME_CAPS, c.XKB_STATE_MODS_LOCKED) == 1) locks |= 64;
    if (c.xkb_state_mod_name_is_active(state, c.XKB_MOD_NAME_NUM, c.XKB_STATE_MODS_LOCKED) == 1) locks |= 128;
    return .{
        .sym = sym,
        .mods = m,
        .kind = kind,
        .locks = locks,
        // Higher levels can contain AltGr characters with no equivalent modifier bit.
        .unshifted = if (level <= 1) levelZero(map, code, group) else 0,
        .base = levelZero(map, code, 0),
        .shift_consumed = m.shift and shift != c.XKB_MOD_INVALID and c.xkb_state_mod_index_is_consumed2(state, code, shift, c.XKB_CONSUMED_MODE_XKB) == 1,
    };
}

fn dispatchKey(self: *Keyboard, code: u32, kind: input.Event.Kind) bool {
    const state = self.state.?;
    var symbols: [*c]const u32 = null;
    const count = c.xkb_state_key_get_syms(state, code, &symbols);
    if (count <= 0) return false;
    const m = self.modifiers;
    const flags = self.client.term.keyboardFlags();
    for (symbols[0..@intCast(count)]) |sym| {
        const shortcut_sym = if (m.ctrl) ctrlSymbol(state, code, sym) else sym;
        if (kind != .release) {
            if (self.client.shortcut(shortcut_sym, m)) |repeat| return repeat;
        }
        const event: input.Event = if (flags.disambiguate or flags.all or flags.events)
            keyEvent(state, code, sym, m, kind)
        else
            .{ .sym = shortcut_sym, .mods = m, .kind = kind };
        if (self.client.keyEvent(event) and kind != .release and flags.events) self.forwarded.set(code - 8);
    }
    return true;
}

fn emitCompose(self: *Keyboard, compose: *c.struct_xkb_compose_state) void {
    var buf: [64]u8 = undefined;
    const len: usize = @intCast(c.xkb_compose_state_get_utf8(compose, &buf, buf.len));
    if (len == 0) {
        const sym = c.xkb_compose_state_get_one_sym(compose);
        if (sym != c.XKB_KEY_NoSymbol) _ = self.client.keyEvent(.{ .sym = sym });
    } else if (len < buf.len) {
        self.client.typeText(buf[0..len]);
    } else {
        const text = alloc.alloc(u8, len + 1) catch |err| return self.client.fail(err);
        defer alloc.free(text);
        _ = c.xkb_compose_state_get_utf8(compose, text.ptr, text.len);
        self.client.typeText(text[0..len]);
    }
}

fn repeatInfo(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, rate: i32, delay: i32) callconv(.c) void {
    const self = keyboard(data);
    self.stopRepeat();
    self.repeat_delay = @intCast(delay);
    self.repeat_interval = if (rate == 0) 0 else @intCast(@max(1, @divTrunc(1000 + @divTrunc(rate, 2), rate)));
}

fn stopRepeat(self: *Keyboard) void {
    if (self.repeat_timer != 0) _ = c.g_source_remove(self.repeat_timer);
    self.repeat_timer = 0;
}

fn repeatStart(data: ?*anyopaque) callconv(.c) c_int {
    const self = keyboard(data);
    self.repeat_timer = 0;
    if (self.press(self.repeat_key, .repeat)) self.repeat_timer = c.g_timeout_add(self.repeat_interval, repeatTick, self);
    return 0;
}

fn repeatTick(data: ?*anyopaque) callconv(.c) c_int {
    const self = keyboard(data);
    if (self.press(self.repeat_key, .repeat)) return 1;
    self.repeat_timer = 0;
    return 0;
}

const ime_listener: c.struct_zwp_text_input_v3_listener = .{
    .enter = textEnter,
    .leave = textLeave,
    .preedit_string = preeditString,
    .commit_string = commitString,
    .delete_surrounding_text = deleteSurrounding,
    .done = done,
};

pub fn preedit(self: *const Keyboard) []const u8 {
    return self.visible.items;
}

pub fn cursorRect(self: *Keyboard, x: i32, y: i32, w: i32, h: i32) void {
    const rect = [4]i32{ x, y, w, h };
    if (self.rect) |previous| if (std.meta.eql(rect, previous)) return;
    self.rect = rect;
    self.rect_dirty = true;
    if (self.ime_enabled and self.ime_in_sync) self.commitIme();
}

fn commitIme(self: *Keyboard) void {
    const ime = self.ime.?;
    if (self.rect) |r| c.zwp_text_input_v3_set_cursor_rectangle(ime, r[0], r[1], r[2], r[3]);
    self.rect_dirty = false;
    c.zwp_text_input_v3_commit(ime);
    self.ime_serial +%= 1;
}

fn textEnter(data: ?*anyopaque, ime: ?*c.struct_zwp_text_input_v3, surface: ?*c.struct_wl_surface) callconv(.c) void {
    const self = keyboard(data);
    if (surface != self.client.surface) return;
    self.ime_enabled = true;
    self.ime_in_sync = true;
    c.zwp_text_input_v3_enable(ime);
    c.zwp_text_input_v3_set_content_type(ime, c.ZWP_TEXT_INPUT_V3_CONTENT_HINT_NONE, c.ZWP_TEXT_INPUT_V3_CONTENT_PURPOSE_TERMINAL);
    self.commitIme();
}

fn textLeave(data: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, surface: ?*c.struct_wl_surface) callconv(.c) void {
    const self = keyboard(data);
    if (surface != self.client.surface) return;
    // The compositor ignores requests after leave until the next enter.
    self.ime_enabled = false;
    self.pending_preedit.clearRetainingCapacity();
    self.pending_commit.clearRetainingCapacity();
    if (self.visible.items.len != 0) {
        self.visible.clearRetainingCapacity();
        self.client.redraw();
    }
}

fn setPending(self: *Keyboard, pending: *std.ArrayList(u8), text: [*c]const u8) void {
    if (!self.ime_enabled) return;
    pending.clearRetainingCapacity();
    if (text != null) pending.appendSlice(alloc, std.mem.span(text)) catch |err| self.client.fail(err);
}

fn preeditString(data: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, text: [*c]const u8, _: i32, _: i32) callconv(.c) void {
    const self = keyboard(data);
    self.setPending(&self.pending_preedit, text);
}

fn commitString(data: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, text: [*c]const u8) callconv(.c) void {
    const self = keyboard(data);
    self.setPending(&self.pending_commit, text);
}

fn deleteSurrounding(_: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, _: u32, _: u32) callconv(.c) void {
    // Only the PTY application owns its editing buffer. We never advertise
    // surrounding text, so no byte range can be deleted on its behalf.
}

fn done(data: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, serial: u32) callconv(.c) void {
    const self = keyboard(data);
    if (!self.ime_enabled) return;
    // Stale serials still deliver text, but must not generate state requests.
    self.ime_in_sync = serial == self.ime_serial;
    const redraw = self.visible.items.len != 0 or self.pending_preedit.items.len != 0;
    self.visible.clearRetainingCapacity();
    if (self.pending_commit.items.len != 0) {
        if (self.compose) |compose| c.xkb_compose_state_reset(compose);
        self.client.typeText(self.pending_commit.items);
        self.pending_commit.clearRetainingCapacity();
    }
    if (redraw) {
        std.mem.swap(std.ArrayList(u8), &self.visible, &self.pending_preedit);
        self.client.redraw();
    }
    if (self.ime_in_sync and self.rect_dirty) self.commitIme();
}

test "Wayland key events negotiate pi flags, preserve layout and pair releases" {
    const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return error.XkbContext;
    defer c.xkb_context_unref(ctx);
    const names: c.struct_xkb_rule_names = .{ .layout = "us,ru", .options = "" };
    const map = c.xkb_keymap_new_from_names(ctx, &names, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.InvalidKeymap;
    defer c.xkb_keymap_unref(map);
    const state = c.xkb_state_new(map) orelse return error.OutOfMemory;
    defer c.xkb_state_unref(state);
    var client: Client = .{
        .term = try @import("zoot").Terminal.init(std.testing.allocator, 10, 5, .{ .width = 8, .height = 16 }, .{}),
        .options = .{},
        .window = undefined,
        .renderer = undefined,
        .focused = true,
        .child_watch = 1,
    };
    defer client.term.deinit();
    var kb: Keyboard = .{ .client = &client, .state = state, .repeat_interval = 0 };
    const shift = @as(u32, 1) << @intCast(c.xkb_keymap_mod_get_index(map, c.XKB_MOD_NAME_SHIFT));
    const ctrl = @as(u32, 1) << @intCast(c.xkb_keymap_mod_get_index(map, c.XKB_MOD_NAME_CTRL));
    try client.term.feed("\x1b[>7u\x1b[?u\x1b[c");
    modifierEvent(&kb, null, 0, shift, 0, 0, 0);
    key(&kb, null, 0, 0, c.KEY_ENTER, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try std.testing.expect(kb.press(c.KEY_ENTER + 8, .repeat));
    key(&kb, null, 0, 0, c.KEY_ENTER, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    modifierEvent(&kb, null, 0, shift | ctrl, 0, 0, 0);
    key(&kb, null, 0, 0, c.KEY_P, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    key(&kb, null, 0, 0, c.KEY_P, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    // A locally handled copy must not leak its release to the PTY.
    key(&kb, null, 0, 0, c.KEY_C, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    key(&kb, null, 0, 0, c.KEY_C, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    modifierEvent(&kb, null, 0, ctrl, 0, 0, 1);
    key(&kb, null, 0, 0, c.KEY_A, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    key(&kb, null, 0, 0, c.KEY_A, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try client.term.feed("\x1b[<u");
    key(&kb, null, 0, 0, c.KEY_A, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    key(&kb, null, 0, 0, c.KEY_A, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try std.testing.expectEqualStrings("\x1b[?7u\x1b[?62;22c\x1b[13;2u\x1b[13;2:2u\x1b[13;2:3u" ++
        "\x1b[112:80;6u\x1b[112:80;6:3u\x1b[1092::97;5u\x1b[1092::97;5:3u\x01", client.term.replies.items);
}
