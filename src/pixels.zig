const std = @import("std");
const c = @import("c");
const Allocator = std.mem.Allocator;
const Palette = [256]u32;

pub const max_bytes = 128 * 1024 * 1024;
pub const Error = error{ InvalidData, Unsupported, TooLarge, BadFile, OutOfMemory };

pub const Source = struct {
    format: u32 = 32,
    width: u32 = 0,
    height: u32 = 0,
    medium: u8 = 'd',
    compressed: bool = false,
    size: u32 = 0,
    offset: u32 = 0,
};

pub const Raster = struct {
    width: u32,
    height: u32,
    pixels: []u32,
    // Alpha is preserved in pixels, even when a palette color is black.
    indices: ?[]u8 = null,

    fn init(allocator: Allocator, width: u32, height: u32, indexed: bool) Error!Raster {
        const count = try pixelCount(width, height, indexed);
        const pixels = try allocator.alloc(u32, count);
        errdefer allocator.free(pixels);
        return .{
            .width = width,
            .height = height,
            .pixels = pixels,
            .indices = if (indexed) try allocator.alloc(u8, count) else null,
        };
    }

    pub fn deinit(self: *Raster, allocator: Allocator) void {
        if (self.indices) |indices| allocator.free(indices);
        allocator.free(self.pixels);
        self.* = undefined;
    }

    pub fn bytes(self: *const Raster) usize {
        return self.pixels.len * @sizeOf(u32) + if (self.indices) |indices| indices.len else 0;
    }

    pub fn recolor(self: *Raster, palette: *const Palette) void {
        const indices = self.indices orelse return;
        for (self.pixels, indices) |*pixel, index| {
            pixel.* = indexedPixel(palette[index], @truncate(pixel.* >> 24));
        }
    }

    // File reads, inflate and libpng can all write into the final allocation.
    // Expand backwards so writing an ARGB pixel never clobbers unread input.
    fn convert(self: *Raster, data: []const u8, stride: usize, palette: *const Palette) void {
        var i = self.pixels.len;
        while (i != 0) {
            i -= 1;
            const p = data[i * stride ..];
            if (self.indices) |indices| {
                indices[i] = p[0];
                self.pixels[i] = indexedPixel(palette[p[0]], if (stride == 2) p[1] else 255);
            } else {
                self.pixels[i] = premultiply(p[0], p[1], p[2], if (stride == 4) p[3] else 255);
            }
        }
    }
};

fn pixelCount(width: u32, height: u32, indexed: bool) Error!usize {
    if (width == 0 or height == 0) return error.InvalidData;
    // Cairo's image backend requires both dimensions to fit a signed 16-bit value.
    if (width > 32767 or height > 32767) return error.TooLarge;
    const count = width * height;
    const storage: usize = if (indexed) 5 else 4;
    if (count > max_bytes / storage) return error.TooLarge;
    return count;
}

fn scale(channel: u8, alpha: u8) u32 {
    return (@as(u32, channel) * alpha + 127) / 255;
}

pub fn premultiply(r: u8, g: u8, b: u8, a: u8) u32 {
    return (@as(u32, a) << 24) | (scale(r, a) << 16) | (scale(g, a) << 8) | scale(b, a);
}

fn indexedPixel(color: u32, alpha: u8) u32 {
    return premultiply(@truncate(color >> 16), @truncate(color >> 8), @truncate(color), alpha);
}

pub fn decode(allocator: Allocator, source: Source, data: []const u8, palette: *const Palette) Error!Raster {
    const raw_len = switch (source.format) {
        8, 16, 24, 32 => try pixelCount(source.width, source.height, source.format <= 16) * (source.format / 8),
        100 => blk: {
            if (source.compressed and source.size == 0) return error.InvalidData;
            break :blk @as(usize, 0);
        },
        else => return error.Unsupported,
    };
    switch (source.medium) {
        'd' => {
            if (data.len > max_bytes or source.size > max_bytes) return error.TooLarge;
            return decodeInput(allocator, source, raw_len, .{ .direct = data }, palette);
        },
        'f', 't', 's' => {
            // No distinct failure responses for missing, forbidden, short or malformed local files.
            return decodeFile(allocator, source, raw_len, data, palette) catch return error.BadFile;
        },
        else => return error.Unsupported,
    }
}

const Input = union(enum) {
    direct: []const u8,
    file: struct { fd: c_int, len: usize },
};

