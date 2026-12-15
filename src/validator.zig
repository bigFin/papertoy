//! Private desktop GL helper. Never ask EGL for its default display.
const std = @import("std");
const gl = @import("zgl");
const shader = @import("shader.zig");
const Shader = shader.Shader;
const bundle = @import("bundle.zig");
const audio = @import("audio.zig");
const RenderParams = @import("managed.zig").RenderParams;
const pipeline = @import("pipeline.zig");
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
const meter_header = "papertoy-live/2 384 216 rgba8 meter8\n";
const LiveOptions = struct {
    params: ?RenderParams = null,
    channel0: bool = false,
    meter: bool = false,
};

pub fn runLive(mode: Mode, args: []const [*:0]const u8) u8 {
    var options: LiveOptions = .{};
    var bundled = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const flag = std.mem.span(args[i]);
        if (std.mem.eql(u8, flag, "--bundle") and !bundled) {
            bundled = true;
        } else if (std.mem.eql(u8, flag, "--preview-meter") and !options.meter) {
            options.meter = true;
        } else if (std.mem.eql(u8, flag, "--preview-test-beat-channel0") and !options.channel0) {
            options.channel0 = true;
        } else if (std.mem.eql(u8, flag, "--preview-test-beat") and options.params == null) {
            i += 1;
            if (i == args.len) return 3;
            const hex = std.mem.span(args[i]);
            var bytes: [RenderParams.size]u8 = undefined;
            if (hex.len != bytes.len * 2) return 3;
            _ = std.fmt.hexToBytes(&bytes, hex) catch return 3;
            options.params = RenderParams.decode(&bytes, true) catch return 3;
        } else return 3;
    }
    if (options.channel0 and (options.params == null or bundled)) return 3;
    return runSized(mode, preview_size, bundled, options);
}

// Still export limits apply to the raw RGBA frame before encoding.
const max_axis = 4096;
const max_pixels = 4096 * 2160;

fn validatePass(source: []const u8, common: ?[]const u8, comptime role: shader.PassRole, label: []const u8) !void {
    const allocator = std.heap.c_allocator;
    const program = Shader.buildProgram(allocator, source, common, role, .validate, label) catch |err| {
        // Common is a fragment, not an independent pass. Probe it only to
        // explain a failed production build, never to reject a working graph.
        if (common != null) {
            if (Shader.buildProgram(allocator, "void mainImage(out vec4 c,in vec2 p){c=vec4(0);}", common, role, .validate, "Common")) |probe|
                probe.delete()
            else |_| {}
        }
        return err;
    };
    program.delete();
}

fn validateGraph(b: *const bundle.Bundle) !void {
    const labels = [_][]const u8{ "Buffer A", "Buffer B", "Buffer C", "Buffer D" };
    for (b.buffers, labels) |entry, label| if (entry) |pass|
        try validatePass(pass.source.?, b.common, .buffer, label);
    try validatePass(b.image, b.common, .image, "Image");
}

fn check(source: []const u8, graph: ?*const bundle.Bundle, mode: Mode, size: shader.Resolution, options: LiveOptions) !void {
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
                if (std.mem.indexOf(u8, renderer, software) != null) return preview(source, graph, .live, size, options);
            }
        }
        return preview(source, graph, mode, size, options);
    }
    std.debug.print("papertoy-validate/1: {s}\n", .{renderer[0..@min(renderer.len, 160)]});
    if (graph) |b| return validateGraph(b);
    // The unmodified renderer sources decide the verdict. #line can itself
    // affect a shader using __LINE__ or __FILE__; use it only to explain a
    // fragment failure, never to override the production result.
    const allocator = std.heap.c_allocator;
    const program = Shader.buildProgram(allocator, source, null, .image, .validate, null) catch |err| {
        if (err == error.ShaderFailedToCompile) {
            std.debug.print("Editor diagnostic (source 1 = editor line):\n", .{});
            if (Shader.buildProgram(allocator, source, null, .image, .mapped_diagnostic, null)) |mapped| mapped.delete() else |_| {}
        }
        return err;
    };
    program.delete();
}

