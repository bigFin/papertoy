const std = @import("std");
const Allocator = std.mem.Allocator;

const audio = @import("audio.zig");
const effects = @import("effects.zig");
const shader = @import("shader.zig");
const channel = @import("channels.zig");

pub const PassKind = enum {
    base,
    postprocess,
};

pub const PostProcessEffect = effects.PostProcessEffect;

pub const max_postprocess_passes = 4;
pub const max_passes = max_postprocess_passes + 1;
const max_pipeline_file_size = 1024 * 1024;

pub const PostProcessConfig = struct {
    effect: ?PostProcessEffect = null,
    path: ?[]const u8 = null,
    source: ?[]const u8 = null,
    strength: f32 = 1.0,
};

pub const PassConfig = struct {
    channels: channel.Channels = channel.empty,
    kind: PassKind = .base,
    source: ?[]const u8 = null,
    path: ?[]const u8 = null,
    effect: ?PostProcessEffect = null,
    strength: f32 = 1.0,
    time_modulation: shader.TimeModulation = .{},
    visual_modulation: shader.VisualModulation = .{},
};

pub const Buffers = [4]?struct {
    path: []const u8,
    source: ?[]const u8 = null,
    channels: channel.Channels = channel.empty,
    channels_line: usize = 0,
};

pub const PipelineConfig = struct {
    common_source: ?[]const u8 = null,
    buffers: ?*const Buffers = null,
    resolution: shader.Resolution,
    frame_rate: u32,
    pass_count: usize,
    passes: [max_passes]PassConfig,

    pub fn activePasses(self: *const PipelineConfig) ![]const PassConfig {
        if (self.pass_count == 0 or self.pass_count > self.passes.len) return error.InvalidPipelineValue;
        return self.passes[0..self.pass_count];
    }

    pub fn legacy(
        source: []const u8,
        resolution: shader.Resolution,
        frame_rate: u32,
        time_modulation: shader.TimeModulation,
        visual_modulation: shader.VisualModulation,
    ) PipelineConfig {
        var passes = [_]PassConfig{.{}} ** max_passes;
        passes[0] = .{
            .kind = .base,
            .source = source,
            .time_modulation = time_modulation,
            .visual_modulation = visual_modulation,
        };

        return .{
            .resolution = resolution,
            .frame_rate = frame_rate,
            .pass_count = 1,
            .passes = passes,
        };
    }

    pub fn withPostprocessPasses(
        source: []const u8,
        resolution: shader.Resolution,
        frame_rate: u32,
        time_modulation: shader.TimeModulation,
        visual_modulation: shader.VisualModulation,
        postprocess_passes: []const PostProcessConfig,
    ) !PipelineConfig {
        if (postprocess_passes.len > max_postprocess_passes) return error.InvalidPipelineValue;

        var passes = [_]PassConfig{.{}} ** max_passes;
        passes[0] = .{
            .kind = .base,
            .source = source,
            .time_modulation = time_modulation,
            .visual_modulation = visual_modulation,
        };
        for (postprocess_passes, 0..) |post_config, i| {
            passes[i + 1] = .{
                .kind = .postprocess,
                .effect = post_config.effect,
                .path = post_config.path,
                .source = post_config.source,
                .strength = post_config.strength,
            };
        }

        return .{
            .resolution = resolution,
            .frame_rate = frame_rate,
            .pass_count = 1 + postprocess_passes.len,
            .passes = passes,
        };
    }

    pub fn unified(
        source: []const u8,
        resolution: shader.Resolution,
        frame_rate: u32,
        time_modulation: shader.TimeModulation,
        visual_modulation: shader.VisualModulation,
        post_effect: ?PostProcessEffect,
        post_strength: f32,
    ) PipelineConfig {
        if (post_effect) |effect| {
            return withPostprocessPasses(
                source,
                resolution,
                frame_rate,
                time_modulation,
                visual_modulation,
                &.{.{ .effect = effect, .strength = post_strength }},
            ) catch unreachable;
        }

        return legacy(source, resolution, frame_rate, time_modulation, visual_modulation);
    }
};

test "PipelineConfig stores generated passes inline" {
    const source = "void mainImage(out vec4 fragColor, in vec2 fragCoord) { fragColor = vec4(fragCoord, 0.0, 1.0); }";
    const resolution: shader.Resolution = .{ .width = 64, .height = 32 };

    const legacy_config = PipelineConfig.legacy(source, resolution, 60, .{}, .{});
    try std.testing.expectEqual(@as(usize, 1), legacy_config.pass_count);
    try std.testing.expectEqual(.base, legacy_config.passes[0].kind);
    try std.testing.expectEqualStrings(source, legacy_config.passes[0].source.?);

    const post_config = PipelineConfig.unified(source, resolution, 60, .{}, .{}, .pulse_zoom, 0.75);
    try std.testing.expectEqual(@as(usize, 2), post_config.pass_count);
    try std.testing.expectEqual(.base, post_config.passes[0].kind);
    try std.testing.expectEqualStrings(source, post_config.passes[0].source.?);
    try std.testing.expectEqual(.postprocess, post_config.passes[1].kind);
    try std.testing.expectEqual(PostProcessEffect.pulse_zoom, post_config.passes[1].effect.?);
    try std.testing.expectEqual(@as(f32, 0.75), post_config.passes[1].strength);
}

test "PipelineConfig stores multiple postprocess passes inline" {
    const source = "void mainImage(out vec4 fragColor, in vec2 fragCoord) { fragColor = vec4(fragCoord, 0.0, 1.0); }";
    const resolution: shader.Resolution = .{ .width = 64, .height = 32 };

    const postprocess_passes = [_]PostProcessConfig{
        .{ .effect = .pulse_zoom, .strength = 0.5 },
        .{ .effect = .heat_shift, .strength = 1.25 },
    };
    const config = try PipelineConfig.withPostprocessPasses(source, resolution, 60, .{}, .{}, &postprocess_passes);

    try std.testing.expectEqual(@as(usize, 3), config.pass_count);
    try std.testing.expectEqual(.base, config.passes[0].kind);
    try std.testing.expectEqual(.postprocess, config.passes[1].kind);
    try std.testing.expectEqual(PostProcessEffect.pulse_zoom, config.passes[1].effect.?);
    try std.testing.expectEqual(@as(f32, 0.5), config.passes[1].strength);
    try std.testing.expectEqual(.postprocess, config.passes[2].kind);
    try std.testing.expectEqual(PostProcessEffect.heat_shift, config.passes[2].effect.?);
    try std.testing.expectEqual(@as(f32, 1.25), config.passes[2].strength);
}

test "PipelineConfig stores custom postprocess source and path inline" {
    const source = "void mainImage(out vec4 fragColor, in vec2 fragCoord) { fragColor = vec4(fragCoord, 0.0, 1.0); }";
    const postprocess_source =
        \\#version 330 core
        \\in vec2 vUv;
        \\out vec4 fragColor;
        \\uniform sampler2D uInputTexture;
        \\void main() { fragColor = texture(uInputTexture, vUv); }
    ;
    const postprocess_path = "/tmp/custom-post.glsl";
    const resolution: shader.Resolution = .{ .width = 64, .height = 32 };
    const postprocess_passes = [_]PostProcessConfig{
        .{
            .path = postprocess_path,
            .source = postprocess_source,
            .strength = 0.8,
        },
    };
    const config = try PipelineConfig.withPostprocessPasses(source, resolution, 60, .{}, .{}, &postprocess_passes);

    try std.testing.expectEqual(@as(usize, 2), config.pass_count);
    try std.testing.expectEqual(.postprocess, config.passes[1].kind);
    try std.testing.expectEqual(@as(?PostProcessEffect, null), config.passes[1].effect);
    try std.testing.expectEqualStrings(postprocess_path, config.passes[1].path.?);
    try std.testing.expectEqualStrings(postprocess_source, config.passes[1].source.?);
    try std.testing.expectEqual(@as(f32, 0.8), config.passes[1].strength);
}

