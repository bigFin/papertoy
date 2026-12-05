//! Private desktop GL helper. Never ask EGL for its default display.
const std = @import("std");
const gl = @import("zgl");
const shader = @import("shader.zig");
const Shader = shader.Shader;
const RenderTarget = @import("postprocess.zig").RenderTarget;
const egl = @cImport({
    @cInclude("EGL/egl.h");
    @cInclude("EGL/eglext.h");
});

fn proc(_: void, name: [:0]const u8) ?gl.binding.FunctionPointer {
    return egl.eglGetProcAddress(name);
}

const Mode = enum { validate, preview, live, live_gpu };
const preview_size: shader.Resolution = .{ .width = 384, .height = 216 };
const preview_header = "papertoy-preview/1 384 216 rgba8\n";
const live_header = "papertoy-live/1 384 216 rgba8\n";

fn check(source: []const u8, mode: Mode) !void {
    const display = egl.eglGetPlatformDisplay(egl.EGL_PLATFORM_SURFACELESS_MESA, null, null) orelse return error.NoSurfacelessDisplay;
    if (egl.eglInitialize(display, null, null) == egl.EGL_FALSE) return error.EglInitialize;
    defer _ = egl.eglTerminate(display);
    if (egl.eglBindAPI(egl.EGL_OPENGL_API) == egl.EGL_FALSE) return error.DesktopGLUnavailable;
    var config: egl.EGLConfig = null;
    var count: egl.EGLint = 0;
    if (egl.eglChooseConfig(display, &[_]egl.EGLint{ egl.EGL_SURFACE_TYPE, egl.EGL_PBUFFER_BIT, egl.EGL_RENDERABLE_TYPE, egl.EGL_OPENGL_BIT, egl.EGL_NONE }, &config, 1, &count) == egl.EGL_FALSE or count != 1) return error.NoCoreConfig;
    const context = egl.eglCreateContext(display, config, null, &[_]egl.EGLint{ egl.EGL_CONTEXT_MAJOR_VERSION, 3, egl.EGL_CONTEXT_MINOR_VERSION, 3, egl.EGL_CONTEXT_OPENGL_PROFILE_MASK, egl.EGL_CONTEXT_OPENGL_CORE_PROFILE_BIT, egl.EGL_NONE }) orelse return error.NoCoreContext;
    defer _ = egl.eglDestroyContext(display, context);
    if (egl.eglMakeCurrent(display, null, null, context) == egl.EGL_FALSE) return error.NoSurfacelessContext;
    defer _ = egl.eglMakeCurrent(display, null, null, null);
    try gl.loadExtensions({}, proc);
    const renderer = gl.getString(.renderer) orelse return error.MissingGLRenderer;
    if (mode != .validate) {
        std.debug.print("papertoy-preview/1: {s}\n", .{renderer[0..@min(renderer.len, 160)]});
        if (mode == .live_gpu) {
            for ([_][]const u8{ "llvmpipe", "softpipe", "swrast", "Software Rasterizer", "lavapipe" }) |software| {
                if (std.mem.indexOf(u8, renderer, software) != null) return preview(source, .live);
            }
        }
        return preview(source, mode);
    }
    std.debug.print("papertoy-validate/1: {s}\n", .{renderer[0..@min(renderer.len, 160)]});
    // The unmodified renderer sources decide the verdict. #line can itself
    // affect a shader using __LINE__ or __FILE__; use it only to explain a
    // fragment failure, never to override the production result.
    const program = Shader.buildProgram(source, .validate) catch |err| {
        if (err == error.ShaderFailedToCompile) {
            std.debug.print("Editor diagnostic (source 1 = editor line):\n", .{});
            if (Shader.buildProgram(source, .mapped_diagnostic)) |mapped| mapped.delete() else |_| {}
        }
        return err;
    };
    program.delete();
}

fn preview(source: []const u8, mode: Mode) !void {
    const allocator = std.heap.c_allocator;
    const rate: u32 = switch (mode) {
        .live => 5,
        .live_gpu => 60,
        else => 1,
    };
    const live = mode != .preview;
    var attributes = shader.GlobalAttributes.init();
    defer attributes.deinit();
    var target = try RenderTarget.init(preview_size);
    defer target.deinit();
    const program = try Shader.create(allocator, source, preview_size, rate, 1, .{}, .{});
    defer allocator.destroy(program);
    defer program.deinit();
    target.bind();
    attributes.bind();
    gl.viewport(0, 0, preview_size.width, preview_size.height);
    gl.clearColor(0, 0, 0, 1);
    const out = std.fs.File.stdout();
    const glb = gl.binding;
    var rows: [preview_size.height][preview_size.width * 4]u8 = undefined;
    const interval = std.time.ns_per_s / @as(u64, rate);
    var first = true;
    while (true) {
        const start = try std.time.Instant.now();
        gl.clear(.{ .color = true });
        if (live) try program.render(.{}) else program.renderStill(0.75);
        glb.readPixels(0, 0, preview_size.width, preview_size.height, glb.RGBA, glb.UNSIGNED_BYTE, &rows);
        if (glb.getError() != glb.NO_ERROR) return error.PreviewReadback;
        if (first) {
            try out.writeAll(if (live) live_header else preview_header);
            first = false;
        }
        // GL starts at the bottom-left. The UI consumes opaque top-down RGBA.
        for (0..rows.len) |i| {
            const row = &rows[rows.len - 1 - i];
            for (0..preview_size.width) |x| row[x * 4 + 3] = 255;
            try out.writeAll(row);
        }
        if (!live) return;
        const elapsed = (try std.time.Instant.now()).since(start);
        // Never catch up missed frames. Give software rendering and expensive
        // hardware frames extra time to yield, rather than monopolizing a GPU.
        const spare = interval -| elapsed;
        std.Thread.sleep(if (mode == .live) @max(elapsed, spare) else if (elapsed > 2 * interval) elapsed / 2 else spare);
    }
}

pub fn run(mode: Mode) u8 {
    if (mode != .validate) {
        const limit = 2 * 1024 * 1024 * 1024;
        std.posix.setrlimit(.AS, .{ .cur = limit, .max = limit }) catch {
            std.debug.print("Cannot set the preview memory limit.\n", .{});
            return 3;
        };
    }
    // The extra byte distinguishes an exact-limit document from an oversized one.
    var buf: [1024 * 1024 + 1]u8 = undefined;
    const n = std.fs.File.stdin().readAll(&buf) catch {
        std.debug.print("Cannot read shader from stdin.\n", .{});
        return 3;
    };
    if (n == buf.len) {
        std.debug.print("Source exceeds the 1 MiB {s} limit.\n", .{if (mode != .validate) "preview" else "validation"});
        return 4;
    }
    check(buf[0..n], mode) catch |err| switch (err) {
        error.ShaderFailedToCompile, error.ProgramFailedToLink => return 2,
        else => {
            std.debug.print("{s} unavailable: {s}\n", .{ if (mode != .validate) "Preview" else "Validation", @errorName(err) });
            return 3;
        },
    };
    return 0;
}
