const std = @import("std");
const c = @import("c");
const Client = @import("client.zig");
const Clipboard = @This();
const alloc = std.heap.c_allocator;
const limit = 8 * 1024 * 1024;

regular: Selection(false) = .{},
primary: Selection(true) = .{},

pub fn attach(self: *Clipboard, client: *Client, seat: *c.struct_wl_seat, manager: ?*c.struct_wl_data_device_manager, primary_manager: ?*c.struct_zwp_primary_selection_device_manager_v1) !void {
    errdefer self.deinit();
    try self.regular.attach(client, seat, manager);
    try self.primary.attach(client, seat, primary_manager);
}

pub fn deinit(self: *Clipboard) void {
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
    if (primary) self.primary.request() else self.regular.request();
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
            self.clearSource();
            self.source = source;
            self.text = c.g_bytes_ref(text);
        }

        fn request(self: *Self) void {
            if (self.text) |bytes| return self.client.pasted(contents(bytes));
            const offer = self.offer orelse return;
            if (self.mime == mime_types.len) return;
            var pipe: [2]c_int = undefined;
            // Leave the remote writer's end blocking. Only our read end
            // belongs to this event loop.
            if (c.pipe2(&pipe, c.O_CLOEXEC) < 0) return self.client.bell();
            defer _ = c.close(pipe[1]);
            if (!Transfer.start(&self.reads, self.client, pipe[0], .{ .read = .empty })) return;
            Offer.receive(offer, mime_types[self.mime].ptr, pipe[1]);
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
            if (Offer.add_listener(id, &offer_listener, self) != 0) self.client.fail(error.SelectionListener);
        }

        fn offered(data: ?*anyopaque, _: ?*Offer, mime: [*c]const u8) callconv(.c) void {
            const self = from(data);
            const name = std.mem.span(mime);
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
            self.offer = id;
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
            from(data).clearSource();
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

    fn start(list: *std.DoublyLinkedList, client: *Client, fd: c_int, payload: Payload) bool {
        const flags = c.fcntl(fd, c.F_GETFL);
        if (flags < 0 or c.fcntl(fd, c.F_SETFL, flags | c.O_NONBLOCK) < 0) {
            _ = c.close(fd);
            if (payload == .read) client.bell();
            return false;
        }
        const self = alloc.create(Transfer) catch |err| {
            _ = c.close(fd);
            client.fail(err);
            return false;
        };
        self.* = .{ .list = list, .client = client, .fd = fd, .payload = payload };
        list.append(&self.node);
        const events: c.GIOCondition = if (payload == .read) c.G_IO_IN else c.G_IO_OUT;
        self.watch = c.g_unix_fd_add(fd, events | c.G_IO_HUP | c.G_IO_ERR | c.G_IO_NVAL, ready, self);
        self.timer = c.g_timeout_add_seconds(30, timeout, self);
        if (self.watch == 0 or self.timer == 0) {
            self.finish();
            client.bell();
            return false;
        }
        return true;
    }

    fn cancel(list: *std.DoublyLinkedList) void {
        while (list.first) |node| {
            const self: *Transfer = @fieldParentPtr("node", node);
            self.finish();
        }
    }

    fn finish(self: *Transfer) void {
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
                    const next = @max(4096, bytes.capacity * 2);
                    const capacity = if (next >= limit) limit + 1 else next;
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
            if (self.payload == .read and self.payload.read.items.len != 0) self.client.pasted(self.payload.read.items);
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
