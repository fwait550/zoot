const std = @import("std");
const c = @import("c");
const Client = @import("client.zig");
const Clipboard = @This();
const Paste = @import("paste.zig");
const Terminal = @import("zoot").Terminal;
const alloc = std.heap.c_allocator;
const limit = 8 * 1024 * 1024;

regular: Selection(false) = .{},
primary: Selection(true) = .{},
grant: Paste.Grant = .{},
reader: ?*Transfer = null,
reply: Reply = .{},

const Reply = struct {
    primary: bool = false,
    id: Paste.Id = .{},
    remaining: Paste.Mask = 0,
    started: bool = false,
    bytes: ?*c.GBytes = null,
    offset: usize = 0,
};

pub fn attach(self: *Clipboard, client: *Client, seat: *c.struct_wl_seat, manager: ?*c.struct_wl_data_device_manager, primary_manager: ?*c.struct_zwp_primary_selection_device_manager_v1) !void {
    errdefer self.deinit();
    try self.regular.attach(client, seat, manager);
    try self.primary.attach(client, seat, primary_manager);
}

pub fn deinit(self: *Clipboard) void {
    self.revoke();
    self.regular.deinit();
    self.primary.deinit();
}

pub fn copy(self: *Clipboard, primary: bool, text: *c.GBytes) void {
    if (primary) self.primary.publish(text) else self.regular.publish(text);
}

pub fn contents(bytes: *c.GBytes) []const u8 {
    var len: usize = 0;
    const data = c.g_bytes_get_data(bytes, &len);
    return @as([*]const u8, @ptrCast(data.?))[0..len];
}

pub fn paste(self: *Clipboard, primary: bool) void {
    const client = self.regular.client;
    if (client.term.modes.paste_events) {
        if (!client.focused or self.reply.remaining != 0) return client.bell();
        self.grant.issue(primary) catch return client.bell();
        const id: Paste.Id = .{};
        id.list(&client.term, self.available(primary), &self.grant) catch |err| return client.fail(err);
        client.flush();
    } else if (primary) self.primary.request() else self.regular.request();
}

fn available(self: *const Clipboard, primary: bool) Paste.Mask {
    return if (primary) self.primary.available() else self.regular.available();
}

pub fn hasPng(self: *const Clipboard) bool {
    return self.available(false) & Paste.png != 0;
}

pub fn revoke(self: *Clipboard) void {
    self.grant.expires = 0;
    if (self.reader) |reader| {
        self.reader = null;
        reader.finish();
    }
    if (self.reply.bytes) |bytes| c.g_bytes_unref(bytes);
    self.reply = .{};
}

fn changed(self: *Clipboard, primary: bool) void {
    if (self.grant.primary == primary) self.grant.expires = 0;
    // Do not fetch additional formats from a replacement selection.
    if (self.reply.primary == primary and self.reply.remaining != 0)
        self.reply.remaining &= 0 -% self.reply.remaining;
}

pub fn packet(term: *Terminal, payload: ?[]const u8) void {
    @branchHint(.cold);
    const client: *Client = @fieldParentPtr("term", term);
    const self = &client.clipboard;
    const raw = payload orelse return self.revoke();
    self.read(client, raw) catch |err| client.fail(err);
}

fn read(self: *Clipboard, client: *Client, raw: []const u8) !void {
    const term = &client.term;
    const req = Paste.Request.parse(raw) orelse return;
    if (self.reply.remaining != 0) return req.id.result(term, "EBUSY");
    if (!client.focused) return req.id.result(term, "EPERM");
    const offered = self.available(req.primary);
    if (req.list) return req.id.list(term, offered, null);
    if (!term.modes.paste_events or !self.grant.consume(&req)) return req.id.result(term, "EPERM");
    self.reply = .{ .primary = req.primary, .id = req.id, .remaining = req.wanted & offered };
    try self.next(term);
}

fn next(self: *Clipboard, term: *Terminal) !void {
    const r = &self.reply;
    if (r.remaining != 0) {
        const index = @ctz(r.remaining);
        if (r.primary) self.primary.receive(index) else self.regular.receive(index);
        if (self.reader != null or r.bytes != null) return;
        return self.failed(term);
    }
    if (!r.started) try r.id.result(term, "OK");
    try r.id.result(term, "DONE");
}