test "PipelineConfig rejects invalid pass counts" {
    const source = "void mainImage(out vec4 fragColor, in vec2 fragCoord) { fragColor = vec4(fragCoord, 0.0, 1.0); }";
    const resolution: shader.Resolution = .{ .width = 64, .height = 32 };

    var config = PipelineConfig.legacy(source, resolution, 60, .{}, .{});
    config.pass_count = 0;
    try std.testing.expectError(error.InvalidPipelineValue, config.activePasses());

    config.pass_count = config.passes.len + 1;
    try std.testing.expectError(error.InvalidPipelineValue, config.activePasses());
}

test "pipeline files accept the new built-in recipe config names" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cases = [_]struct {
        first: PostProcessEffect,
        second: PostProcessEffect,
        data: []const u8,
    }{
        .{
            .first = .film_grain,
            .second = .radial_blur,
            .data =
            \\[[passes]]
            \\kind = base
            \\path = "shader.glsl"
            \\[[passes]]
            \\kind = postprocess
            \\effect = film_grain
            \\strength = 0
            \\[[passes]]
            \\kind = postprocess
            \\effect = radial_blur
            \\strength = 0.8
            ,
        },
        .{
            .first = .vignette_pulse,
            .second = .scanline_sync,
            .data =
            \\[[passes]]
            \\kind = base
            \\path = "shader.glsl"
            \\[[passes]]
            \\kind = postprocess
            \\effect = vignette_pulse
            \\strength = 0
            \\[[passes]]
            \\kind = postprocess
            \\effect = scanline_sync
            \\strength = 0.65
            ,
        },
        .{
            .first = .chroma_split,
            .second = .zoom_twist,
            .data =
            \\[[passes]]
            \\kind = base
            \\path = "shader.glsl"
            \\[[passes]]
            \\kind = postprocess
            \\effect = chroma_split
            \\strength = 0
            \\[[passes]]
            \\kind = postprocess
            \\effect = zoom_twist
            \\strength = 0.7
            ,
        },
        .{
            .first = .velvet_pulse,
            .second = .horizon_sway,
            .data =
            \\[[passes]]
            \\kind = base
            \\path = "shader.glsl"
            \\[[passes]]
            \\kind = postprocess
            \\effect = velvet_pulse
            \\strength = 0
            \\[[passes]]
            \\kind = postprocess
            \\effect = horizon_sway
            \\strength = 0.7
            ,
        },
    };
    const path = try testingTmpPath(a, &tmp, "pipeline.toml");
    defer a.free(path);
    for (cases) |case| {
        try tmp.dir.writeFile(.{ .sub_path = "pipeline.toml", .data = case.data });
        var file = try loadFileConfig(a, path);
        defer file.deinit(a);
        try std.testing.expectEqual(2, file.post_count);
        try std.testing.expectEqual(case.first, file.postprocess_passes[0].effect.?);
        try std.testing.expectEqual(0, file.postprocess_passes[0].strength);
        try std.testing.expectEqual(case.second, file.postprocess_passes[1].effect.?);
    }
}

pub const FileConfig = struct {
    common_path: ?[]const u8 = null,
    buffers: Buffers = @splat(null),
    buffer_count: usize = 0,
    channels: channel.Channels = channel.empty,
    base_path: []u8,
    post_count: usize = 0,
    postprocess_passes: [max_postprocess_passes]PostProcessConfig = [_]PostProcessConfig{.{}} ** max_postprocess_passes,
    audio_enabled: bool = false,
    audio_target: ?[]u8 = null,
    audio_capture_mode: audio.CaptureMode = .sink,
    time_modulation: shader.TimeModulation = .{},
    visual_modulation: shader.VisualModulation = .{},

    pub fn hasAudioChannel(self: *const FileConfig) bool {
        for (&self.buffers) |*entry| if (entry.*) |*b| {
            if (channel.hasAudio(b.channels)) return true;
        };
        return channel.hasAudio(self.channels);
    }

    pub fn captureEnabled(self: *const FileConfig, no_audio: bool, overlay: bool) bool {
        if (no_audio) return false;
        if (self.hasAudioChannel()) return self.audio_enabled;
        return self.audio_enabled or self.time_modulation.enabled or self.visual_modulation.enabled or overlay;
    }

    pub fn activePostprocessPasses(self: *const FileConfig) []const PostProcessConfig {
        return self.postprocess_passes[0..self.post_count];
    }

    pub fn deinit(self: *FileConfig, allocator: Allocator) void {
        allocator.free(self.base_path);
        if (self.common_path) |path| allocator.free(path);
        for (&self.buffers) |*entry| if (entry.*) |*b| {
            allocator.free(b.path);
            if (b.source) |source| {
                allocator.free(source);
                var prepared = channel.Prepared{ .slots = b.channels };
                prepared.deinit(allocator);
            }
            for (b.channels) |spec| {
                if (spec.source == .image) allocator.free(spec.source.image.path);
            }
        };
        for (self.channels) |spec| {
            if (spec.source == .image) allocator.free(spec.source.image.path);
        }
        if (self.audio_target) |target| allocator.free(target);
        for (self.postprocess_passes[0..self.post_count]) |*pass| {
            if (pass.path) |path| allocator.free(path);
            if (pass.source) |source| allocator.free(source);
        }
    }
};

fn testingTmpPath(allocator: Allocator, tmp_dir: *const std.testing.TmpDir, sub_path: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/{s}", .{ tmp_dir.sub_path[0..], sub_path });
}

test "loadFileConfig parses pass pipeline audio and modulation sections" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(.{
        .sub_path = "pipeline.toml",
        .data =
        \\[[passes]]
        \\kind = "base"
        \\path = "shader.glsl"
        \\
        \\[[passes]]
        \\kind = "postprocess"
        \\effect = "pulse_zoom"
        \\strength = 1.25
        \\
        \\[[passes]]
        \\kind = postprocess
        \\path = "post.glsl"
        \\strength = 0.50
        \\
        \\[[passes]]
        \\kind = postprocess
        \\effect = glow_grade
        \\strength = 0.75
        \\
        \\[audio]
        \\enabled = true
        \\capture = "source"
        \\target = "music-monitor"
        \\
        \\[modulation]
        \\time_reactive = true
        \\time_strength = 1.75
        \\visual_reactive = true
        \\visual_strength = 0.80
        \\visual_style = "heat"
        \\
        ,
    });

    const pipeline_path = try testingTmpPath(allocator, &tmp, "pipeline.toml");
    defer allocator.free(pipeline_path);

    var config = try loadFileConfig(allocator, pipeline_path);
    defer config.deinit(allocator);

    const expected_base_path = try std.fs.path.resolve(allocator, &.{ ".zig-cache/tmp", tmp.sub_path[0..], "shader.glsl" });
    defer allocator.free(expected_base_path);

    try std.testing.expectEqualStrings(expected_base_path, config.base_path);
    const postprocess_passes = config.activePostprocessPasses();
    try std.testing.expectEqual(@as(usize, 3), postprocess_passes.len);
    try std.testing.expectEqual(PostProcessEffect.pulse_zoom, postprocess_passes[0].effect.?);
    try std.testing.expectEqual(@as(f32, 1.25), postprocess_passes[0].strength);
    const expected_post_path = try std.fs.path.resolve(allocator, &.{ ".zig-cache/tmp", tmp.sub_path[0..], "post.glsl" });
    defer allocator.free(expected_post_path);
    try std.testing.expectEqualStrings(expected_post_path, postprocess_passes[1].path.?);
    try std.testing.expectEqual(@as(?PostProcessEffect, null), postprocess_passes[1].effect);
    try std.testing.expectEqual(@as(f32, 0.50), postprocess_passes[1].strength);
    try std.testing.expectEqual(PostProcessEffect.glow_grade, postprocess_passes[2].effect.?);
    try std.testing.expectEqual(@as(f32, 0.75), postprocess_passes[2].strength);
    try std.testing.expect(config.audio_enabled);
    try std.testing.expectEqual(audio.CaptureMode.source, config.audio_capture_mode);
    try std.testing.expectEqualStrings("music-monitor", config.audio_target.?);
    try std.testing.expect(config.time_modulation.enabled);
    try std.testing.expectEqual(@as(f32, 1.75), config.time_modulation.strength);
    try std.testing.expect(config.visual_modulation.enabled);
    try std.testing.expectEqual(@as(f32, 0.80), config.visual_modulation.strength);
    try std.testing.expectEqual(shader.VisualStyle.heat, config.visual_modulation.style);
}