fn decodeInput(allocator: Allocator, source: Source, raw_len: usize, input: Input, palette: *const Palette) Error!Raster {
    const len = switch (input) {
        .direct => |data| data.len,
        .file => |file| file.len,
    };
    if (len == 0 or (!source.compressed and raw_len != 0 and len != raw_len)) return error.InvalidData;

    var raster = if (raw_len != 0) try Raster.init(allocator, source.width, source.height, source.format <= 16) else null;
    errdefer if (raster) |*r| r.deinit(allocator);
    var temporary: ?[]u8 = null;
    defer if (temporary) |buf| allocator.free(buf);
    const data = switch (input) {
        .direct => |data| data,
        .file => |file| blk: {
            const dest = if (!source.compressed and raster != null)
                std.mem.sliceAsBytes(raster.?.pixels)[0..len]
            else buf: {
                temporary = try allocator.alloc(u8, len);
                break :buf temporary.?;
            };
            try readExact(file.fd, source.offset, dest);
            break :blk dest;
        },
    };

    if (raster) |*r| {
        const raw = if (source.compressed) try inflateExact(data, std.mem.sliceAsBytes(r.pixels)[0..raw_len]) else data;
        r.convert(raw, source.format / 8, palette);
        return r.*;
    }
    if (!source.compressed) return decodePng(allocator, data, palette);

    // Direct PNG transfers declare the expanded PNG length. For files, S
    // selects the compressed byte range, so the expanded length isn't known.
    if (input == .direct) {
        const png = try allocator.alloc(u8, source.size);
        defer allocator.free(png);
        return decodePng(allocator, try inflateExact(data, png), palette);
    }
    var png: std.ArrayList(u8) = .empty;
    defer png.deinit(allocator);
    try inflatePngFile(allocator, data, &png);
    return decodePng(allocator, png.items, palette);
}

fn inflateExact(data: []const u8, dest: []u8) Error![]u8 {
    var n: c_ulong = dest.len;
    var used: c_ulong = data.len;
    const rc = c.uncompress2(dest.ptr, &n, data.ptr, &used);
    if (rc == c.Z_MEM_ERROR) return error.OutOfMemory;
    if (rc != c.Z_OK or n != dest.len or used != data.len) return error.InvalidData;
    return dest;
}

fn inflatePngFile(allocator: Allocator, data: []const u8, png: *std.ArrayList(u8)) Error!void {
    var stream: c.z_stream = .{ .next_in = @constCast(data.ptr), .avail_in = @intCast(data.len) };
    if (c.inflateInit_(&stream, c.ZLIB_VERSION, @sizeOf(c.z_stream)) != c.Z_OK) return error.OutOfMemory;
    defer _ = c.inflateEnd(&stream);
    while (true) {
        if (png.items.len == max_bytes) return error.TooLarge;
        try png.ensureTotalCapacityPrecise(allocator, @min(max_bytes, @max(4096, png.items.len * 2)));
        const out = png.unusedCapacitySlice();
        stream.next_out = out.ptr;
        stream.avail_out = @intCast(out.len);
        const rc = c.inflate(&stream, c.Z_NO_FLUSH);
        png.items.len += out.len - stream.avail_out;
        if (rc == c.Z_STREAM_END and stream.avail_in == 0) return;
        if (rc == c.Z_MEM_ERROR) return error.OutOfMemory;
        if (rc != c.Z_OK or stream.avail_out != 0) return error.InvalidData;
    }
}

fn decodePng(allocator: Allocator, data: []const u8, palette: *const Palette) Error!Raster {
    var image: c.png_image = .{ .version = c.PNG_IMAGE_VERSION };
    defer c.png_image_free(&image);
    if (c.png_image_begin_read_from_memory(&image, data.ptr, data.len) == 0) return error.InvalidData;
    var raster = try Raster.init(allocator, image.width, image.height, false);
    errdefer raster.deinit(allocator);
    image.format = c.PNG_FORMAT_RGBA;
    if (c.png_image_finish_read(&image, null, raster.pixels.ptr, 0, null) == 0) return error.InvalidData;
    raster.convert(std.mem.sliceAsBytes(raster.pixels), 4, palette);
    return raster;
}

fn readExact(fd: c_int, offset: u32, dest: []u8) Error!void {
    // A sender can truncate a file or SHM object at any time. Don't mmap it.
    var n: usize = 0;
    while (n < dest.len) {
        const got = c.pread(fd, dest.ptr + n, dest.len - n, @intCast(@as(u64, offset) + n));
        if (got < 0 and c.__errno_location().* == c.EINTR) continue;
        if (got <= 0) return error.BadFile;
        n += @intCast(got);
    }
}

