//! One-shot desktop GL compiler. Never ask EGL for its default display.
const std = @import("std");
const gl = @import("zgl");
const Shader = @import("shader.zig").Shader;
const egl = @cImport({
    @cInclude("EGL/egl.h");
    @cInclude("EGL/eglext.h");
});

fn proc(_: void, name: [:0]const u8) ?gl.binding.FunctionPointer {
    return egl.eglGetProcAddress(name);
}

fn check(source: []const u8) !void {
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

pub fn run() u8 {
    // The extra byte distinguishes an exact-limit document from an oversized one.
    var buf: [1024 * 1024 + 1]u8 = undefined;
    const n = std.fs.File.stdin().readAll(&buf) catch {
        std.debug.print("Cannot read shader from stdin.\n", .{});
        return 3;
    };
    if (n == buf.len) {
        std.debug.print("Source exceeds the 1 MiB validation limit.\n", .{});
        return 4;
    }
    check(buf[0..n]) catch |err| switch (err) {
        error.ShaderFailedToCompile, error.ProgramFailedToLink => return 2,
        else => {
            std.debug.print("Validation unavailable: {s}\n", .{@errorName(err)});
            return 3;
        },
    };
    return 0;
}