fn failed(self: *Clipboard, term: *Terminal) !void {
    try self.reply.id.result(term, if (self.reply.started) "DONE" else "EBUSY");
    self.reply.remaining = 0;
}

// Only refill after the previous batch drained. The PTY write watch supplies
// backpressure, so even an 8 MiB image never needs a second full-size buffer.
pub fn fill(self: *Clipboard, term: *Terminal) !void {
    const r = &self.reply;
    while (r.bytes) |bytes| {
        if (term.replies.items.len >= 32768) return;
        if (!r.started) {
            try r.id.result(term, "OK");
            r.started = true;
        }
        const data = contents(bytes);
        const end = @min(r.offset + 4095, data.len);
        try r.id.data(term, Paste.types[@ctz(r.remaining)], data[r.offset..end]);
        r.offset = end;
        if (end == data.len) {
            c.g_bytes_unref(bytes);
            r.bytes = null;
            r.offset = 0;
            r.remaining &= r.remaining - 1;
            try self.next(term);
        }
    }
}

// Keep the exact spelling advertised by the source, in preference order.
const mime_types = [_][:0]const u8{
    "text/plain;charset=utf-8",  "UTF8_STRING",               "text/plain;charset=UTF-8",
    "text/plain; charset=utf-8", "text/plain; charset=UTF-8", "text/plain",
    "TEXT",                      "STRING",
};
const advertised = [_][:0]const u8{ "text/plain;charset=utf-8", "UTF8_STRING", "text/plain" };