// Linux openat2: allow ordinary symlinks for reads but never procfs magic
// links. Cleanup requires a real directory path with no symlinks at all.
const no_magiclinks = 0x02;
const no_symlinks = 0x04;
const no_xdev = 0x01;
fn pin(dir: c_int, name: [*:0]const u8, flags: u64, resolve: u64) Error!c_int {
    const how: extern struct { flags: u64, mode: u64, resolve: u64 } = .{
        .flags = c.O_PATH | c.O_CLOEXEC | flags,
        .mode = 0,
        .resolve = resolve,
    };
    const rc = std.os.linux.syscall4(.openat2, @as(u32, @bitCast(dir)), @intFromPtr(name), @intFromPtr(&how), @sizeOf(@TypeOf(how)));
    return std.math.cast(c_int, rc) orelse error.BadFile;
}

fn ordinaryFilesystem(fd: c_int, shm: bool) bool {
    var fs: c.struct_statfs = undefined;
    if (c.fstatfs(fd, &fs) != 0) return false;
    if (shm) return fs.f_type == c.TMPFS_MAGIC;
    // procfs/sysfs/debugfs and other kernel interfaces can present regular
    // files. Check the pinned inode's filesystem, not an untrusted pathname.
    return switch (fs.f_type) {
        c.TMPFS_MAGIC,
        c.RAMFS_MAGIC,
        c.EXT4_SUPER_MAGIC,
        c.BTRFS_SUPER_MAGIC,
        c.XFS_SUPER_MAGIC,
        c.OVERLAYFS_SUPER_MAGIC,
        c.F2FS_SUPER_MAGIC,
        c.MSDOS_SUPER_MAGIC,
        c.EXFAT_SUPER_MAGIC,
        c.SQUASHFS_MAGIC,
        c.FUSE_SUPER_MAGIC,
        c.NFS_SUPER_MAGIC,
        c.CIFS_SUPER_MAGIC,
        c.SMB2_SUPER_MAGIC,
        c.ECRYPTFS_SUPER_MAGIC,
        c.EROFS_SUPER_MAGIC_V1,
        c.V9FS_MAGIC,
        0x2fc12fc1, // ZFS
        0xca451a4e, // bcachefs
        0x5346544e, // NTFS
        => true,
        else => false,
    };
}

fn shmLeaf(name: [:0]const u8) Error![:0]const u8 {
    const leaf = if (std.mem.startsWith(u8, name, "/")) name[1..] else name;
    if (leaf.len == 0 or leaf.len > c.NAME_MAX or std.mem.findScalar(u8, leaf, '/') != null or
        std.mem.eql(u8, leaf, ".") or std.mem.eql(u8, leaf, "..")) return error.BadFile;
    return leaf;
}

fn decodeFile(allocator: Allocator, source: Source, raw_len: usize, data: []const u8, palette: *const Palette) Error!Raster {
    if (data.len == 0 or data.len >= c.PATH_MAX or std.mem.findScalar(u8, data, 0) != null) return error.BadFile;
    var path: [c.PATH_MAX]u8 = undefined;
    @memcpy(path[0..data.len], data);
    path[data.len] = 0;
    const name = path[0..data.len :0];
    const shm = source.medium == 's';
    const pinned = if (shm) blk: {
        _ = try shmLeaf(name);
        const handle = c.shm_open(name.ptr, c.O_PATH | c.O_CLOEXEC | c.O_NOFOLLOW, 0);
        if (handle < 0) return error.BadFile;
        break :blk handle;
    } else try pin(c.AT_FDCWD, name.ptr, 0, no_magiclinks);
    defer _ = c.close(pinned);
    var st: c.struct_stat = undefined;
    if (c.fstat(pinned, &st) != 0 or st.st_mode & c.S_IFMT != c.S_IFREG or !ordinaryFilesystem(pinned, shm)) return error.BadFile;
    if (shm and (st.st_uid != c.geteuid() or st.st_nlink != 1)) return error.BadFile;
    if (st.st_size <= source.offset) return error.BadFile;
    const available: u64 = @intCast(st.st_size - source.offset);
    const len = if (source.size != 0) source.size else if (!source.compressed and raw_len != 0) raw_len else available;
    if (len > available or len > max_bytes) return error.BadFile;

    // Reopening the original path here would race a rename/symlink swap.
    var buffer: [40]u8 = undefined;
    const proc = std.mem.printSentinel(&buffer, "/proc/self/fd/{d}", .{pinned}, 0) catch unreachable;
    const fd = c.open(proc.ptr, c.O_RDONLY | c.O_CLOEXEC | c.O_NONBLOCK | c.O_NOCTTY);
    if (fd < 0) return error.BadFile;
    defer _ = c.close(fd);
    const result = try decodeInput(allocator, source, raw_len, .{ .file = .{ .fd = fd, .len = @intCast(len) } }, palette);
    if (source.medium == 't' or shm) removeTemporary(name, st, shm);
    return result;
}