fn preview(source: []const u8, graph: ?*const bundle.Bundle, mode: Mode, size: shader.Resolution, options: LiveOptions) !void {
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
    var config = if (graph) |b| b.pipeline(size, rate) else pipeline.PipelineConfig.legacy(source, size, rate, .{}, .{});
    if (options.channel0) config.passes[0].channels[0] = .{ .source = .audio, .wrap = .clamp };
    var runner = pipeline.PipelineRunner.create(allocator, config, 1, 1) catch |err| {
        if (graph) |b| if (err == error.ShaderFailedToCompile or err == error.ProgramFailedToLink)
            try validateGraph(b);
        return err;
    };
    defer runner.destroy(allocator);
    if (options.params) |params| {
        try runner.reserveParams(allocator, params);
        runner.installParams(allocator, params);
    }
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
    var origin: std.time.Instant = undefined;
    var previous_ns: u64 = 0;
    var texture: audio.TextureSnapshot = .{};
    while (true) {
        const start = if (live) try std.time.Instant.now() else null;
        var snapshot: audio.Snapshot = .{};
        gl.clear(.{ .color = true });
        if (live) {
            var image: ?*const audio.TextureSnapshot = null;
            if (options.params != null) {
                if (first) origin = start.?;
                const ns = start.?.since(origin);
                snapshot = audio.TestBeat.frame(ns, ns - previous_ns);
                previous_ns = ns;
                if (options.channel0 or (graph != null and graph.?.audio)) {
                    audio.TestBeat.updateTexture(&texture, ns, snapshot);
                    image = &texture;
                }
            }
            try runner.renderTo(try runner.base_pass.beginFrame(snapshot, image), target.framebuffer);
        } else if (graph != null) {
            const feedback = runner.graph != null;
            for (0..@as(usize, if (feedback) 8 else 1)) |i| {
                try runner.renderTo(.{
                    .time = 0.75 + @as(f32, @floatFromInt(i)) / 60,
                    .time_delta = if (feedback) 1.0 / 60.0 else 0,
                    .frame_rate = 60,
                    .frame = @intCast(i),
                    .audio_snapshot = .{},
                    .audio_uniforms = @import("audio.zig").UniformPayload.fromSnapshot(.{}),
                    .audio_texture = null,
                }, target.framebuffer);
            }
        } else runner.base_pass.renderStill(0.75);
        glb.readPixels(0, 0, @intCast(size.width), @intCast(size.height), glb.RGBA, glb.UNSIGNED_BYTE, pixels.ptr);
        if (glb.getError() != glb.NO_ERROR) return error.PreviewReadback;
        if (first) {
            var header: [64]u8 = undefined;
            try out.writeAll(switch (mode) {
                .export_still => try std.fmt.bufPrint(&header, "papertoy-still/1 {d} {d} rgba8\n", .{ size.width, size.height }),
                .preview => preview_header,
                else => if (options.meter) meter_header else live_header,
            });
            first = false;
        }
        if (options.meter) try out.writeAll(&snapshot.meter());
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

pub fn run(mode: Mode, bundled: bool) u8 {
    return runSized(mode, preview_size, bundled, .{});
}

fn parseAxis(text: []const u8) ?u32 {
    if (text.len == 0 or text.len > 4 or text[0] == '0') return null;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return null;
    const axis = std.fmt.parseInt(u32, text, 10) catch return null;
    return if (axis <= max_axis) axis else null;
}

pub fn runStill(width: []const u8, height: []const u8, bundled: bool) u8 {
    const w = parseAxis(width) orelse return 3;
    const h = parseAxis(height) orelse return 3;
    if (w * h > max_pixels) return 3;
    return runSized(.export_still, .{ .width = w, .height = h }, bundled, .{});
}

fn runSized(mode: Mode, size: shader.Resolution, bundled: bool, options: LiveOptions) u8 {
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
    const a = std.heap.c_allocator;
    // A single bounded allocation also limits reads from a pipe whose writer
    // keeps sending after the cap. Only pages actually read are touched.
    const capacity: usize = if (bundled) bundle.max_size else 1024 * 1024;
    const buf = a.alloc(u8, capacity) catch return 3;
    defer a.free(buf);
    const stdin = std.fs.File.stdin();
    const n = stdin.readAll(buf) catch return 3;
    var extra: [1]u8 = undefined;
    if (n == capacity and (stdin.read(&extra) catch return 3) != 0) {
        std.debug.print("Source exceeds the {s} MiB limit.\n", .{if (bundled) "80" else "1"});
        return 4;
    }
    const bytes = buf[0..n];
    var graph: ?bundle.Bundle = if (bundled) bundle.parse(a, bytes) catch {
        std.debug.print("Invalid bundle.\n", .{});
        return 4;
    } else null;
    defer if (graph) |*b| b.deinit();
    check(bytes, if (graph) |*b| b else null, mode, size, options) catch |err| switch (err) {
        error.ShaderFailedToCompile, error.ProgramFailedToLink => return 2,
        else => {
            std.debug.print("{s} unavailable: {s}\n", .{ label, @errorName(err) });
            return 3;
        },
    };
    return 0;
}