test "loadFileConfig accepts all 153 combinations of visual style and optional built-in effect" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testingTmpPath(allocator, &tmp, "new-effects.toml");
    defer allocator.free(path);

    const infos = effects.postProcessEffectInfos();
    for (std.meta.tags(shader.VisualStyle)) |style| {
        for (0..infos.len + 1) |index| {
            const effect = if (index == 0) null else infos[index - 1].effect;
            const pass = if (effect) |e| try std.fmt.allocPrint(allocator,
                \\[[passes]]
                \\kind = postprocess
                \\effect = {s}
                \\
            , .{e.configName()}) else null;
            defer if (pass) |text| allocator.free(text);
            const data = try std.fmt.allocPrint(allocator,
                \\[[passes]]
                \\kind = base
                \\path = "shader.glsl"
                \\{s}[modulation]
                \\visual_reactive = true
                \\visual_style = "{s}"
            , .{ pass orelse "", @tagName(style) });
            defer allocator.free(data);
            try tmp.dir.writeFile(.{ .sub_path = "new-effects.toml", .data = data });
            var config = try loadFileConfig(allocator, path);
            defer config.deinit(allocator);
            const passes = config.activePostprocessPasses();
            try std.testing.expectEqual(@as(usize, if (effect == null) 0 else 1), passes.len);
            if (effect) |e| try std.testing.expectEqual(e, passes[0].effect.?);
            try std.testing.expect(config.visual_modulation.enabled);
            try std.testing.expectEqual(style, config.visual_modulation.style);
        }
    }
}

test "both selects default devices only and rejects unknown modes" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testingTmpPath(allocator, &tmp, "pipeline.toml");
    defer allocator.free(path);
    const base = "[pipeline]\nbase=\"shader.glsl\"\n[audio]\nenabled=true\n";
    try tmp.dir.writeFile(.{ .sub_path = "pipeline.toml", .data = base ++ "capture = both\n" });
    var config = try loadFileConfig(allocator, path);
    defer config.deinit(allocator);
    try std.testing.expectEqual(audio.CaptureMode.both, config.audio_capture_mode);
    inline for (.{ "capture=invalid", "target=\"mic\"\ncapture=\"both\"", "capture=both\ntarget=\"sink\"" }) |bad| {
        try tmp.dir.writeFile(.{ .sub_path = "pipeline.toml", .data = base ++ bad });
        try std.testing.expectError(error.InvalidPipelineValue, loadFileConfig(allocator, path));
    }
}

test "loadFileConfig treats auto audio target as default target" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(.{
        .sub_path = "pipeline.toml",
        .data =
        \\[pipeline]
        \\base = "shader.glsl"
        \\
        \\[audio]
        \\enabled = true
        \\capture = sink
        \\target = "auto"
        \\
        ,
    });

    const pipeline_path = try testingTmpPath(allocator, &tmp, "pipeline.toml");
    defer allocator.free(pipeline_path);

    var config = try loadFileConfig(allocator, pipeline_path);
    defer config.deinit(allocator);

    try std.testing.expect(config.audio_enabled);
    try std.testing.expectEqual(audio.CaptureMode.sink, config.audio_capture_mode);
    try std.testing.expectEqual(@as(?[]u8, null), config.audio_target);
}

test "tracked example pipeline files parse" {
    const allocator = std.testing.allocator;

    const example_paths = [_][]const u8{
        "pipelines/desktop-static.example.toml",
        "pipelines/desktop-audio.example.toml",
        "pipelines/desktop-audio-post.example.toml",
        "pipelines/desktop-audio-soft.example.toml",
        "pipelines/desktop-audio-shock.example.toml",
        "pipelines/desktop-audio-custom-post.example.toml",
        "pipelines/desktop-audio-liquid.example.toml",
        "pipelines/desktop-audio-prism-rift.example.toml",
        "pipelines/desktop-audio-feedback-tunnel.example.toml",
        "pipelines/desktop-audio-deep-space.example.toml",
    };

    for (example_paths) |pipeline_path| {
        var config = try loadFileConfig(allocator, pipeline_path);
        defer config.deinit(allocator);

        try std.testing.expect(config.base_path.len > 0);
        try std.testing.expect(config.post_count <= max_postprocess_passes);
    }
}

test "four custom passes parse and a fifth reports the offending section" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = "[[passes]]\nkind = base\npath = \"base.glsl\"\n";
    const custom = "[[passes]]\nkind = postprocess\npath = \"custom.post.glsl\"\n";
    try tmp.dir.writeFile(.{ .sub_path = "four.toml", .data = base ++ custom ** 4 });
    const path = try testingTmpPath(allocator, &tmp, "four.toml");
    defer allocator.free(path);
    var config = try loadFileConfig(allocator, path);
    defer config.deinit(allocator);
    try std.testing.expectEqual(4, config.post_count);
    try tmp.dir.writeFile(.{ .sub_path = "five.toml", .data = base ++ custom ** 5 });
    try expectLoadDiagnostic(allocator, &tmp, "five.toml", error.InvalidPipelineSyntax, 16, "pipeline supports at most 4 postprocess passes");
}

test "loadFileConfig rejects oversized pipeline files" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const oversized = try allocator.alloc(u8, max_pipeline_file_size + 1);
    defer allocator.free(oversized);
    @memset(oversized, '#');

    try tmp.dir.writeFile(.{
        .sub_path = "oversized.toml",
        .data = oversized,
    });

    const pipeline_path = try testingTmpPath(allocator, &tmp, "oversized.toml");
    defer allocator.free(pipeline_path);

    try std.testing.expectError(error.FileTooBig, loadFileConfig(allocator, pipeline_path));
}

test "loadFileConfig rejects invalid pass combinations" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(.{
        .sub_path = "duplicate-base.toml",
        .data =
        \\[[passes]]
        \\kind = base
        \\path = "first.glsl"
        \\
        \\[[passes]]
        \\kind = base
        \\path = "second.glsl"
        \\
        ,
    });
    try tmp.dir.writeFile(.{
        .sub_path = "postprocess-with-effect-and-path.toml",
        .data =
        \\[[passes]]
        \\kind = base
        \\path = "shader.glsl"
        \\
        \\[[passes]]
        \\kind = postprocess
        \\path = "not-used.glsl"
        \\effect = pulse_zoom
        \\
        ,
    });

    const duplicate_base_path = try testingTmpPath(allocator, &tmp, "duplicate-base.toml");
    defer allocator.free(duplicate_base_path);
    try std.testing.expectError(error.InvalidPipelineSyntax, loadFileConfig(allocator, duplicate_base_path));

    const postprocess_with_effect_and_path = try testingTmpPath(allocator, &tmp, "postprocess-with-effect-and-path.toml");
    defer allocator.free(postprocess_with_effect_and_path);
    try std.testing.expectError(error.InvalidPipelineSyntax, loadFileConfig(allocator, postprocess_with_effect_and_path));
}

test "pipeline audio textures require explicit permission even with modulation" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testingTmpPath(a, &tmp, "p.toml");
    defer a.free(path);
    try tmp.dir.writeFile(.{ .sub_path = "p.toml", .data = "[[passes]]\npath=\"a\"\nchannels=[\"0=audio\"]" });
    var cfg = try loadFileConfig(a, path);
    defer cfg.deinit(a);
    try std.testing.expect(channel.hasAudio(cfg.channels));
    try std.testing.expectEqual(channel.Wrap.clamp, cfg.channels[0].wrap);
    try std.testing.expectEqual(channel.Filter.linear, cfg.channels[0].filter);
    cfg.time_modulation.enabled = true;
    try std.testing.expect(!cfg.captureEnabled(false, true));
    cfg.audio_enabled = true;
    try std.testing.expect(cfg.captureEnabled(false, false));
    try std.testing.expect(!cfg.captureEnabled(true, true));
}