fn trustedDirectory(fd: c_int) bool {
    var st: c.struct_stat = undefined;
    if (c.fstat(fd, &st) != 0 or (st.st_uid != 0 and st.st_uid != c.geteuid())) return false;
    return st.st_mode & 0o022 == 0 or st.st_mode & c.S_ISVTX != 0;
}

fn temporaryRoot(path: []const u8) ?[]const u8 {
    const tmp = c.getenv("TMPDIR");
    const roots = [_][]const u8{ "/tmp", "/var/tmp", "/dev/shm", if (tmp == null) "" else std.mem.trimEnd(u8, std.mem.span(tmp), "/") };
    for (roots) |root| {
        if (root.len == 0 or root[0] != '/' or path.len <= root.len or path[root.len] != '/') continue;
        if (std.mem.startsWith(u8, path, root)) return root;
    }
    return null;
}

fn removeTemporary(name: [:0]const u8, original: c.struct_stat, shm: bool) void {
    if (original.st_uid != c.geteuid() or original.st_nlink != 1) return;
    var buf: [c.PATH_MAX]u8 = undefined;
    const root = if (shm) "/dev/shm" else temporaryRoot(name) orelse return;
    const relative = if (shm) shmLeaf(name) catch return else name[root.len + 1 ..];
    if (!shm) {
        if (std.mem.find(u8, relative, "tty-graphics-protocol") == null) return;
        var parts = std.mem.splitScalar(u8, name[1..], '/');
        while (parts.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return;
        }
    }
    @memcpy(buf[0..root.len], root);
    buf[root.len] = 0;
    const dir = pin(c.AT_FDCWD, buf[0..root.len :0].ptr, c.O_DIRECTORY, no_symlinks) catch return;
    defer _ = c.close(dir);
    if (!trustedDirectory(dir)) return;
    const slash = std.mem.findScalarLast(u8, relative, '/');
    const parent = if (slash) |n| blk: {
        @memcpy(buf[0..n], relative[0..n]);
        buf[n] = 0;
        break :blk pin(dir, buf[0..n :0].ptr, c.O_DIRECTORY, no_symlinks | no_xdev) catch return;
    } else dir;
    defer if (parent != dir) {
        _ = c.close(parent);
    };
    if (parent != dir and !trustedDirectory(parent)) return;
    const leaf = if (slash) |n| relative[n + 1 ..] else relative;
    var current: c.struct_stat = undefined;
    if (c.fstatat(parent, leaf.ptr, &current, c.AT_SYMLINK_NOFOLLOW) != 0 or
        current.st_dev != original.st_dev or current.st_ino != original.st_ino or
        current.st_uid != original.st_uid or current.st_nlink != 1) return;
    if (shm) {
        _ = c.shm_unlink(name.ptr);
    } else {
        _ = c.unlinkat(parent, leaf.ptr, 0);
    }
}

const testing = std.testing;
const colors: Palette = @splat(0);
const rgba = "\xff\x64\x01\x80\x0a\x14\x1e\xff";
const rgba_z = "\x78\x9c\xfb\x9f\xc2\xd8\xc0\x25\x22\xf7\x1f\x00\x0e\xe1\x03\x20";
const png_z = "\x78\x9c\xeb\x0c\xf0\x73\xe7\xe5\x92\xe2\x62\x60\x60\xe0\xf5\xf4\x70\x09\x62\x60\x60" ++
    "\x60\x62\x60\x60\x60\xe4\x60\x63\x60\x60\xf8\xa2\x54\xdf\xc5\xc0\xc0\x20\xe8\xe9\xe2\x18" ++
    "\x52\x31\x27\xf9\xc7\xfc\x43\x37\x0e\xa8\x2a\x7d\x97\x67\xe0\x7b\xc4\xac\x70\xff\xa6\xf1" ++
    "\x74\x06\x06\x06\x06\x4f\x57\x3f\x97\x75\x4e\x09\x4d\x00\x4e\x65\x13\x8d";

