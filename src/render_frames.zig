//! Stream deterministic raw video using the same GPU pipeline as playback.
const std = @import("std");
const gl = @import("zgl");
const audio = @import("audio.zig");
const bundle = @import("bundle.zig");
const channels = @import("channels.zig");
const shader = @import("shader.zig");
const pipeline = @import("pipeline.zig");
const RenderParams = @import("managed.zig").RenderParams;
const Context = @import("headless_egl.zig").Context;
const RenderTarget = @import("postprocess.zig").RenderTarget;
const Wav = @import("wav.zig").Wav;

pub const Options = struct {
    size: shader.Resolution,
    fps: u32,
    duration_frames: ?u32,
    audio_wav: ?[]const u8,
    raw: bool,
};

pub const Input = union(enum) {
    standalone: struct { path: []const u8, common: ?[]const u8, slots: channels.Channels },
    bundle: []const u8,
};

// iFrame is a GLSL int. Avoid a wrap even for exceptionally long exports.
const max_frames = std.math.maxInt(i32);

pub fn durationFrames(seconds: f64, fps: u32) !u32 {
    if (!std.math.isFinite(seconds) or seconds <= 0) return error.InvalidFrameDuration;
    const rate: f64 = @floatFromInt(fps);
    const exact = seconds * rate;
    const nearest = @round(exact);
    // E.g. .07 seconds at 100 fps is 7 frames, even when the product
    // lands just above 7 because of the binary representation of .07.
    const count = if (nearest > 0 and nearest / rate == seconds) nearest else @ceil(exact);
    if (count > max_frames or count < 1) return error.InvalidFrameDuration;
    return @intFromFloat(count);
}

fn sampleBoundary(frame: u64, rate: u32, fps: u32) u64 {
    return frame * rate / fps;
}