test "base PNG paths are owned and relative to the pipeline, not cwd" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testingTmpPath(a, &tmp, "pipeline.toml");
    defer a.free(path);
    const text =
        \\[[passes]]
        \\kind=base
        \\path="a"
        \\channels=["0=textures/a.png,filter=mipmap,vflip=true", "1=file=/tmp/a,b.png"]
    ;
    try tmp.dir.writeFile(.{ .sub_path = "pipeline.toml", .data = text });
    var cfg = try loadFileConfig(a, path);
    defer cfg.deinit(a);
    const expected = try testingTmpPath(a, &tmp, "textures/a.png");
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, cfg.channels[0].source.image.path);
    try std.testing.expect(cfg.channels[0].vflip and cfg.channels[0].filter == .mipmap);
    try std.testing.expectEqualStrings("/tmp/a,b.png", cfg.channels[1].source.image.path);
}

test "base channels accept inline and multiline arrays with quoted options" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testingTmpPath(a, &tmp, "p.toml");
    defer a.free(path);
    for ([_][]const u8{
        "[\"0=noise-rgba-256,filter=mipmap,wrap=repeat\", \"3=noise-gray-256\"]",
        "[\n \"0=noise-rgba-256,filter=mipmap,wrap=repeat\", # color\n \"3=noise-gray-256\",\n]",
    }) |array| {
        const text = try std.mem.concat(a, u8, &.{ "[[passes]]\nkind=base\npath=\"a\"\nchannels=", array, "\n[[passes]]\nkind=postprocess\neffect=pulse_zoom" });
        defer a.free(text);
        try tmp.dir.writeFile(.{ .sub_path = "p.toml", .data = text });
        var cfg = try loadFileConfig(a, path);
        defer cfg.deinit(a);
        try std.testing.expectEqual(channel.Filter.mipmap, cfg.channels[0].filter);
        try std.testing.expectEqual(channel.NoiseKind.gray_256, cfg.channels[3].source.noise);
        try std.testing.expectEqual(1, cfg.post_count);
    }
}

test "channel diagnostics identify duplicate slots, invalid values, malformed arrays and post passes" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = "[[passes]]\npath=\"a\"\nchannels=";
    try tmp.dir.writeFile(.{ .sub_path = "dup", .data = base ++ "[\"0=noise-rgba-64\",\n\"0=noise-gray-256\"]" });
    try expectLoadDiagnostic(a, &tmp, "dup", error.InvalidPipelineValue, 4, "invalid channel \"0=noise-gray-256\": DuplicateChannelSlot; use each slot 0..3 once");
    try tmp.dir.writeFile(.{ .sub_path = "bad", .data = base ++ "[\"0=oops\"]" });
    try expectLoadDiagnostic(a, &tmp, "bad", error.InvalidPipelineValue, 3, "invalid channel \"0=oops\": UnknownChannelSource; use each slot 0..3 once");
    try tmp.dir.writeFile(.{ .sub_path = "open", .data = base ++ "[\n\"1=noise-rgba-64\"" });
    try expectLoadDiagnostic(a, &tmp, "open", error.InvalidPipelineSyntax, 3, "unterminated channels array: expected ']'");
    try tmp.dir.writeFile(.{ .sub_path = "post", .data = base ++ "[]\nkind=postprocess" });
    try expectLoadDiagnostic(a, &tmp, "post", error.InvalidPipelineSyntax, 3, "channels are only supported on a base pass or buffer");
}

test "Common, unordered buffers, forward references and images resolve beside the file" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testingTmpPath(a, &tmp, "graph.toml");
    defer a.free(path);
    const source =
        \\[pipeline]
        \\common="common.glsl"
        \\[[buffers]]
        \\id="B"
        \\path="b.glsl"
        \\channels=["0=buffer:A","1=noise-gray-256"]
        \\[[passes]]
        \\kind=base
        \\path="image.glsl"
        \\channels=["0=buffer:B"]
        \\[[buffers]]
        \\id="A"
        \\path="a.glsl"
        \\channels=["0=buffer:A","1=audio","2=pic.png"]
        \\[[buffers]]
        \\id="D"
        \\path="d.glsl"
        \\[[buffers]]
        \\id="C"
        \\path="c.glsl"
    ;
    try tmp.dir.writeFile(.{ .sub_path = "graph.toml", .data = source });
    var file = try loadFileConfig(a, path);
    defer file.deinit(a);
    try std.testing.expectEqual(4, file.buffer_count);
    for (file.buffers, [_][]const u8{ "a.glsl", "b.glsl", "c.glsl", "d.glsl" }) |entry, name| {
        const expected = try testingTmpPath(a, &tmp, name);
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, entry.?.path);
    }
    const common = try testingTmpPath(a, &tmp, "common.glsl");
    defer a.free(common);
    try std.testing.expectEqualStrings(common, file.common_path.?);
    const png = try testingTmpPath(a, &tmp, "pic.png");
    defer a.free(png);
    try std.testing.expectEqualStrings(png, file.buffers[0].?.channels[2].source.image.path);
    try std.testing.expect(file.hasAudioChannel() and !file.captureEnabled(false, true));
    try std.testing.expectEqual(.B, file.channels[0].source.buffer);
}

test "invalid buffer graphs fail before reading any shaders" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testingTmpPath(a, &tmp, "bad");
    defer a.free(path);
    const base = "[[passes]]\npath=\"image\"\n";
    const b = "[[buffers]]\nid=\"B\"\npath=\"b\"\n";
    for ([_][]const u8{
        base ++ "channels=[\"0=buffer:C\"]\n" ++ b,
        base ++ b ++ "channels=[\"0=buffer:C\"]",
        base ++ b ++ b,
        base ++ "[[buffers]]\npath=\"a\"",
        base ++ "[[buffers]]\nid=\"E\"\npath=\"bad\"",
        base ++ b ++ "[[buffers]]\nid=\"A\"\npath=\"a\"\n[[buffers]]\nid=\"C\"\npath=\"c\"\n[[buffers]]\nid=\"D\"\npath=\"d\"\n" ++ b,
    }) |data| {
        try tmp.dir.writeFile(.{ .sub_path = "bad", .data = data });
        try std.testing.expectError(error.InvalidPipelineValue, loadFileConfig(a, path));
    }
}

fn expectLoadDiagnostic(
    allocator: Allocator,
    tmp: *const std.testing.TmpDir,
    sub_path: []const u8,
    expected_error: anyerror,
    expected_line: usize,
    expected_message: []const u8,
) !void {
    const pipeline_path = try testingTmpPath(allocator, tmp, sub_path);
    defer allocator.free(pipeline_path);

    var diagnostic: ParseDiagnostic = .{};
    defer diagnostic.deinit(allocator);

    try std.testing.expectError(expected_error, loadFileConfigWithDiagnostic(allocator, pipeline_path, &diagnostic));
    try std.testing.expectEqual(expected_line, diagnostic.line);
    try std.testing.expectEqualStrings(expected_message, diagnostic.message.?);
}