test "raw RGB and RGBA, zlib and PNG convert to native premultiplied ARGB" {
    var rgb = try decode(testing.allocator, .{ .width = 2, .height = 1, .format = 24 }, "\xff\x64\x01\x0a\x14\x1e", &colors);
    defer rgb.deinit(testing.allocator);
    rgb.recolor(&colors);
    try testing.expectEqualSlices(u32, &.{ 0xffff6401, 0xff0a141e }, rgb.pixels);
    var png: [74]u8 = undefined;
    _ = try inflateExact(png_z, &png);
    const sources = [_]Source{
        .{ .width = 2, .height = 1 },
        .{ .width = 2, .height = 1, .compressed = true },
        .{ .format = 100 },
        .{ .format = 100, .compressed = true, .size = png.len },
    };
    for (sources, [_][]const u8{ rgba, rgba_z, &png, png_z }) |source, data| {
        var r = try decode(testing.allocator, source, data, &colors);
        defer r.deinit(testing.allocator);
        try testing.expectEqual(2, r.width);
        try testing.expectEqual(1, r.height);
        try testing.expectEqualSlices(u32, &.{ 0x80803201, 0xff0a141e }, r.pixels);
        try testing.expectEqual(8, r.bytes());
    }
}

test "indexed images retain the index and original alpha across palette changes" {
    var palette = colors;
    palette[248] = 0xff0000;
    var indexed = try decode(testing.allocator, .{ .format = 8, .width = 2, .height = 1 }, "\xf8\xff", &palette);
    defer indexed.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{ 0xffff0000, 0xff000000 }, indexed.pixels);
    var r = try decode(testing.allocator, .{ .format = 16, .width = 3, .height = 1 }, "\xff\x80\xf8\xff\xf8\x00", &palette);
    defer r.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{ 0x80000000, 0xffff0000, 0 }, r.pixels);
    try testing.expectEqual(15, r.bytes());
    palette[255] = 0x00ff00;
    palette[248] = 0x0000ff;
    r.recolor(&palette);
    try testing.expectEqualSlices(u32, &.{ 0x80008000, 0xff0000ff, 0 }, r.pixels);
}

test "invalid dimensions, wrong byte counts and corrupt compression fail before display" {
    try testing.expectError(error.InvalidData, decode(testing.allocator, .{}, rgba, &colors));
    try testing.expectError(error.TooLarge, decode(testing.allocator, .{ .width = 0xffffffff, .height = 0xffffffff }, rgba, &colors));
    try testing.expectError(error.TooLarge, decode(testing.allocator, .{ .width = 8192, .height = 4096, .format = 8 }, rgba, &colors));
    try testing.expectError(error.Unsupported, decode(testing.allocator, .{ .format = 7 }, rgba, &colors));
    try testing.expectError(error.InvalidData, decode(testing.allocator, .{ .width = 1, .height = 1 }, rgba, &colors));
    try testing.expectError(error.InvalidData, decode(testing.allocator, .{ .format = 100 }, rgba, &colors));
    try testing.expectError(error.InvalidData, decode(testing.allocator, .{ .format = 100, .compressed = true }, png_z, &colors));
    for ([_]u32{ 1, 3 }) |width| {
        try testing.expectError(error.InvalidData, decode(testing.allocator, .{ .width = width, .height = 1, .compressed = true }, rgba_z, &colors));
    }
    const src: Source = .{ .width = 2, .height = 1, .compressed = true };
    try testing.expectError(error.InvalidData, decode(testing.allocator, src, rgba_z ++ "x", &colors));
    try testing.expectError(error.InvalidData, decode(testing.allocator, src, rgba_z[0..15], &colors));
}

test "local failures are indistinguishable and SHM never accepts paths" {
    const src: Source = .{ .medium = 'f', .width = 1, .height = 1, .size = 4 };
    for ([_][]const u8{ "", "/tmp", "/dev/null", "/proc/version", "/proc/self/fd/0", "/sys/kernel/uevent_seqnum", "/dev/null\x00suffix" }) |path| {
        try testing.expectError(error.BadFile, decode(testing.allocator, src, path, &colors));
    }
    const overlong: [256]u8 = @splat('x');
    for ([_][]const u8{ "", "/", "../x", "//name", "dir/x", "/..", ".", &overlong }) |name| {
        try testing.expectError(error.BadFile, decode(testing.allocator, .{ .medium = 's', .width = 1, .height = 1 }, name, &colors));
    }
}

