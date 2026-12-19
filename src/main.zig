const std = @import("std");
const c = @import("c");
const Client = @import("client.zig");
const Pty = @import("pty.zig");
const Config = @import("config.zig");

const usage =
    \\Usage: zoot [OPTIONS] [-- | -e] [COMMAND [ARG...]]
    \\Open a Wayland terminal running COMMAND or $SHELL.
    \\
    \\  -W, --window-size-chars COLSxROWS  Initial grid (default 90x28)
    \\  -c, --config FILE                  Read FILE instead of $XDG_CONFIG_HOME/zoot/zoot.ini
    \\  -f, --font FONT                    Override configured Pango font (default Monospace 12)
    \\  -T, --title TITLE                  Initial window title
    \\  -D, --working-directory DIR        Start the command in DIR
    \\  -t, --term TERM                    TERM (default xterm-256color)
    \\  -H, --hold                         Keep the window after the command exits
    \\  -m, --maximized                    Start maximized
    \\  -F, --fullscreen                   Start fullscreen
    \\  -h, --help                         Show this help
    \\  -v, --version                      Show the version
    \\
    \\Ctrl+Shift+C/V: copy/paste    Shift+PageUp/PageDown: history
    \\Ctrl+Shift++/-: zoom          Ctrl+0: reset font size
    \\Ctrl+Shift+O: show link labels; type a label to open, Esc to cancel
    \\Shift+drag: select with mouse reporting on
;

const aliases = std.StaticStringMap(u8).initComptime(.{
    .{ "--help", 'h' },              .{ "--version", 'v' },           .{ "--hold", 'H' },
    .{ "--maximized", 'm' },         .{ "--fullscreen", 'F' },        .{ "--config", 'c' },
    .{ "--font", 'f' },              .{ "--window-size-chars", 'W' }, .{ "--title", 'T' },
    .{ "--working-directory", 'D' }, .{ "--term", 't' },
});

const Options = struct {
    window: Client.Options = .{},
    config_path: ?[:0]const u8 = null,
    font: ?[:0]const u8 = null,
    directory: ?[:0]const u8 = null,
    term: [:0]const u8 = "xterm-256color",
    action: enum { run, help, version } = .run,

    fn parse(args: []const [:0]const u8) !Options {
        var opts: Options = .{};
        var i: usize = 0;
        while (i < args.len) {
            const arg = args[i];
            if (!std.mem.startsWith(u8, arg, "-")) break;
            i += 1;
            const end = std.mem.findScalar(u8, arg, '=') orelse arg.len;
            const key = if (end == 2) arg[1] else aliases.get(arg[0..end]) orelse return error.UnknownOption;
            if (std.mem.findScalar(u8, "cfWTDt", key) == null) {
                if (end != arg.len) return error.UnknownOption;
                switch (key) {
                    '-', 'e' => {
                        if (key == 'e' and i == args.len) return error.MissingCommand;
                        break;
                    },
                    'h' => return .{ .action = .help },
                    'v' => return .{ .action = .version },
                    'H' => opts.window.hold = true,
                    'm' => opts.window.state = .maximized,
                    'F' => opts.window.state = .fullscreen,
                    else => return error.UnknownOption,
                }
                continue;
            }
            const value = if (end < arg.len) arg[end + 1 ..] else blk: {
                if (i == args.len) return error.MissingValue;
                i += 1;
                break :blk args[i - 1];
            };
            if (value.len == 0) return error.MissingValue;
            switch (key) {
                'c' => opts.config_path = value,
                'f' => opts.font = value,
                'T' => opts.window.title = value,
                'D' => opts.directory = value,
                't' => opts.term = value,
                'W' => {
                    const x = std.mem.findScalar(u8, value, 'x') orelse return error.InvalidSize;
                    const cols = std.fmt.parseInt(u16, value[0..x], 10) catch return error.InvalidSize;
                    const rows = std.fmt.parseInt(u16, value[x + 1 ..], 10) catch return error.InvalidSize;
                    if (cols == 0 or rows == 0 or cols > 1024 or rows > 512) return error.InvalidSize;
                    opts.window.cols = cols;
                    opts.window.rows = rows;
                },
                else => unreachable,
            }
        }
        opts.window.command = args[i..];
        return opts;
    }
};

pub const std_options: std.Options = .{ .logFn = log };

fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    const color = c.getenv("NO_COLOR") == null and (c.isatty(c.STDERR_FILENO) != 0 or c.getenv("CLICOLOR_FORCE") != null);
    var out = std.Io.Writer.Allocating.init(std.heap.c_allocator);
    defer out.deinit();
    std.log.defaultLogFileTerminal(level, scope, format, args, .{
        .writer = &out.writer,
        .mode = if (color) .escape_codes else .no_color,
    }) catch {
        _ = c.fputs("zoot: unable to format diagnostic\n", c.stderr);
        return;
    };
    const msg = out.written();
    _ = c.fwrite(msg.ptr, 1, msg.len, c.stderr);
}

pub fn main(init: std.process.Init.Minimal) !u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const args = try init.args.toSlice(alloc);
    var opts = Options.parse(args[1..]) catch |err| {
        _ = c.fprintf(c.stderr, "zoot: %s\n%s\n", @errorName(err).ptr, usage.ptr);
        return 2;
    };
    switch (opts.action) {
        .help => {
            _ = c.puts(usage);
            return 0;
        },
        .version => {
            _ = c.puts("zoot " ++ @import("zoot").Terminal.version);
            return 0;
        },
        .run => {},
    }
    opts.window.config = Config.load(alloc, init.environ, opts.config_path) catch return 2;
    if (opts.font) |font| opts.window.config.font = font;
    const env = Pty.environment(opts.directory, opts.term) catch |err| {
        std.log.err("cannot prepare child environment: {s}", .{@errorName(err)});
        return 1;
    };
    defer c.g_strfreev(env);
    _ = c.setlocale(c.LC_CTYPE, "");
    _ = c.signal(c.SIGPIPE, c.SIG_IGN);
    return Client.run(std.heap.c_allocator, opts.window, env) catch |err| switch (err) {
        error.WaylandConnection => {
            std.log.err("cannot open display (a Wayland session is required)", .{});
            return 1;
        },
        error.CommandNotFound => 127,
        error.ExecFailed => 126,
        else => |other| return other,
    };
}

test "child arguments pass through untouched and server flags are not accepted" {
    const opts = try Options.parse(&.{ "--window-size-chars=80x24", "-H", "-e", "sh", "-c", "echo --help" });
    try std.testing.expectEqualStrings("echo --help", opts.window.command[2]);
    try std.testing.expect(opts.window.cols == 80 and opts.window.rows == 24 and opts.window.hold);
    try std.testing.expectError(error.InvalidSize, Options.parse(&.{ "-W", "0x40" }));
    try std.testing.expectError(error.UnknownOption, Options.parse(&.{"--server"}));
}

test {
    _ = @import("input.zig");
    _ = @import("clipboard.zig");
    _ = @import("keyboard.zig");
    _ = @import("selection.zig");
    _ = @import("box.zig");
    _ = @import("render.zig");
    _ = @import("cursor.zig");
    _ = @import("links.zig");
    _ = Config;
}