test "loadFileConfigWithDiagnostic reports section key and effect errors" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(.{
        .sub_path = "bad-section.toml",
        .data =
        \\[bogus]
        \\x = true
        \\
        ,
    });
    try tmp.dir.writeFile(.{
        .sub_path = "bad-key.toml",
        .data =
        \\[audio]
        \\wat = true
        \\
        ,
    });
    try tmp.dir.writeFile(.{
        .sub_path = "bad-effect.toml",
        .data =
        \\[[passes]]
        \\kind = postprocess
        \\effect = blurp
        \\
        ,
    });
    try tmp.dir.writeFile(.{
        .sub_path = "missing-env.toml",
        .data =
        \\[pipeline]
        \\base = "${PAPERTOY_TEST_MISSING_ENV_CE6B0CB1043B4DF3}"
        \\
        ,
    });
    try tmp.dir.writeFile(.{
        .sub_path = "negative-strength.toml",
        .data =
        \\[[passes]]
        \\kind = base
        \\path = "shader.glsl"
        \\
        \\[[passes]]
        \\kind = postprocess
        \\effect = pulse_zoom
        \\strength = -0.1
        \\
        ,
    });
    try tmp.dir.writeFile(.{
        .sub_path = "nan-strength.toml",
        .data =
        \\[[passes]]
        \\kind = base
        \\path = "shader.glsl"
        \\
        \\[[passes]]
        \\kind = postprocess
        \\effect = pulse_zoom
        \\strength = nan
        \\
        ,
    });
    try tmp.dir.writeFile(.{
        .sub_path = "inf-strength.toml",
        .data =
        \\[[passes]]
        \\kind = base
        \\path = "shader.glsl"
        \\
        \\[[passes]]
        \\kind = postprocess
        \\effect = pulse_zoom
        \\strength = inf
        \\
        ,
    });
    try tmp.dir.writeFile(.{
        .sub_path = "nan-time-strength.toml",
        .data =
        \\[pipeline]
        \\base = "shader.glsl"
        \\
        \\[modulation]
        \\time_strength = nan
        \\
        ,
    });
    try tmp.dir.writeFile(.{
        .sub_path = "negative-visual-strength.toml",
        .data =
        \\[pipeline]
        \\base = "shader.glsl"
        \\
        \\[modulation]
        \\visual_strength = -1.0
        \\
        ,
    });

    try expectLoadDiagnostic(allocator, &tmp, "bad-section.toml", error.InvalidPipelineSection, 1, "unknown section [bogus]");
    try expectLoadDiagnostic(allocator, &tmp, "bad-key.toml", error.InvalidPipelineKey, 2, "unknown key \"wat\" in [audio]");
    try expectLoadDiagnostic(allocator, &tmp, "bad-effect.toml", error.InvalidPipelineValue, 3, "unknown postprocess effect \"blurp\"; supported: " ++ comptime effects.supportedConfigNames());
    try expectLoadDiagnostic(allocator, &tmp, "missing-env.toml", error.MissingEnvironmentVariable, 2, "pipeline path references an environment variable that is not set: ${PAPERTOY_TEST_MISSING_ENV_CE6B0CB1043B4DF3}");
    try expectLoadDiagnostic(allocator, &tmp, "negative-strength.toml", error.InvalidPipelineValue, 8, "invalid pass strength: expected non-negative finite number");
    try expectLoadDiagnostic(allocator, &tmp, "nan-strength.toml", error.InvalidPipelineValue, 8, "invalid pass strength: expected non-negative finite number");
    try expectLoadDiagnostic(allocator, &tmp, "inf-strength.toml", error.InvalidPipelineValue, 8, "invalid pass strength: expected non-negative finite number");
    try expectLoadDiagnostic(allocator, &tmp, "nan-time-strength.toml", error.InvalidPipelineValue, 5, "invalid value for [modulation].time_strength: expected non-negative finite number");
    try expectLoadDiagnostic(allocator, &tmp, "negative-visual-strength.toml", error.InvalidPipelineValue, 5, "invalid value for [modulation].visual_strength: expected non-negative finite number");
}

test "loadFileConfigWithDiagnostic reports pass validation lines" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(.{
        .sub_path = "missing-base-path.toml",
        .data =
        \\[[passes]]
        \\kind = base
        \\
        ,
    });
    try tmp.dir.writeFile(.{
        .sub_path = "duplicate-base.toml",
        .data =
        \\[[passes]]
        \\kind = base
        \\path = "first.glsl"
        \\
        \\[[passes]]
        \\kind = base
        \\path = "second.glsl"
        \\
        ,
    });
    try tmp.dir.writeFile(.{
        .sub_path = "postprocess-effect-and-path.toml",
        .data =
        \\[[passes]]
        \\kind = base
        \\path = "shader.glsl"
        \\
        \\[[passes]]
        \\kind = postprocess
        \\path = "not-used.glsl"
        \\effect = pulse_zoom
        \\
        ,
    });
    try tmp.dir.writeFile(.{
        .sub_path = "postprocess-missing-effect-and-path.toml",
        .data =
        \\[[passes]]
        \\kind = base
        \\path = "shader.glsl"
        \\
        \\[[passes]]
        \\kind = postprocess
        \\
        ,
    });
    try tmp.dir.writeFile(.{
        .sub_path = "too-many-postprocess.toml",
        .data =
        \\[[passes]]
        \\kind = base
        \\path = "shader.glsl"
        \\
        \\[[passes]]
        \\kind = postprocess
        \\effect = pulse_zoom
        \\
        \\[[passes]]
        \\kind = postprocess
        \\effect = pulse_zoom
        \\
        \\[[passes]]
        \\kind = postprocess
        \\effect = pulse_zoom
        \\
        \\[[passes]]
        \\kind = postprocess
        \\effect = pulse_zoom
        \\
        \\[[passes]]
        \\kind = postprocess
        \\effect = pulse_zoom
        \\
        ,
    });

    try expectLoadDiagnostic(allocator, &tmp, "missing-base-path.toml", error.MissingPassPath, 1, "base pass must define path");
    try expectLoadDiagnostic(allocator, &tmp, "duplicate-base.toml", error.InvalidPipelineSyntax, 5, "pipeline can only define one base shader");
    try expectLoadDiagnostic(allocator, &tmp, "postprocess-effect-and-path.toml", error.InvalidPipelineSyntax, 7, "postprocess pass must define either effect or path, not both");
    try expectLoadDiagnostic(allocator, &tmp, "postprocess-missing-effect-and-path.toml", error.MissingPassEffect, 5, "postprocess pass must define effect or path");
    try expectLoadDiagnostic(allocator, &tmp, "too-many-postprocess.toml", error.InvalidPipelineSyntax, 21, "pipeline supports at most 4 postprocess passes");
}

pub const ParseError = error{
    MissingEnvironmentVariable,
    MissingBaseShader,
    MissingPassEffect,
    MissingPassPath,
    InvalidPipelineSyntax,
    InvalidPipelineSection,
    InvalidPipelineKey,
    InvalidPipelineValue,
};

pub const ParseDiagnostic = struct {
    line: usize = 0,
    message: ?[]u8 = null,

    pub fn deinit(self: *ParseDiagnostic, allocator: Allocator) void {
        if (self.message) |message| allocator.free(message);
        self.* = .{};
    }
};

const ParseSection = enum {
    root,
    pipeline,
    audio,
    modulation,
    pass,
    buffer,

    fn label(self: ParseSection) []const u8 {
        return switch (self) {
            .root => "root",
            .pipeline => "[pipeline]",
            .audio => "[audio]",
            .modulation => "[modulation]",
            .pass => "[[passes]]",
            .buffer => "[[buffers]]",
        };
    }
};

pub fn loadFileConfig(allocator: Allocator, pipeline_path: []const u8) !FileConfig {
    return loadFileConfigWithDiagnostic(allocator, pipeline_path, null);
}

pub fn loadFileConfigWithDiagnostic(
    allocator: Allocator,
    pipeline_path: []const u8,
    diagnostic: ?*ParseDiagnostic,
) !FileConfig {
    if (diagnostic) |target| target.deinit(allocator);

    const source = try std.fs.cwd().readFileAlloc(allocator, pipeline_path, max_pipeline_file_size);
    defer allocator.free(source);

    var parser = try PipelineFileParser.init(allocator, pipeline_path, diagnostic);
    errdefer parser.result.deinit(allocator);
    defer parser.deinitScratch();

    return parser.parse(source);
}

