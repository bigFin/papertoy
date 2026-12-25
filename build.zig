const std = @import("std");

const Scanner = @import("zig-wayland").Scanner;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const pw_includes = if (target.result.os.tag == .linux)
        b.run(&.{ "pkg-config", "--cflags-only-I", "libpipewire-0.3" })
    else
        "";

    // The pinned Zig scanner cannot generate the new server error helpers
    // from Wayland 1.26's XML. PaperToy uses the older client protocol subset.
    const scanner = Scanner.create(b, .{ .wayland_xml = b.path("protocols/wayland.xml") });
    const wayland = b.createModule(.{ .root_source_file = scanner.result });

    scanner.addSystemProtocol("stable/xdg-shell/xdg-shell.xml");
    scanner.addSystemProtocol("staging/fractional-scale/fractional-scale-v1.xml");
    scanner.addSystemProtocol("stable/viewporter/viewporter.xml");
    scanner.addCustomProtocol(b.path("protocols/wlr-layer-shell-unstable-v1.xml"));
    scanner.generate("wl_compositor", 4);
    scanner.generate("wl_output", 4);
    scanner.generate("wl_seat", 5);
    scanner.generate("wl_shm", 1);
    scanner.generate("zwlr_layer_shell_v1", 1);
    scanner.generate("wp_fractional_scale_manager_v1", 1);
    scanner.generate("wp_viewporter", 1);

    const zgl = b.dependency("zgl", .{
        .target = target,
        .optimize = optimize,
    });

    const zig_args = b.dependency("zig-args", .{
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "papertoy",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
        // x86_64 backend doesn't support tail calls yet and zgl uses them.
        .use_llvm = true,
    });
    exe.root_module.addImport("wayland", wayland);
    exe.root_module.addImport("zgl", zgl.module("zgl"));
    exe.root_module.addImport("zig-args", zig_args.module("args"));
    exe.linkLibC();
    exe.linkSystemLibrary("wayland-client");
    exe.linkSystemLibrary("wayland-egl");
    exe.linkSystemLibrary("EGL");
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    const exe_unit_tests = b.addTest(.{
        .name = "run unit tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe_unit_tests.root_module.addImport("wayland", wayland);
    exe_unit_tests.root_module.addImport("zgl", zgl.module("zgl"));
    exe_unit_tests.root_module.addImport("zig-args", zig_args.module("args"));
    exe_unit_tests.linkLibC();
    exe_unit_tests.linkSystemLibrary("wayland-client");
    exe_unit_tests.linkSystemLibrary("wayland-egl");
    exe_unit_tests.linkSystemLibrary("EGL");
    for ([_]*std.Build.Step.Compile{ exe, exe_unit_tests }) |artifact| {
        // pkg-config names are lowercase; their metadata links X11, Xrandr and Xext.
        artifact.root_module.linkSystemLibrary("x11", .{ .use_pkg_config = .force });
        artifact.root_module.linkSystemLibrary("xrandr", .{ .use_pkg_config = .force });
        artifact.root_module.linkSystemLibrary("xext", .{ .use_pkg_config = .force });
        artifact.root_module.linkSystemLibrary("xrender", .{ .use_pkg_config = .force }); // Xrandr.h includes Xrender.h.
        artifact.linkSystemLibrary("png");
        artifact.root_module.linkSystemLibrary("utf8proc", .{ .preferred_link_mode = .static });
        artifact.addCSourceFile(.{ .file = b.path("src/png_reader.c") });
        if (target.result.os.tag == .linux) artifact.linkSystemLibrary("dl");
        var includes = std.mem.tokenizeAny(u8, pw_includes, " \r\n\t");
        var c_flags: std.ArrayList([]const u8) = .empty;
        while (includes.next()) |flag| {
            if (!std.mem.startsWith(u8, flag, "-I")) continue;
            const path = flag[2..];
            artifact.root_module.addSystemIncludePath(.{ .cwd_relative = path });
            // A DWARF reference to the headers would pull PipeWire into the
            // default Nix closure even though the executable does not link it.
            c_flags.append(b.allocator, b.fmt("-ffile-prefix-map={s}=/usr/include/{s}", .{ path, std.fs.path.basename(path) })) catch @panic("out of memory");
        }
        artifact.addCSourceFile(.{ .file = b.path("src/pipewire_capture.c"), .flags = c_flags.items });
    }
    const run_exe_unit_tests = b.addRunArtifact(exe_unit_tests);
    run_exe_unit_tests.setEnvironmentVariable("PAPERTOY_DEFAULT_SHADER", "test-shader.glsl");

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_exe_unit_tests.step);
}