// The two selection protocols have identical transfer semantics. Only the
// regular data device can also introduce drag-and-drop offers.
fn Selection(comptime is_primary: bool) type {
    return struct {
        const Self = @This();
        const Manager = if (is_primary) c.struct_zwp_primary_selection_device_manager_v1 else c.struct_wl_data_device_manager;
        const Device = if (is_primary) c.struct_zwp_primary_selection_device_v1 else c.struct_wl_data_device;
        const Offer = if (is_primary) c.struct_zwp_primary_selection_offer_v1 else c.struct_wl_data_offer;
        const Source = if (is_primary) c.struct_zwp_primary_selection_source_v1 else c.struct_wl_data_source;

        client: *Client = undefined,
        manager: ?*Manager = null,
        device: ?*Device = null,
        pending: ?*Offer = null,
        pending_mime: usize = mime_types.len,
        offer: ?*Offer = null,
        mime: usize = mime_types.len,
        pending_images: Paste.Mask = 0,
        images: Paste.Mask = 0,
        source: ?*Source = null,
        text: ?*c.GBytes = null,
        sends: std.DoublyLinkedList = .{},
        reads: std.DoublyLinkedList = .{},

        fn from(data: ?*anyopaque) *Self {
            return @ptrCast(@alignCast(data.?));
        }

        fn attach(self: *Self, client: *Client, seat: *c.struct_wl_seat, manager: ?*Manager) !void {
            self.client = client;
            self.manager = manager;
            if (manager == null) return;
            const get = if (is_primary) c.zwp_primary_selection_device_manager_v1_get_device else c.wl_data_device_manager_get_data_device;
            self.device = get(manager, seat) orelse return error.OutOfMemory;
            if (Device.add_listener(self.device, &device_listener, self) != 0) return error.SelectionListener;
        }

        fn deinit(self: *Self) void {
            Transfer.cancel(&self.reads);
            self.clearSource();
            if (self.offer) |offer| Offer.destroy(offer);
            if (self.pending) |pending| Offer.destroy(pending);
            if (self.device) |device| {
                if (is_primary) {
                    c.zwp_primary_selection_device_v1_destroy(device);
                } else if (c.wl_data_device_get_version(device) >= c.WL_DATA_DEVICE_RELEASE_SINCE_VERSION) {
                    c.wl_data_device_release(device);
                } else c.wl_data_device_destroy(device);
            }
            self.* = .{};
        }

        fn clearSource(self: *Self) void {
            Transfer.cancel(&self.sends);
            if (self.source) |source| Source.destroy(source);
            self.source = null;
            if (self.text) |bytes| c.g_bytes_unref(bytes);
            self.text = null;
        }

        fn publish(self: *Self, text: *c.GBytes) void {
            if (self.device == null) return;
            if (c.g_bytes_get_size(text) > limit) return self.client.bell();
            const create = if (is_primary) c.zwp_primary_selection_device_manager_v1_create_source else c.wl_data_device_manager_create_data_source;
            const source = create(self.manager) orelse return self.client.fail(error.OutOfMemory);
            if (Source.add_listener(source, &source_listener, self) != 0) {
                Source.destroy(source);
                return self.client.fail(error.SelectionListener);
            }
            for (advertised) |mime| Source.offer(source, mime.ptr);
            Device.set_selection(self.device, source, self.client.seat_serial);
            self.client.clipboard.changed(is_primary);
            self.clearSource();
            self.source = source;
            self.text = c.g_bytes_ref(text);
        }

        fn available(self: *const Self) Paste.Mask {
            if (self.text != null) return Paste.text;
            if (self.offer == null) return 0;
            return if (self.mime == mime_types.len) self.images else self.images | Paste.text;
        }

        fn request(self: *Self) void {
            if (self.text) |bytes| return self.client.pasted(contents(bytes));
            if (self.offer == null or self.mime == mime_types.len) return;
            _ = self.open(mime_types[self.mime]);
        }

        fn receive(self: *Self, index: usize) void {
            const clipboard = &self.client.clipboard;
            if (self.text) |bytes| {
                clipboard.reply.bytes = c.g_bytes_ref(bytes);
            } else {
                clipboard.reader = self.open(if (index == 0) mime_types[self.mime] else Paste.types[index]);
            }
        }

        fn open(self: *Self, mime: [:0]const u8) ?*Transfer {
            var pipe: [2]c_int = undefined;
            // Leave the remote writer's end blocking. Only our read end
            // belongs to this event loop.
            if (c.pipe2(&pipe, c.O_CLOEXEC) < 0) {
                self.client.bell();
                return null;
            }
            defer _ = c.close(pipe[1]);
            const transfer = Transfer.start(&self.reads, self.client, pipe[0], .{ .read = .empty }) orelse return null;
            Offer.receive(self.offer.?, mime.ptr, pipe[1]);
            return transfer;
        }

        const device_listener = if (is_primary) c.struct_zwp_primary_selection_device_v1_listener{
            .data_offer = introduced,
            .selection = selected,
        } else c.struct_wl_data_device_listener{
            .data_offer = introduced,
            .selection = selected,
            .enter = decline,
            .leave = ignoreDrag,
            .motion = ignoreMotion,
            .drop = ignoreDrag,
        };
        const offer_listener = if (is_primary) c.struct_zwp_primary_selection_offer_v1_listener{
            .offer = offered,
        } else c.struct_wl_data_offer_listener{
            .offer = offered,
            .source_actions = ignoreAction,
            .action = ignoreAction,
        };
        const source_listener = if (is_primary) c.struct_zwp_primary_selection_source_v1_listener{
            .send = send,
            .cancelled = cancelled,
        } else c.struct_wl_data_source_listener{
            .send = send,
            .cancelled = cancelled,
            .target = ignoreTarget,
            .dnd_drop_performed = ignoreDrop,
            .dnd_finished = ignoreDrop,
            .action = ignoreSourceAction,
        };

        // MIME events always precede the selection or enter event. Don't
        // replace the clipboard just because a file is dragged over us.
        fn introduced(data: ?*anyopaque, _: ?*Device, id: ?*Offer) callconv(.c) void {
            const self = from(data);
            self.pending = id;
            self.pending_mime = mime_types.len;
            self.pending_images = 0;
            if (Offer.add_listener(id, &offer_listener, self) != 0) self.client.fail(error.SelectionListener);
        }

        fn offered(data: ?*anyopaque, _: ?*Offer, mime: [*c]const u8) callconv(.c) void {
            const self = from(data);
            const name = std.mem.span(mime);
            if (std.mem.startsWith(u8, name, "image/")) {
                self.pending_images |= Paste.mask(name);
                return;
            }
            for (mime_types[0..self.pending_mime], 0..) |supported, i| {
                if (std.mem.eql(u8, name, supported)) {
                    self.pending_mime = i;
                    break;
                }
            }
        }

        fn selected(data: ?*anyopaque, _: ?*Device, id: ?*Offer) callconv(.c) void {
            const self = from(data);
            if (self.offer) |old| Offer.destroy(old);
            self.client.clipboard.changed(is_primary);
            self.offer = id;
            self.images = self.pending_images;
            self.mime = self.pending_mime;
            self.pending = null;
        }

        fn decline(data: ?*anyopaque, _: ?*Device, serial: u32, _: ?*c.struct_wl_surface, _: c.wl_fixed_t, _: c.wl_fixed_t, id: ?*Offer) callconv(.c) void {
            const offer = id orelse return;
            c.wl_data_offer_accept(offer, serial, null);
            Offer.destroy(offer);
            from(data).pending = null;
        }

        fn send(data: ?*anyopaque, _: ?*Source, mime: [*c]const u8, fd: c_int) callconv(.c) void {
            const self = from(data);
            const name = std.mem.span(mime);
            for (advertised) |supported| {
                if (std.mem.eql(u8, name, supported)) {
                    _ = Transfer.start(&self.sends, self.client, fd, .{ .write = contents(self.text.?) });
                    return;
                }
            }
            _ = c.close(fd);
        }

        fn cancelled(data: ?*anyopaque, _: ?*Source) callconv(.c) void {
            const self = from(data);
            self.client.clipboard.changed(is_primary);
            self.clearSource();
        }

        fn ignoreDrag(_: ?*anyopaque, _: ?*Device) callconv(.c) void {}
        fn ignoreMotion(_: ?*anyopaque, _: ?*Device, _: u32, _: c.wl_fixed_t, _: c.wl_fixed_t) callconv(.c) void {}
        fn ignoreAction(_: ?*anyopaque, _: ?*Offer, _: u32) callconv(.c) void {}
        fn ignoreTarget(_: ?*anyopaque, _: ?*Source, _: [*c]const u8) callconv(.c) void {}
        fn ignoreDrop(_: ?*anyopaque, _: ?*Source) callconv(.c) void {}
        fn ignoreSourceAction(_: ?*anyopaque, _: ?*Source, _: u32) callconv(.c) void {}
    };
}