pub fn run(opts: Options, input: Input, params: RenderParams, opacity: f32, no_audio: bool) !void {
    const allocator = std.heap.c_allocator;
    const wav: ?Wav = if (opts.audio_wav) |path| Wav.open(path) catch |err| {
        std.log.err("could not open WAV '{s}': {s}", .{ path, @errorName(err) });
        return err;
    } else null;
    defer if (wav) |file| file.close();
    const frame_count: u32 = opts.duration_frames orelse count: {
        const count = wav.?.videoFrameCount(opts.fps);
        if (count > max_frames) return error.InvalidFrameDuration;
        break :count @intCast(count);
    };

    var config: pipeline.PipelineConfig = undefined;
    var texture_requested = false;
    var prepared: ?channels.Prepared = null;
    defer if (prepared) |*p| p.deinit(allocator);
    var source: ?[]u8 = null;
    defer if (source) |s| allocator.free(s);
    var graph: ?bundle.Bundle = null;
    defer if (graph) |*b| b.deinit();
    var common: ?[]u8 = null;
    defer if (common) |s| allocator.free(s);
    switch (input) {
        .bundle => |path| {
            source = try bundle.readFile(allocator, path);
            graph = try bundle.parse(allocator, source.?);
            config = graph.?.pipeline(opts.size, opts.fps);
            texture_requested = graph.?.audio;
        },
        .standalone => |spec| {
            source = try std.fs.cwd().readFileAlloc(allocator, spec.path, shader.max_file_size);
            if (spec.common) |path| common = try std.fs.cwd().readFileAlloc(allocator, path, shader.max_file_size);
            var failed_slot: usize = undefined;
            var budget: usize = channels.Prepared.image_budget;
            prepared = try channels.Prepared.initWithinBudget(allocator, spec.slots, &failed_slot, &budget);
            config = pipeline.PipelineConfig.legacy(source.?, opts.size, opts.fps, .{}, .{});
            config.common_source = common;
            config.passes[0].channels = prepared.?.slots;
            texture_requested = channels.hasAudio(prepared.?.slots);
        },
    }

    const context = try Context.offline();
    defer context.deinit();
    var attributes = shader.GlobalAttributes.init();
    defer attributes.deinit();
    var target = try RenderTarget.init(opts.size);
    defer target.deinit();
    var runner = try pipeline.PipelineRunner.create(allocator, config, opacity, params.gain());
    defer runner.destroy(allocator);
    // Don't even allocate an intermediate target for a disabled recipe.
    var active = params;
    if (active.strength == 0) active.recipe = null;
    try runner.reserveParams(allocator, active);
    runner.installParams(allocator, active);
    attributes.bind();

    const rate = if (wav) |file| file.sampleRate() else 48000;
    var analyzer = audio.AudioAnalyzer.Offline.init(rate);
    const stride = @as(usize, opts.size.width) * 4;
    const pixels = try allocator.alloc(u8, stride * opts.size.height);
    defer allocator.free(pixels);
    const temp_row = try allocator.alloc(u8, stride);
    defer allocator.free(temp_row);
    const out = std.fs.File.stdout();
    const posix = std.posix;
    posix.sigaction(posix.SIG.PIPE, &.{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 }, null);

    var image: audio.TextureSnapshot = .{};
    var pcm: [2048]f32 = undefined;
    for (0..frame_count) |i| {
        if (!no_audio) if (wav) |file| {
            var start = sampleBoundary(i, rate, opts.fps);
            const end = sampleBoundary(i + 1, rate, opts.fps);
            const pcm_end = @min(end, file.samples);
            while (start < end) {
                // Analyze a short real tail before including any silence past
                // EOF. The texture still advances to the video frame boundary.
                const segment_end = if (start < pcm_end) pcm_end else end;
                const chunk = pcm[0..@min(segment_end - start, pcm.len)];
                try file.readMono(start, chunk);
                analyzer.push(chunk);
                start += chunk.len;
                if (start == pcm_end and start < end) analyzer.flushHop();
            }
            if (texture_requested) image = analyzer.audioTexture();
        };
        const state = runner.base_pass.offlineFrame(analyzer.finishFrame(), if (texture_requested) &image else null, rate);
        // A shader can discard fragments. Undefined or previous framebuffer
        // contents must not become part of a supposedly deterministic frame.
        target.clearTransparent();
        try runner.renderTo(state, target.framebuffer);
        const glb = gl.binding;
        glb.readPixels(0, 0, @intCast(opts.size.width), @intCast(opts.size.height), glb.RGBA, glb.UNSIGNED_BYTE, pixels.ptr);
        if (glb.getError() != glb.NO_ERROR) return error.FrameReadback;
        for (0..opts.size.height / 2) |y| {
            const bottom = pixels[y * stride ..][0..stride];
            const top = pixels[(opts.size.height - 1 - y) * stride ..][0..stride];
            @memcpy(temp_row, bottom);
            @memcpy(bottom, top);
            @memcpy(top, temp_row);
        }
        if (i == 0 and !opts.raw) {
            var header: [96]u8 = undefined;
            try out.writeAll(try std.fmt.bufPrint(&header, "papertoy-render/1 {d} {d} {d} {d} rgba8\n", .{ opts.size.width, opts.size.height, opts.fps, frame_count }));
        }
        try out.writeAll(pixels);
    }
}

test "offline sample chunks are gapless at fractional sample-to-frame rates" {
    try std.testing.expectEqual(0, sampleBoundary(0, 44100, 59));
    try std.testing.expectEqual(747, sampleBoundary(1, 44100, 59));
    try std.testing.expectEqual(1494, sampleBoundary(2, 44100, 59));
    try std.testing.expectEqual(2242, sampleBoundary(3, 44100, 59));
    try std.testing.expectEqual(44100, sampleBoundary(59, 44100, 59));
}

test "duration rounds up only when a partial final frame exists" {
    try std.testing.expectEqual(7, try durationFrames(0.07, 100));
    try std.testing.expectEqual(8, try durationFrames(0.071, 100));
    try std.testing.expectEqual(1, try durationFrames(0.001, 60));
    try std.testing.expectError(error.InvalidFrameDuration, durationFrames(1e99, 60));
}
