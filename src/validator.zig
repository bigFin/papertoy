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

const Mode = enum { validate, preview, live, live_gpu, export_still };
const preview_size: shader.Resolution = .{ .width = 384, .height = 216 };
const preview_header = "papertoy-preview/1 384 216 rgba8\n";
const live_header = "papertoy-live/1 384 216 rgba8\n";
// Still export limits apply to the raw RGBA frame before encoding.
const max_axis = 4096;
const max_pixels = 4096 * 2160;

fn check(source: []const u8, mode: Mode, size: shader.Resolution) !void {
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
        const label = if (mode == .export_still) "papertoy-still/1" else "papertoy-preview/1";
        std.debug.print("{s}: {s}\n", .{ label, renderer[0..@min(renderer.len, 160)] });
        if (mode == .live_gpu) {
            for ([_][]const u8{ "llvmpipe", "softpipe", "swrast", "Software Rasterizer", "lavapipe" }) |software| {
                if (std.mem.indexOf(u8, renderer, software) != null) return preview(source, .live, size);
            }
        }
        return preview(source, mode, size);
    }
    std.debug.print("papertoy-validate/1: {s}\n", .{renderer[0..@min(renderer.len, 160)]});
    // The unmodified renderer sources decide the verdict. #line can itself
    // affect a shader using __LINE__ or __FILE__; use it only to explain a
    // fragment failure, never to override the production result.
    const program = Shader.buildProgram(source, null, .image, .validate) catch |err| {
        if (err == error.ShaderFailedToCompile) {
            std.debug.print("Editor diagnostic (source 1 = editor line):\n", .{});
            if (Shader.buildProgram(source, null, .image, .mapped_diagnostic)) |mapped| mapped.delete() else |_| {}
        }
        return err;
    };
    program.delete();
}

fn preview(source: []const u8, mode: Mode, size: shader.Resolution) !void {
    const allocator = std.heap.c_allocator;
    const rate: u32 = switch (mode) {
        .live => 5,
        .live_gpu => 60,
        .export_still => 0,
        else => 1,
    };
    const live = mode == .live or mode == .live_gpu;
    var attributes = shader.GlobalAttributes.init();
    defer attributes.deinit();
    var target = try RenderTarget.init(size);
    defer target.deinit();
    const program = try Shader.create(allocator, source, size, rate, 1, .{}, .{}, @import("channels.zig").empty, null, .image);
    defer allocator.destroy(program);
    defer program.deinit();
    target.bind();
    attributes.bind();
    gl.viewport(0, 0, size.width, size.height);
    gl.clearColor(0, 0, 0, 1);
    const out = std.fs.File.stdout();
    const glb = gl.binding;
    const stride = @as(usize, size.width) * 4;
    const pixels = try allocator.alloc(u8, stride * size.height);
    defer allocator.free(pixels);
    var first = true;
    while (true) {
        const start = if (live) try std.time.Instant.now() else null;
        gl.clear(.{ .color = true });
        if (live) try program.render(.{}) else program.renderStill(0.75);
        glb.readPixels(0, 0, @intCast(size.width), @intCast(size.height), glb.RGBA, glb.UNSIGNED_BYTE, pixels.ptr);
        if (glb.getError() != glb.NO_ERROR) return error.PreviewReadback;
        if (first) {
            var header: [64]u8 = undefined;
            try out.writeAll(switch (mode) {
                .export_still => try std.fmt.bufPrint(&header, "papertoy-still/1 {d} {d} rgba8\n", .{ size.width, size.height }),
                .preview => preview_header,
                else => live_header,
            });
            first = false;
        }
        // GL starts at the bottom-left. Consumers get opaque top-down RGBA.
        for (0..size.height) |i| {
            const offset = (size.height - 1 - i) * stride;
            const row = pixels[offset .. offset + stride];
            for (0..size.width) |x| row[x * 4 + 3] = 255;
            try out.writeAll(row);
        }
        if (!live) return;
        const elapsed = (try std.time.Instant.now()).since(start.?);
        const interval = std.time.ns_per_s / @as(u64, rate);
        // Never catch up missed frames. Give software rendering and expensive
        // hardware frames extra time to yield, rather than monopolizing a GPU.
        const spare = interval -| elapsed;
        std.Thread.sleep(if (mode == .live) @max(elapsed, spare) else if (elapsed > 2 * interval) elapsed / 2 else spare);
    }
}

pub fn run(mode: Mode) u8 {
    return runSized(mode, preview_size);
}

fn parseAxis(text: []const u8) ?u32 {
    if (text.len == 0 or text.len > 4 or text[0] == '0') return null;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return null;
    const axis = std.fmt.parseInt(u32, text, 10) catch return null;
    return if (axis <= max_axis) axis else null;
}

pub fn runStill(width: []const u8, height: []const u8) u8 {
    const w = parseAxis(width) orelse return 3;
    const h = parseAxis(height) orelse return 3;
    if (w * h > max_pixels) return 3;
    return runSized(.export_still, .{ .width = w, .height = h });
}

fn runSized(mode: Mode, size: shader.Resolution) u8 {
    const label = switch (mode) {
        .validate => "Validation",
        .export_still => "Still export",
        else => "Preview",
    };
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
        std.debug.print("Source exceeds the 1 MiB {s} limit.\n", .{switch (mode) {
            .validate => "validation",
            .export_still => "still export",
            else => "preview",
        }});
        return 4;
    }
    check(buf[0..n], mode, size) catch |err| switch (err) {
        error.ShaderFailedToCompile, error.ProgramFailedToLink => return 2,
        else => {
            std.debug.print("{s} unavailable: {s}\n", .{ label, @errorName(err) });
            return 3;
        },
    };
    return 0;
}