// Senders borrow their source's immutable selection. Receivers own a buffer
// until EOF, so a failed or oversized paste never inserts a partial command.
const Transfer = struct {
    const Payload = union(enum) { read: std.ArrayList(u8), write: []const u8 };
    const chunk = 64 * 1024;
    node: std.DoublyLinkedList.Node = .{},
    list: *std.DoublyLinkedList,
    client: *Client,
    fd: c_int,
    payload: Payload,
    watch: c_uint = 0,
    timer: c_uint = 0,
    progressed: bool = false,

    fn start(list: *std.DoublyLinkedList, client: *Client, fd: c_int, payload: Payload) ?*Transfer {
        const flags = c.fcntl(fd, c.F_GETFL);
        if (flags < 0 or c.fcntl(fd, c.F_SETFL, flags | c.O_NONBLOCK) < 0) {
            _ = c.close(fd);
            if (payload == .read) client.bell();
            return null;
        }
        const self = alloc.create(Transfer) catch |err| {
            _ = c.close(fd);
            client.fail(err);
            return null;
        };
        self.* = .{ .list = list, .client = client, .fd = fd, .payload = payload };
        list.append(&self.node);
        const events: c.GIOCondition = if (payload == .read) c.G_IO_IN else c.G_IO_OUT;
        self.watch = c.g_unix_fd_add(fd, events | c.G_IO_HUP | c.G_IO_ERR | c.G_IO_NVAL, ready, self);
        self.timer = c.g_timeout_add_seconds(30, timeout, self);
        if (self.watch == 0 or self.timer == 0) {
            self.finish();
            client.bell();
            return null;
        }
        return self;
    }

    fn cancel(list: *std.DoublyLinkedList) void {
        while (list.first) |node| {
            const self: *Transfer = @fieldParentPtr("node", node);
            self.finish();
        }
    }

    fn finish(self: *Transfer) void {
        const clipboard = &self.client.clipboard;
        if (clipboard.reader == self) {
            clipboard.reader = null;
            clipboard.failed(&self.client.term) catch |err| self.client.fail(err);
            self.client.flush();
        }
        if (self.watch != 0) _ = c.g_source_remove(self.watch);
        if (self.timer != 0) _ = c.g_source_remove(self.timer);
        _ = c.close(self.fd);
        if (self.payload == .read) self.payload.read.deinit(alloc);
        self.list.remove(&self.node);
        alloc.destroy(self);
    }

    fn timeout(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Transfer = @ptrCast(@alignCast(data.?));
        if (self.progressed) {
            self.progressed = false;
            return 1;
        }
        self.timer = 0;
        self.finish();
        return 0;
    }

    fn ready(_: c_int, events: c.GIOCondition, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Transfer = @ptrCast(@alignCast(data.?));
        // HUP on a read pipe can accompany the last bytes. Drain it to EOF.
        if (events & (c.G_IO_NVAL | c.G_IO_ERR) == 0 and self.step()) return 1;
        self.watch = 0;
        self.finish();
        return 0;
    }

    // One bounded syscall per dispatch lets display events run even when
    // both ends of a large transfer are continuously ready.
    fn step(self: *Transfer) bool {
        const n = switch (self.payload) {
            .write => |remaining| c.write(self.fd, remaining.ptr, @min(chunk, remaining.len)),
            .read => |*bytes| blk: {
                if (bytes.items.len == bytes.capacity) {
                    // Reserve the overflow probe with the final growth, not
                    // as a separate reallocation for an exact-limit paste.
                    const growth = @max(4096, bytes.capacity * 2);
                    const capacity = if (growth >= limit) limit + 1 else growth;
                    bytes.ensureTotalCapacityPrecise(alloc, capacity) catch |err| {
                        self.client.fail(err);
                        return false;
                    };
                }
                const space = bytes.unusedCapacitySlice();
                break :blk c.read(self.fd, space.ptr, @min(chunk, space.len));
            },
        };
        if (n < 0) return switch (c.__errno_location().*) {
            c.EINTR, c.EAGAIN => true,
            else => false,
        };
        if (n == 0) {
            if (self.payload == .read and self.payload.read.items.len != 0) {
                const bytes = self.payload.read.items;
                const clipboard = &self.client.clipboard;
                if (clipboard.reader == self) {
                    clipboard.reader = null;
                    clipboard.reply.bytes = c.g_bytes_new_take(bytes.ptr, bytes.len);
                    self.payload.read = .empty;
                    self.client.flush();
                } else self.client.pasted(bytes);
            }
            return false;
        }
        self.progressed = true;
        switch (self.payload) {
            .write => |*remaining| {
                remaining.* = remaining.*[@intCast(n)..];
                return remaining.len != 0;
            },
            .read => |*bytes| {
                bytes.items.len += @intCast(n);
                if (bytes.items.len <= limit) return true;
                self.client.bell();
                return false;
            },
        }
    }
};