test "temporary cleanup follows neither traversal nor symlinks; reads honor S and O" {
    var template = "/tmp/zoot-pixels-XXXXXX".*;
    const directory = c.mkdtemp(&template) orelse return error.CreateDirectory;
    defer _ = c.rmdir(directory);
    const root = std.mem.span(directory);
    var a: [256]u8 = undefined;
    var b: [256]u8 = undefined;
    var d: [256]u8 = undefined;
    const file = try std.mem.printSentinel(&a, "{s}/image", .{root}, 0);
    const link = try std.mem.printSentinel(&b, "{s}/tty-graphics-protocol-link", .{root}, 0);
    const nested = try std.mem.printSentinel(&d, "{s}/tty-graphics-protocol", .{root}, 0);
    const fd = c.open(file.ptr, c.O_CREAT | c.O_EXCL | c.O_RDWR, @as(c_uint, 0o600));
    try testing.expect(fd >= 0);
    defer _ = c.close(fd);
    defer _ = c.unlink(file.ptr);
    try testing.expectEqual(8, c.write(fd, rgba, 8));
    try testing.expectEqual(0, c.symlink(file.ptr, link.ptr));
    defer _ = c.unlink(link.ptr);
    try testing.expectEqual(0, c.mkdir(nested.ptr, 0o700));
    defer _ = c.rmdir(nested.ptr);
    var x: [256]u8 = undefined;
    const traversal = try std.mem.printSentinel(&x, "{s}/../image", .{nested}, 0);
    const src: Source = .{ .medium = 't', .width = 1, .height = 1, .offset = 4, .size = 4 };
    for ([_][:0]const u8{ link, traversal, file }) |path| {
        var r = try decode(testing.allocator, src, path, &colors);
        defer r.deinit(testing.allocator);
        try testing.expectEqual(0xff0a141e, r.pixels[0]);
        try testing.expectEqual(0, c.access(path.ptr, c.F_OK));
    }
    var short = src;
    short.offset = 5;
    try testing.expectError(error.BadFile, decode(testing.allocator, short, file, &colors));
    try testing.expectEqual(0, c.unlink(link.ptr));
    try testing.expectEqual(0, c.symlink(root.ptr, link.ptr));
    const through_dir = try std.mem.printSentinel(&x, "{s}/image", .{link}, 0);
    var via_dir = try decode(testing.allocator, src, through_dir, &colors);
    defer via_dir.deinit(testing.allocator);
    try testing.expectEqual(0, c.access(file.ptr, c.F_OK));
    try testing.expectEqual(0, c.unlink(link.ptr));
    try testing.expectEqual(0, c.mkfifo(link.ptr, 0o600));
    try testing.expectError(error.BadFile, decode(testing.allocator, src, link, &colors));
    try testing.expectEqual(0, c.rename(file.ptr, link.ptr));
    var r = try decode(testing.allocator, src, link, &colors);
    defer r.deinit(testing.allocator);
    try testing.expectEqual(-1, c.access(link.ptr, c.F_OK));
    try testing.expect(temporaryRoot("/tmp-fake/tty-graphics-protocol") == null);
}

test "POSIX SHM with either name form reads a compressed PNG range and unlinks it" {
    var template = "/tmp/zoot-shm-XXXXXX".*;
    const directory = c.mkdtemp(&template) orelse return error.CreateDirectory;
    defer _ = c.rmdir(directory);
    const name = std.mem.span(directory)[4..];
    for ([_][:0]const u8{ name, name[1..] }) |path| {
        const fd = c.shm_open(name.ptr, c.O_RDWR | c.O_CREAT | c.O_EXCL, 0o600);
        try testing.expect(fd >= 0);
        defer _ = c.close(fd);
        defer _ = c.shm_unlink(name.ptr);
        try testing.expectEqual(@as(isize, png_z.len + 2), c.write(fd, "x" ++ png_z ++ "y", png_z.len + 2));
        const src: Source = .{ .format = 100, .medium = 's', .compressed = true, .offset = 1, .size = png_z.len };
        var r = try decode(testing.allocator, src, path, &colors);
        defer r.deinit(testing.allocator);
        try testing.expectEqualSlices(u32, &.{ 0x80803201, 0xff0a141e }, r.pixels);
        try testing.expectError(error.BadFile, decode(testing.allocator, src, path, &colors));
    }
}
