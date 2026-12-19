const std = @import("std");
const c = @import("c");
const Terminal = @import("zoot").Terminal;
const Pty = @This();

fd: c_int,
pid: c.pid_t,
written: usize = 0,

pub fn environment(directory: ?[:0]const u8, term: [:0]const u8) ![*c][*c]u8 {
    // Zig retains the original environ slice for lazy I/O initialization.
    // In-place unsetenv would leave null entries inside that slice.
    var env = c.g_get_environ();
    errdefer c.g_strfreev(env);
    if (directory) |path| {
        if (c.chdir(path.ptr) != 0) return error.InvalidDirectory;
        var cwd: [c.PATH_MAX]u8 = undefined;
        if (c.getcwd(&cwd, cwd.len) == null) return error.InvalidDirectory;
        env = c.g_environ_setenv(env, "PWD", &cwd, 1);
    }
    // Do not leak another emulator's control socket or feature indicators.
    for ([_][*:0]const u8{ "KITTY_WINDOW_ID", "KITTY_PID", "KITTY_PUBLIC_KEY", "KITTY_LISTEN_ON", "KITTY_INSTALLATION_DIR", "VTE_VERSION", "WEZTERM_PANE", "WEZTERM_UNIX_SOCKET", "XTERM_VERSION", "WINDOWID", "COLUMNS", "LINES" }) |key| env = c.g_environ_unsetenv(env, key);
    env = c.g_environ_setenv(env, "TERM", term.ptr, 1);
    env = c.g_environ_setenv(env, "COLORTERM", "truecolor", 1);
    env = c.g_environ_setenv(env, "TERM_PROGRAM", "zoot", 1);
    return c.g_environ_setenv(env, "TERM_PROGRAM_VERSION", Terminal.version.ptr, 1);
}

fn dimensions(term: *Terminal) c.struct_winsize {
    const cells = &term.screen().cells;
    return .{ .ws_row = @intCast(cells.rows), .ws_col = @intCast(cells.cols), .ws_xpixel = @intCast(@min(65535, cells.cols * term.size.width)), .ws_ypixel = @intCast(@min(65535, cells.rows * term.size.height)) };
}

pub fn spawn(alloc: std.mem.Allocator, command: []const [:0]const u8, env: [*c][*c]u8, term: *Terminal) !Pty {
    const count = @max(1, command.len);
    const argv = try alloc.alloc([*c]u8, count + 1);
    defer alloc.free(argv);
    if (command.len == 0) {
        const shell = c.getenv("SHELL");
        argv[0] = if (shell != null and shell[0] != 0) shell else @constCast("/bin/sh");
    } else {
        for (command, 0..) |arg, i| argv[i] = @constCast(arg.ptr);
    }
    argv[count] = null;
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC) < 0) return error.Pipe;
    defer _ = c.close(pipe[0]);
    var fd: c_int = undefined;
    var size = dimensions(term);
    const pid = c.forkpty(&fd, null, null, &size);
    if (pid == 0) {
        _ = c.close(pipe[0]);
        var mask: c.sigset_t = undefined;
        _ = c.sigemptyset(&mask);
        _ = c.sigprocmask(c.SIG_SETMASK, &mask, null);
        for ([_]c_int{ c.SIGHUP, c.SIGPIPE, c.SIGINT, c.SIGQUIT, c.SIGTERM, c.SIGCHLD }) |sig| _ = c.signal(sig, null);
        var attrs: c.struct_termios = undefined;
        if (c.tcgetattr(0, &attrs) == 0) {
            attrs.c_iflag |= c.IUTF8;
            _ = c.tcsetattr(0, c.TCSANOW, &attrs);
        }
        _ = c.execvpe(argv[0], argv.ptr, env);
        const err = c.__errno_location().*;
        _ = c.write(pipe[1], &err, @sizeOf(c_int));
        c._exit(if (err == c.ENOENT) 127 else 126);
    }
    _ = c.close(pipe[1]);
    if (pid < 0) return error.ForkPty;
    errdefer {
        _ = c.close(fd);
        _ = c.kill(pid, c.SIGHUP);
        _ = c.waitpid(pid, null, 0);
    }
    var failure: c_int = 0;
    while (true) {
        const n = c.read(pipe[0], &failure, @sizeOf(c_int));
        if (n == 0) break;
        if (n < 0 and c.__errno_location().* == c.EINTR) continue;
        if (n < 0) return error.Pipe;
        std.log.err("{s}: {s}", .{ std.mem.span(argv[0]), std.mem.span(c.strerror(failure)) });
        return if (failure == c.ENOENT) error.CommandNotFound else error.ExecFailed;
    }
    if (c.fcntl(fd, c.F_SETFD, @as(c_int, c.FD_CLOEXEC)) < 0 or c.fcntl(fd, c.F_SETFL, @as(c_int, c.O_NONBLOCK)) < 0) return error.PtyFlags;
    return .{ .fd = fd, .pid = pid };
}

pub fn close(self: *Pty) void {
    _ = c.close(self.fd);
    if (self.pid > 0) {
        _ = c.kill(-self.pid, c.SIGHUP);
        _ = c.waitpid(self.pid, null, c.WNOHANG);
    }
}

pub fn resize(self: *Pty, term: *Terminal) void {
    var size = dimensions(term);
    _ = c.ioctl(self.fd, c.TIOCSWINSZ, &size);
}

pub const ReadResult = enum { ready, drained, closed };

pub fn read(self: *Pty, term: *Terminal) !ReadResult {
    var buf: [32768]u8 = undefined;
    // The PTY often returns only a few KiB per read. Drain a short burst
    // before drawing a half-written viewport, but yield to Wayland on a sustained
    // stream and flush terminal queries as soon as they arrive.
    const deadline = c.g_get_monotonic_time() + 5_000;
    const queued = term.replies.items.len;
    while (true) {
        const n = c.read(self.fd, &buf, buf.len);
        if (n == 0) return .closed;
        if (n < 0) switch (c.__errno_location().*) {
            c.EINTR => continue,
            c.EAGAIN => return .drained,
            c.EIO => return .closed,
            else => return error.ReadPty,
        };
        try term.feed(buf[0..@intCast(n)]);
        if (term.replies.items.len > 8 * 1024 * 1024) return error.OutputQueueFull;
        if (term.replies.items.len != queued or c.g_get_monotonic_time() >= deadline) return .ready;
    }
}

/// Never block the GUI when the child stops reading or the user pastes a
/// large selection. A write watch resumes at the first unwritten byte.
pub fn flush(self: *Pty, term: *Terminal) !bool {
    const queue = &term.replies;
    while (self.written < queue.items.len) {
        const pending = queue.items[self.written..];
        const n = c.write(self.fd, pending.ptr, pending.len);
        if (n < 0) switch (c.__errno_location().*) {
            c.EINTR => continue,
            c.EAGAIN => {
                if (self.written > 65536) {
                    @memmove(queue.items[0..pending.len], pending);
                    queue.items.len = pending.len;
                    self.written = 0;
                }
                return false;
            },
            c.EIO => break,
            else => return error.WritePty,
        };
        self.written += @intCast(n);
    }
    self.written = 0;
    if (queue.capacity > 65536) queue.clearAndFree(term.alloc) else queue.clearRetainingCapacity();
    return true;
}
