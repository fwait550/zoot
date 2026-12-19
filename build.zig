const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Keep the compact profile available with --release=small.
    const requested = b.option(std.builtin.Optimize, "optimize", "Optimization mode (default: ReleaseFast)");
    const optimize: std.builtin.Optimize = requested orelse switch (b.graph.release_mode) {
        .off, .any, .fast => .fast,
        .small => .small,
        .safe => .safe,
    };
    const strip = b.option(bool, "strip", "Strip debug information from the executable") orelse (optimize != .debug);
    const bindings = b.addTranslateC(.{
        .root_source_file = b.path("src/native.h"),
        .target = target,
        .optimize = optimize,
    });
    for ([_][]const u8{ "wayland-client", "wayland-cursor", "xkbcommon", "pangocairo", "libpng", "zlib" }) |lib|
        bindings.linkSystemLibrary(lib, .{ .use_pkg_config = .force });
    const native = bindings.createModule();
    native.linkSystemLibrary("util", .{ .use_pkg_config = .no });
    // The pinned upstream XML files include their licenses. Only the protocol
    // metadata is compiled as C; the client and listeners are Zig.
    const headers = b.addWriteFiles();
    for ([_][]const u8{ "xdg-shell", "xdg-decoration-unstable-v1", "text-input-unstable-v3", "primary-selection-unstable-v1", "xdg-system-bell-v1", "viewporter", "fractional-scale-v1" }) |name| {
        const xml = b.path(b.fmt("src/protocol/{s}.xml", .{name}));
        const header = b.addSystemCommand(&.{ "wayland-scanner", "client-header" });
        header.addFileArg(xml);
        const filename = b.fmt("{s}.h", .{name});
        _ = headers.addCopyFile(header.addOutputFileArg(filename), filename);
        const code = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
        code.addFileArg(xml);
        native.addCSourceFile(.{ .file = code.addOutputFileArg(b.fmt("{s}.c", .{name})) });
    }
    bindings.addIncludePath(headers.getDirectory());

    const app = sourceModules(b, native, .{ .target = target, .optimize = optimize, .strip = strip }, .app);
    const exe = b.addExecutable(.{ .name = "zoot", .root_module = app.client });
    b.installArtifact(exe);
    b.installFile("zoot.ini", "share/zoot/zoot.ini");

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Launch the terminal").dependOn(&run.step);

    const bench = b.createModule(.{ .root_source_file = b.path("src/bench.zig"), .target = target, .optimize = optimize });
    bench.addImport("zoot", app.core);
    bench.addImport("c", native);
    const measure = b.addRunArtifact(b.addExecutable(.{ .name = "zoot-bench", .root_module = bench }));
    measure.has_side_effects = true;
    b.step("bench", "Measure terminal workloads without a compositor").dependOn(&measure.step);

    const tests = b.step("test", "Run terminal and client tests");
    const units = sourceModules(b, native, .{ .target = target, .optimize = requested orelse .debug }, .tests);
    for ([_]*std.Build.Module{ units.core, units.client }) |mod| {
        const unit_tests = b.addTest(.{ .root_module = mod });
        tests.dependOn(&b.addRunArtifact(unit_tests).step);
    }
}

const Modules = struct { core: *std.Build.Module, client: *std.Build.Module };

fn sourceModules(b: *std.Build, native: *std.Build.Module, options: std.Build.Module.CreateOptions, kind: enum { app, tests }) Modules {
    var opts = options;
    opts.root_source_file = b.path("src/root.zig");
    const core = if (kind == .app) b.addModule("zoot", opts) else b.createModule(opts);
    core.addImport("c", native);
    const metadata = b.addOptions();
    metadata.addOption([:0]const u8, "version", @import("build.zig.zon").version);
    core.addOptions("metadata", metadata);
    opts.root_source_file = b.path("src/main.zig");
    const client = b.createModule(opts);
    client.addImport("c", native);
    client.addImport("zoot", core);
    return .{ .core = core, .client = client };
}