fn testClient() !Client {
    return .{
        .term = try Terminal.init(std.testing.allocator, 10, 5, .{ .width = 8, .height = 16 }, .{}),
        .options = .{},
        .window = undefined,
        .renderer = undefined,
        .focused = true,
        .child_watch = 1,
    };
}

test "OSC 5522 requires a paste, consumes the password once and preserves legacy text" {
    var client = try testClient();
    const term = &client.term;
    defer term.deinit();
    term.on_clipboard = packet;
    const clip = &client.clipboard;
    clip.regular.client = &client;
    clip.regular.text = c.g_bytes_new_static("hello", 5);
    defer clip.deinit();
    try term.feed("\x1b[?2004h");
    clip.paste(false);
    try std.testing.expectEqualStrings("\x1b[200~hello\x1b[201~", term.replies.items);
    term.replies.clearRetainingCapacity();
    try term.feed("\x1b[?5522h\x1b]5522;type=read;dGV4dC9wbGFpbg==\x1b\\");
    const denied = "\x1b]5522;type=read:status=EPERM\x1b\\";
    try std.testing.expectEqualStrings(denied, term.replies.items);
    term.replies.clearRetainingCapacity();
    clip.paste(false);
    try std.testing.expect(std.mem.startsWith(u8, term.replies.items, "\x1b]5522;type=read:status=OK:pw="));
    try std.testing.expect(std.mem.endsWith(u8, term.replies.items, "mime=Lg==;dGV4dC9wbGFpbg==\x1b\\\x1b]5522;type=read:status=DONE\x1b\\"));
    term.replies.clearRetainingCapacity();
    var request_buf: [128]u8 = undefined;
    const request = try std.fmt.bufPrint(&request_buf, "\x1b]5522;type=read:pw={s}:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\", .{clip.grant.password});
    for (request) |byte| try term.feed(&.{byte});
    try clip.fill(term);
    try std.testing.expectEqualStrings("\x1b]5522;type=read:status=OK\x1b\\\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;aGVsbG8=\x1b\\\x1b]5522;type=read:status=DONE\x1b\\", term.replies.items);
    term.replies.clearRetainingCapacity();
    try term.feed(request);
    try std.testing.expectEqualStrings(denied, term.replies.items);
}

test "PNG shortcut is scoped to paste mode and the current selection" {
    var client = try testClient();
    defer client.term.deinit();
    client.term.on_clipboard = packet;
    const clip = &client.clipboard;
    clip.regular.client = &client;
    const ctrl = @import("input.zig").Mods{ .ctrl = true };
    try std.testing.expect(client.shortcut('v', ctrl) == null);
    try client.term.feed("\x1b[?5522h");
    try std.testing.expect(client.shortcut('v', ctrl) == null);
    const S = Selection(false);
    S.offered(&clip.regular, null, "image/png");
    S.offered(&clip.regular, null, "text/plain;charset=utf-8");
    // A non-null offer suffices to advertise data. No Wayland I/O in this test.
    S.selected(&clip.regular, null, @ptrFromInt(0x1000));
    try std.testing.expect(clip.available(false) == Paste.png | Paste.text);
    try std.testing.expect(client.shortcut('v', ctrl) == false);
    try client.options.config.shortcuts.set("paste", "none");
    try std.testing.expect(client.shortcut('v', ctrl) == null);
    try std.testing.expect(clip.grant.expires > 0);
    clip.changed(false);
    try std.testing.expectEqual(0, clip.grant.expires);
    clip.paste(false);
    try client.term.feed("\x1b[?5522l");
    try std.testing.expectEqual(0, clip.grant.expires);
    try std.testing.expect(client.shortcut('v', ctrl) == null);
}

test "large binary read is chunked and bounded under PTY backpressure" {
    var client = try testClient();
    const term = &client.term;
    defer term.deinit();
    const clip = &client.clipboard;
    defer clip.deinit();
    var image: [1024 * 128]u8 = undefined;
    for (&image, 0..) |*b, i| b.* = @truncate(i);
    clip.reply = .{ .remaining = Paste.png, .bytes = c.g_bytes_new_static(&image, image.len) };
    var offset: usize = 0;
    var done = false;
    while (clip.reply.bytes != null) {
        try clip.fill(term);
        try std.testing.expect(term.replies.items.len < 40000);
        var packets = std.mem.tokenizeSequence(u8, term.replies.items, "\x1b\\");
        while (packets.next()) |part| {
            const prefix = "\x1b]5522;type=read:status=";
            if (std.mem.eql(u8, part, prefix ++ "OK")) continue;
            if (std.mem.eql(u8, part, prefix ++ "DONE")) {
                done = true;
                break;
            }
            const header = prefix ++ "DATA:mime=aW1hZ2UvcG5n;";
            try std.testing.expect(std.mem.startsWith(u8, part, header));
            const payload = part[header.len..];
            var buf: [4096]u8 = undefined;
            const n = try std.base64.standard.Decoder.calcSizeForSlice(payload);
            try std.base64.standard.Decoder.decode(buf[0..n], payload);
            try std.testing.expectEqualSlices(u8, image[offset..][0..n], buf[0..n]);
            offset += n;
        }
        term.replies.clearRetainingCapacity();
    }
    try std.testing.expect(done and offset == image.len);
}