const PipelineFileParser = struct {
    allocator: Allocator,
    pipeline_path: []const u8,
    diagnostic: ?*ParseDiagnostic,
    result: FileConfig,

    section: ParseSection = .root,
    base_value: ?[]u8 = null,
    base_value_line: usize = 0,
    current_pass_kind: PassKind = .base,
    buffer_id: ?channel.BufferId = null,
    base_channels_line: usize = 0,
    current_pass_channels: channel.Channels = channel.empty,
    channels_line: usize = 0,
    channel_state: enum { closed, item, separator } = .closed,
    current_pass_line: usize = 0,
    current_pass_path: ?[]u8 = null,
    current_pass_path_line: usize = 0,
    current_pass_effect: ?PostProcessEffect = null,
    current_pass_effect_line: usize = 0,
    current_pass_strength: f32 = 1.0,
    in_pass: bool = false,
    line_number: usize = 0,

    fn init(allocator: Allocator, pipeline_path: []const u8, diagnostic: ?*ParseDiagnostic) !PipelineFileParser {
        return .{
            .allocator = allocator,
            .pipeline_path = pipeline_path,
            .diagnostic = diagnostic,
            .result = .{ .base_path = try allocator.dupe(u8, "") },
        };
    }

    fn deinitScratch(self: *PipelineFileParser) void {
        if (self.base_value) |value| {
            self.allocator.free(value);
            self.base_value = null;
        }
        if (self.current_pass_path) |value| {
            self.allocator.free(value);
            self.current_pass_path = null;
        }
    }

    fn setDiagnostic(self: *PipelineFileParser, line: usize, comptime message_format: []const u8, args: anytype) !void {
        if (self.diagnostic) |target| {
            target.deinit(self.allocator);
            target.line = line;
            target.message = try std.fmt.allocPrint(self.allocator, message_format, args);
        }
    }

    fn parse(self: *PipelineFileParser, source: []const u8) !FileConfig {
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line_raw| {
            self.line_number += 1;
            const line = std.mem.trim(u8, line_raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;

            if (self.channel_state != .closed) {
                try self.parseChannels(line);
            } else if (line[0] == '[') {
                try self.parseSection(line);
            } else {
                try self.parseKeyValue(line);
            }
        }

        if (self.channel_state != .closed) {
            try self.setDiagnostic(self.channels_line, "unterminated channels array: expected ']'", .{});
            return error.InvalidPipelineSyntax;
        }
        return self.finish();
    }

    // Consume one line at a time within the file size limit. Only four
    // distinct slots can be stored, and commas inside strings belong to specs.
    fn parseChannels(self: *PipelineFileParser, line: []const u8) !void {
        var rest = line;
        while (true) {
            rest = std.mem.trimStart(u8, rest, " \t");
            if (rest.len == 0 or rest[0] == '#') return;
            if (rest[0] == ']') {
                const tail = std.mem.trimStart(u8, rest[1..], " \t");
                if (tail.len != 0 and tail[0] != '#') break;
                self.channel_state = .closed;
                return;
            }
            if (self.channel_state == .separator) {
                if (rest[0] != ',') break;
                rest = rest[1..];
                self.channel_state = .item;
                continue;
            }
            if (rest[0] != '"') break;
            const end = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse break;
            const text = rest[1..end];
            channel.add(&self.current_pass_channels, text) catch |err| {
                try self.setDiagnostic(self.line_number, "invalid channel \"{s}\": {s}; use each slot 0..3 once", .{ text, @errorName(err) });
                return error.InvalidPipelineValue;
            };
            rest = rest[end + 1 ..];
            self.channel_state = .separator;
        }
        try self.setDiagnostic(self.line_number, "expected comma-separated quoted channel specs and closing ']'", .{});
        return error.InvalidPipelineSyntax;
    }

    fn parseSection(self: *PipelineFileParser, line: []const u8) !void {
        if (line[line.len - 1] != ']') {
            try self.setDiagnostic(self.line_number, "section header must end with ']'", .{});
            return error.InvalidPipelineSyntax;
        }

        if (self.in_pass) {
            try self.finalizePass();
            self.in_pass = false;
        }

        const is_array_table = line.len >= 4 and line[1] == '[' and line[line.len - 2] == ']';
        const header = if (is_array_table)
            std.mem.trim(u8, line[2 .. line.len - 2], " \t")
        else
            std.mem.trim(u8, line[1 .. line.len - 1], " \t");

        if (std.mem.eql(u8, header, "pipeline")) {
            if (is_array_table) {
                try self.setDiagnostic(self.line_number, "[pipeline] must be a table, not an array table", .{});
                return error.InvalidPipelineSyntax;
            }
            self.section = .pipeline;
        } else if (std.mem.eql(u8, header, "audio")) {
            if (is_array_table) {
                try self.setDiagnostic(self.line_number, "[audio] must be a table, not an array table", .{});
                return error.InvalidPipelineSyntax;
            }
            self.section = .audio;
        } else if (std.mem.eql(u8, header, "modulation")) {
            if (is_array_table) {
                try self.setDiagnostic(self.line_number, "[modulation] must be a table, not an array table", .{});
                return error.InvalidPipelineSyntax;
            }
            self.section = .modulation;
        } else if (is_array_table and std.mem.eql(u8, header, "buffers")) {
            if (self.result.buffer_count >= 4) {
                try self.setDiagnostic(self.line_number, "at most four buffers (A..D) are supported", .{});
                return error.InvalidPipelineValue;
            }
            self.beginPass();
            self.section = .buffer;
            self.buffer_id = null;
        } else if (std.mem.eql(u8, header, "passes")) {
            if (!is_array_table) {
                try self.setDiagnostic(self.line_number, "[passes] must be an array table: [[passes]]", .{});
                return error.InvalidPipelineSyntax;
            }
            self.beginPass();
        } else {
            try self.setDiagnostic(self.line_number, "unknown section [{s}]", .{header});
            return error.InvalidPipelineSection;
        }
    }

    fn beginPass(self: *PipelineFileParser) void {
        self.section = .pass;
        self.in_pass = true;
        self.current_pass_line = self.line_number;
        self.current_pass_kind = .base;
        self.current_pass_channels = channel.empty;
        self.channels_line = 0;
        self.current_pass_effect = null;
        self.current_pass_effect_line = 0;
        self.current_pass_strength = 1.0;
        if (self.current_pass_path) |old| {
            self.allocator.free(old);
            self.current_pass_path = null;
        }
        self.current_pass_path_line = 0;
    }

    fn parseKeyValue(self: *PipelineFileParser, line: []const u8) !void {
        const equals_index = std.mem.indexOfScalar(u8, line, '=') orelse {
            try self.setDiagnostic(self.line_number, "expected key = value", .{});
            return error.InvalidPipelineSyntax;
        };
        const key = std.mem.trim(u8, line[0..equals_index], " \t");
        const value = std.mem.trim(u8, line[equals_index + 1 ..], " \t");
        if (key.len == 0 or value.len == 0) {
            try self.setDiagnostic(self.line_number, "key and value must not be empty", .{});
            return error.InvalidPipelineSyntax;
        }

        switch (self.section) {
            .pipeline => {
                if (std.mem.eql(u8, key, "common")) {
                    if (self.result.common_path != null) return error.InvalidPipelineValue;
                    const path = try parseString(self.allocator, value);
                    defer self.allocator.free(path);
                    if (path.len == 0) return error.InvalidPipelineValue;
                    self.result.common_path = try resolvePipelinePath(self.allocator, self.pipeline_path, path);
                } else if (std.mem.eql(u8, key, "base")) {
                    if (self.base_value != null) return error.InvalidPipelineSyntax;
                    self.base_value = parseString(self.allocator, value) catch |err| {
                        try self.setDiagnostic(self.line_number, "invalid value for [pipeline].base: expected quoted string", .{});
                        return err;
                    };
                    self.base_value_line = self.line_number;
                } else {
                    try self.unknownKey(key);
                    return error.InvalidPipelineKey;
                }
            },
            .audio => {
                if (std.mem.eql(u8, key, "enabled")) {
                    self.result.audio_enabled = parseBool(value) catch |err| {
                        try self.setDiagnostic(self.line_number, "invalid value for [audio].enabled: expected true or false", .{});
                        return err;
                    };
                } else if (std.mem.eql(u8, key, "capture")) {
                    self.result.audio_capture_mode = parseCaptureMode(value) catch |err| {
                        try self.setDiagnostic(self.line_number, "invalid audio capture mode \"{s}\"; supported: sink, source, both", .{value});
                        return err;
                    };
                } else if (std.mem.eql(u8, key, "target")) {
                    const parsed = parseString(self.allocator, value) catch |err| {
                        try self.setDiagnostic(self.line_number, "invalid value for [audio].target: expected quoted string or \"auto\"", .{});
                        return err;
                    };
                    self.setAudioTarget(parsed);
                } else {
                    try self.unknownKey(key);
                    return error.InvalidPipelineKey;
                }
            },
            .modulation => {
                if (std.mem.eql(u8, key, "time_reactive")) {
                    self.result.time_modulation.enabled = parseBool(value) catch |err| {
                        try self.setDiagnostic(self.line_number, "invalid value for [modulation].time_reactive: expected true or false", .{});
                        return err;
                    };
                } else if (std.mem.eql(u8, key, "time_strength")) {
                    self.result.time_modulation.strength = parseNonNegativeFiniteFloat(value) catch |err| {
                        try self.setDiagnostic(self.line_number, "invalid value for [modulation].time_strength: expected non-negative finite number", .{});
                        return err;
                    };
                } else if (std.mem.eql(u8, key, "visual_reactive")) {
                    self.result.visual_modulation.enabled = parseBool(value) catch |err| {
                        try self.setDiagnostic(self.line_number, "invalid value for [modulation].visual_reactive: expected true or false", .{});
                        return err;
                    };
                } else if (std.mem.eql(u8, key, "visual_strength")) {
                    self.result.visual_modulation.strength = parseNonNegativeFiniteFloat(value) catch |err| {
                        try self.setDiagnostic(self.line_number, "invalid value for [modulation].visual_strength: expected non-negative finite number", .{});
                        return err;
                    };
                } else if (std.mem.eql(u8, key, "visual_style")) {
                    self.result.visual_modulation.style = parseVisualStyle(value) catch |err| {
                        try self.setDiagnostic(self.line_number, "invalid visual style \"{s}\"; supported: {s}", .{ value, shader.VisualStyle.names });
                        return err;
                    };
                } else {
                    try self.unknownKey(key);
                    return error.InvalidPipelineKey;
                }
            },
            .pass, .buffer => {
                if (self.section == .buffer and std.mem.eql(u8, key, "id")) {
                    if (self.buffer_id != null or value.len != 3 or value[0] != '"' or value[2] != '"' or value[1] < 'A' or value[1] > 'D') {
                        try self.setDiagnostic(self.line_number, "expected one buffer id: \"A\", \"B\", \"C\" or \"D\"", .{});
                        return error.InvalidPipelineValue;
                    }
                    self.buffer_id = @enumFromInt(value[1] - 'A');
                } else if (std.mem.eql(u8, key, "channels")) {
                    if (self.channels_line != 0 or value[0] != '[') {
                        try self.setDiagnostic(self.line_number, "expected one channels array, e.g. channels = [\"0=noise-rgba-256\"]", .{});
                        return error.InvalidPipelineSyntax;
                    }
                    self.channels_line = self.line_number;
                    self.channel_state = .item;
                    try self.parseChannels(value[1..]);
                } else if (self.section == .buffer and !std.mem.eql(u8, key, "path")) {
                    try self.unknownKey(key);
                    return error.InvalidPipelineKey;
                } else if (std.mem.eql(u8, key, "kind")) {
                    self.current_pass_kind = parsePassKind(value) catch |err| {
                        try self.setDiagnostic(self.line_number, "invalid pass kind \"{s}\"; supported: base, postprocess", .{value});
                        return err;
                    };
                } else if (std.mem.eql(u8, key, "path")) {
                    if (self.current_pass_path != null) return error.InvalidPipelineSyntax;
                    self.current_pass_path = parseString(self.allocator, value) catch |err| {
                        try self.setDiagnostic(self.line_number, "invalid pass path: expected quoted string", .{});
                        return err;
                    };
                    self.current_pass_path_line = self.line_number;
                } else if (std.mem.eql(u8, key, "effect")) {
                    self.current_pass_effect = parsePostProcessEffect(value) catch |err| {
                        try self.setDiagnostic(self.line_number, "unknown postprocess effect \"{s}\"; supported: {s}", .{ value, effects.supportedConfigNames() });
                        return err;
                    };
                    self.current_pass_effect_line = self.line_number;
                } else if (std.mem.eql(u8, key, "strength")) {
                    self.current_pass_strength = parsePassStrength(value) catch |err| {
                        try self.setDiagnostic(self.line_number, "invalid pass strength: expected non-negative finite number", .{});
                        return err;
                    };
                } else {
                    try self.unknownKey(key);
                    return error.InvalidPipelineKey;
                }
            },
            .root => {
                try self.setDiagnostic(self.line_number, "key \"{s}\" must be inside a section", .{key});
                return error.InvalidPipelineSyntax;
            },
        }
    }

    fn setAudioTarget(self: *PipelineFileParser, parsed: []u8) void {
        if (std.mem.eql(u8, parsed, "auto")) {
            self.allocator.free(parsed);
            if (self.result.audio_target) |old| self.allocator.free(old);
            self.result.audio_target = null;
        } else {
            if (self.result.audio_target) |old| self.allocator.free(old);
            self.result.audio_target = parsed;
        }
    }

    fn unknownKey(self: *PipelineFileParser, key: []const u8) !void {
        try self.setDiagnostic(self.line_number, "unknown key \"{s}\" in {s}", .{ key, self.section.label() });
    }

    fn finish(self: *PipelineFileParser) !FileConfig {
        if (self.result.audio_capture_mode == .both and self.result.audio_target != null) {
            try self.setDiagnostic(self.line_number, "[audio].target cannot pin one device with capture = both", .{});
            return error.InvalidPipelineValue;
        }
        if (self.in_pass) {
            try self.finalizePass();
            self.in_pass = false;
        }

        try self.validateReferences(self.result.channels, self.base_channels_line);
        for (&self.result.buffers) |*entry| if (entry.*) |*b| {
            try self.validateReferences(b.channels, b.channels_line);
        };
        const base = self.base_value orelse {
            try self.setDiagnostic(@max(self.line_number, 1), "pipeline file must define a base shader using [pipeline].base or a base pass path", .{});
            return error.MissingBaseShader;
        };
        const resolved_base_path = resolvePipelinePath(self.allocator, self.pipeline_path, base) catch |err| {
            if (err == error.MissingEnvironmentVariable) {
                try self.setDiagnostic(self.base_value_line, "pipeline path references an environment variable that is not set: {s}", .{base});
            }
            return err;
        };
        self.allocator.free(self.result.base_path);
        self.result.base_path = resolved_base_path;
        return self.result;
    }

    fn validateReferences(self: *PipelineFileParser, slots: channel.Channels, line: usize) !void {
        for (slots) |spec| {
            if (spec.source == .buffer and self.result.buffers[@intFromEnum(spec.source.buffer)] == null) {
                try self.setDiagnostic(line, "undefined buffer:{s}; add a [[buffers]] entry", .{@tagName(spec.source.buffer)});
                return error.InvalidPipelineValue;
            }
        }
    }

    fn finalizePass(self: *PipelineFileParser) !void {
        if (self.section == .buffer) {
            const id = self.buffer_id orelse {
                try self.setDiagnostic(self.current_pass_line, "buffer must define id (A..D)", .{});
                return error.InvalidPipelineValue;
            };
            const dest = &self.result.buffers[@intFromEnum(id)];
            if (dest.* != null) {
                try self.setDiagnostic(self.current_pass_line, "duplicate buffer {s}", .{@tagName(id)});
                return error.InvalidPipelineValue;
            }
            const path = self.current_pass_path orelse "";
            if (path.len == 0) {
                try self.setDiagnostic(self.current_pass_line, "buffer must define path", .{});
                return error.MissingPassPath;
            }
            dest.* = .{ .path = try resolvePipelinePath(self.allocator, self.pipeline_path, path), .channels_line = self.channels_line };
            self.result.buffer_count += 1;
            return self.resolveChannels(&dest.*.?.channels);
        }
        switch (self.current_pass_kind) {
            .base => try self.finalizeBasePass(),
            .postprocess => try self.finalizePostProcessPass(),
        }

        self.current_pass_effect = null;
        self.current_pass_strength = 1.0;
    }

    fn finalizeBasePass(self: *PipelineFileParser) !void {
        const path = self.current_pass_path orelse {
            try self.setDiagnostic(self.current_pass_line, "base pass must define path", .{});
            return error.MissingPassPath;
        };
        if (self.current_pass_effect != null) {
            try self.setDiagnostic(self.current_pass_effect_line, "base pass cannot define effect", .{});
            return error.InvalidPipelineSyntax;
        }
        if (self.base_value != null) {
            try self.setDiagnostic(self.current_pass_line, "pipeline can only define one base shader", .{});
            return error.InvalidPipelineSyntax;
        }

        try self.resolveChannels(&self.result.channels);
        self.base_channels_line = self.channels_line;
        self.base_value = path;
        self.base_value_line = self.current_pass_path_line;
        self.current_pass_path = null;
    }

    fn resolveChannels(self: *PipelineFileParser, slots: *channel.Channels) !void {
        // Parsed paths still borrow the TOML source. Transfer only resolved,
        // owned paths so partial failures are safe for FileConfig.deinit.
        for (self.current_pass_channels, slots) |spec, *dest| {
            var resolved = spec;
            if (spec.source == .image) {
                resolved.source.image.path = try resolvePipelinePath(self.allocator, self.pipeline_path, spec.source.image.path);
            }
            dest.* = resolved;
        }
    }

    fn finalizePostProcessPass(self: *PipelineFileParser) !void {
        if (self.channels_line != 0) {
            try self.setDiagnostic(self.channels_line, "channels are only supported on a base pass or buffer", .{});
            return error.InvalidPipelineSyntax;
        }
        if (self.current_pass_effect != null and self.current_pass_path != null) {
            try self.setDiagnostic(self.current_pass_path_line, "postprocess pass must define either effect or path, not both", .{});
            return error.InvalidPipelineSyntax;
        }
        if (self.current_pass_effect == null and self.current_pass_path == null) {
            try self.setDiagnostic(self.current_pass_line, "postprocess pass must define effect or path", .{});
            return error.MissingPassEffect;
        }
        if (self.result.post_count >= max_postprocess_passes) {
            try self.setDiagnostic(self.current_pass_line, "pipeline supports at most {} postprocess passes", .{max_postprocess_passes});
            return error.InvalidPipelineSyntax;
        }
        const resolved_path = if (self.current_pass_path) |path| resolved: {
            const resolved = resolvePipelinePath(self.allocator, self.pipeline_path, path) catch |err| {
                if (err == error.MissingEnvironmentVariable) {
                    try self.setDiagnostic(self.current_pass_path_line, "pipeline path references an environment variable that is not set: {s}", .{path});
                }
                return err;
            };
            self.allocator.free(path);
            self.current_pass_path = null;
            break :resolved resolved;
        } else null;
        self.result.postprocess_passes[self.result.post_count] = .{
            .effect = self.current_pass_effect,
            .path = resolved_path,
            .strength = self.current_pass_strength,
        };
        self.result.post_count += 1;
    }
};

fn resolvePipelinePath(allocator: Allocator, pipeline_path: []const u8, target: []const u8) ![]u8 {
    const expanded_target = try expandEnvironmentReference(allocator, target);
    defer allocator.free(expanded_target);

    if (std.fs.path.isAbsolute(expanded_target)) return allocator.dupe(u8, expanded_target);
    const base_dir = std.fs.path.dirname(pipeline_path) orelse ".";
    return std.fs.path.resolve(allocator, &.{ base_dir, expanded_target });
}

test "resolvePipelinePath resolves literal paths without leaking expanded target" {
    const allocator = std.testing.allocator;

    const relative = try resolvePipelinePath(allocator, "/tmp/papertoy/pipeline.toml", "shader.glsl");
    defer allocator.free(relative);
    try std.testing.expectEqualStrings("/tmp/papertoy/shader.glsl", relative);

    const absolute = try resolvePipelinePath(allocator, "/tmp/papertoy/pipeline.toml", "/opt/shaders/base.glsl");
    defer allocator.free(absolute);
    try std.testing.expectEqualStrings("/opt/shaders/base.glsl", absolute);
}

fn parseString(allocator: Allocator, value: []const u8) ![]u8 {
    if (value.len < 2 or value[0] != '"' or value[value.len - 1] != '"') return error.InvalidPipelineValue;
    if (std.mem.indexOfScalar(u8, value[1 .. value.len - 1], '\\') != null) return error.InvalidPipelineValue;
    return allocator.dupe(u8, value[1 .. value.len - 1]);
}

fn parseBool(value: []const u8) !bool {
    if (std.mem.eql(u8, value, "true")) return true;
    if (std.mem.eql(u8, value, "false")) return false;
    return error.InvalidPipelineValue;
}

fn parseFloat(value: []const u8) !f32 {
    return std.fmt.parseFloat(f32, value) catch error.InvalidPipelineValue;
}

fn parseCaptureMode(value: []const u8) !audio.CaptureMode {
    const parsed = try parseIdentifierValue(value);
    if (std.mem.eql(u8, parsed, "sink")) return .sink;
    if (std.mem.eql(u8, parsed, "source")) return .source;
    if (std.mem.eql(u8, parsed, "both")) return .both;
    return error.InvalidPipelineValue;
}

fn parseVisualStyle(value: []const u8) !shader.VisualStyle {
    const parsed = try parseIdentifierValue(value);
    return shader.VisualStyle.parse(parsed) orelse error.InvalidPipelineValue;
}

fn parsePassKind(value: []const u8) !PassKind {
    const parsed = try parseIdentifierValue(value);
    if (std.mem.eql(u8, parsed, "base")) return .base;
    if (std.mem.eql(u8, parsed, "postprocess")) return .postprocess;
    return error.InvalidPipelineValue;
}

fn parsePostProcessEffect(value: []const u8) !PostProcessEffect {
    const parsed = try parseIdentifierValue(value);
    return PostProcessEffect.parseConfigName(parsed) orelse error.InvalidPipelineValue;
}

fn parseIdentifierValue(value: []const u8) ![]const u8 {
    if (value.len == 0) return error.InvalidPipelineValue;
    if (value[0] == '"') {
        if (value.len < 2 or value[value.len - 1] != '"') return error.InvalidPipelineValue;
        const inner = value[1 .. value.len - 1];
        if (std.mem.indexOfScalar(u8, inner, '\\') != null) return error.InvalidPipelineValue;
        return inner;
    }
    return value;
}

fn parsePassStrength(value: []const u8) !f32 {
    return parseNonNegativeFiniteFloat(value);
}

fn parseNonNegativeFiniteFloat(value: []const u8) !f32 {
    const parsed = try parseFloat(value);
    if (!std.math.isFinite(parsed) or parsed < 0.0) return error.InvalidPipelineValue;
    return parsed;
}

fn expandEnvironmentReference(allocator: Allocator, value: []const u8) ![]u8 {
    if (value.len >= 3 and value[0] == '$' and value[1] == '{' and value[value.len - 1] == '}') {
        const env_name = value[2 .. value.len - 1];
        return std.process.getEnvVarOwned(allocator, env_name) catch return error.MissingEnvironmentVariable;
    }
    return allocator.dupe(u8, value);
}
