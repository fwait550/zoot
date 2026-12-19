//! Kitty OSC 5522 read responses and single-use paste events. All bytes
//! returned to the PTY other than fixed metadata and filtered IDs are base64.
const std = @import("std");
const c = @import("c");
const Terminal = @import("zoot").Terminal;
const b64 = std.base64.standard;
const prefix = "\x1b]5522;type=read:status=";
const st = "\x1b\\";

// Use one canonical text type regardless of the Wayland source spelling.
pub const types = [_][:0]const u8{ "text/plain", "image/png", "image/jpeg", "image/webp", "image/gif" };
pub const Mask = u8;
pub const text: Mask = 1;
pub const png: Mask = 2;

pub fn mask(name: []const u8) Mask {
    for (types, 0..) |mime, i| {
        if (std.mem.eql(u8, name, mime)) return @as(Mask, 1) << @intCast(i);
    }
    return 0;
}

pub const Grant = struct {
    expires: i64 = 0,
    primary: bool = false,
    password: [24]u8 = undefined,

    pub fn issue(self: *Grant, primary: bool) !void {
        var random: [18]u8 = undefined;
        if (c.getentropy(&random, random.len) != 0) return error.NoEntropy;
        _ = b64.Encoder.encode(&self.password, &random);
        self.primary = primary;
        self.expires = c.g_get_monotonic_time() + 5_000_000;
    }

    pub fn consume(self: *Grant, request: *const Request) bool {
        if (self.expires <= c.g_get_monotonic_time() or self.primary != request.primary or
            !request.named or !std.mem.eql(u8, &self.password, request.password)) return false;
        self.expires = 0;
        return true;
    }
};

pub const Request = struct {
    primary: bool = false,
    named: bool = false,
    password: []const u8 = "",
    list: bool = false,
    wanted: Mask = 0,
    id: Id = .{},

    fn decode(buf: []u8, payload: []const u8) ?[]const u8 {
        const n = b64.Decoder.calcSizeForSlice(payload) catch return null;
        if (n == 0 or n > buf.len) return null;
        b64.Decoder.decode(buf[0..n], payload) catch return null;
        return buf[0..n];
    }

    pub fn parse(packet: []const u8) ?Request {
        var buf: [512]u8 = undefined;
        const semi = std.mem.findScalar(u8, packet, ';') orelse packet.len;
        var fields = std.mem.splitScalar(u8, packet[0..semi], ':');
        var req: Request = .{};
        var read = false;
        while (fields.next()) |field| {
            if (std.mem.eql(u8, field, "type=read")) {
                read = true;
            } else if (std.mem.startsWith(u8, field, "loc=")) {
                if (!std.mem.eql(u8, field[4..], "primary")) return null;
                req.primary = true;
            } else if (std.mem.startsWith(u8, field, "pw=")) {
                req.password = field[3..];
            } else if (std.mem.startsWith(u8, field, "name=")) {
                const name = decode(&buf, field[5..]) orelse return null;
                req.named = std.unicode.utf8ValidateSlice(name);
            } else if (std.mem.startsWith(u8, field, "id=")) {
                for (field[3..]) |ch| {
                    if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, "-_+.", ch) == null) continue;
                    if (req.id.len == req.id.bytes.len) return null;
                    req.id.bytes[req.id.len] = ch;
                    req.id.len += 1;
                }
            } else if (std.mem.startsWith(u8, field, "status=")) return null;
        }
        if (!read or semi == packet.len) return null;
        const payload = decode(&buf, packet[semi + 1 ..]) orelse return null;
        req.list = std.mem.eql(u8, payload, ".");
        var words = std.mem.tokenizeAny(u8, payload, " \t\r\n");
        while (words.next()) |word| req.wanted |= mask(word);
        return req;
    }
};

pub const Id = struct {
    bytes: [64]u8 = undefined,
    len: u8 = 0,

    // Reserve each packet once, including its terminator.
    fn header(self: *const Id, term: *Terminal, status: []const u8, extra: usize) !void {
        const out = &term.replies;
        try out.ensureUnusedCapacity(term.alloc, prefix.len + status.len + ":id=".len + self.len + extra + st.len);
        out.appendSliceAssumeCapacity(prefix);
        out.appendSliceAssumeCapacity(status);
        if (self.len != 0) {
            out.appendSliceAssumeCapacity(":id=");
            out.appendSliceAssumeCapacity(self.bytes[0..self.len]);
        }
    }

    pub fn result(self: *const Id, term: *Terminal, status: []const u8) !void {
        try self.header(term, status, 0);
        term.replies.appendSliceAssumeCapacity(st);
    }

    pub fn data(self: *const Id, term: *Terminal, mime: []const u8, bytes: []const u8) !void {
        const m = b64.Encoder.calcSize(mime.len);
        const n = b64.Encoder.calcSize(bytes.len);
        try self.header(term, "DATA:mime=", m + 1 + n);
        const out = &term.replies;
        _ = b64.Encoder.encode(out.addManyAsSliceAssumeCapacity(m), mime);
        out.appendAssumeCapacity(';');
        _ = b64.Encoder.encode(out.addManyAsSliceAssumeCapacity(n), bytes);
        out.appendSliceAssumeCapacity(st);
    }

    pub fn list(self: *const Id, term: *Terminal, available: Mask, grant: ?*const Grant) !void {
        try self.header(term, "OK", ":loc=primary:pw=".len + @sizeOf(@FieldType(Grant, "password")));
        if (grant) |token| {
            if (token.primary) term.replies.appendSliceAssumeCapacity(":loc=primary");
            term.replies.appendSliceAssumeCapacity(":pw=");
            term.replies.appendSliceAssumeCapacity(&token.password);
        }
        term.replies.appendSliceAssumeCapacity(st);
        var names: [128]u8 = undefined;
        var len: usize = 0;
        var remaining = available;
        while (remaining != 0) : (remaining &= remaining - 1) {
            const mime = types[@ctz(remaining)];
            if (len != 0) {
                names[len] = ' ';
                len += 1;
            }
            @memcpy(names[len..][0..mime.len], mime);
            len += mime.len;
        }
        try self.data(term, ".", names[0..len]);
        try self.result(term, "DONE");
    }
};

test "read requests reject damaged payloads and filter multiplexing IDs" {
    try std.testing.expect(Request.parse("type=read;***=") == null);
    try std.testing.expect(Request.parse("type=read;Lg") == null);
    try std.testing.expect(Request.parse("type=read:status=DATA;Lg==") == null);
    try std.testing.expect(Request.parse("type=write;aW1hZ2UvcG5n") == null);
    const req = Request.parse("id=3+4!\x07:type=read;aW1hZ2UvcG5nIHRleHQvcGxhaW4=").?;
    try std.testing.expectEqualStrings("3+4", req.id.bytes[0..req.id.len]);
    try std.testing.expectEqual(text | png, req.wanted);
}

test "primary password cannot read the regular clipboard or be reused after expiry" {
    var grant: Grant = .{};
    try grant.issue(true);
    var req: Request = .{ .password = &grant.password, .named = true };
    try std.testing.expect(!grant.consume(&req));
    req.primary = true;
    req.named = false;
    try std.testing.expect(!grant.consume(&req));
    req.named = true;
    grant.expires = c.g_get_monotonic_time() - 1;
    try std.testing.expect(!grant.consume(&req));
}
