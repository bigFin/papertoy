// Copyright (c) 2025, sin-ack <sin-ack@protonmail.com>
//
// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");
const Allocator = std.mem.Allocator;

const gl = @import("zgl");
const channel = @import("channels.zig");
const ChannelResources = channel.ChannelResources;
const audio = @import("audio.zig");
const AudioSnapshot = audio.Snapshot;
const AudioUniformPayload = audio.UniformPayload;

pub const max_file_size = 16 * 1024 * 1024;

pub const TimeModulation = struct {
    enabled: bool = false,
    strength: f32 = 1.0,

    fn advance(self: TimeModulation, shader_time: *f64, delta: f32, payload: AudioUniformPayload) f32 {
        const modulated = if (self.enabled) delta * payload.timeMultiplier(self.strength) else delta;
        const next = shader_time.* + modulated;
        // Pipeline files can supply larger strengths than the CLI. Never
        // persist an overflow into subsequent frames, even after silence.
        if (!std.math.isFinite(next) or @abs(next) > std.math.floatMax(f32)) return 0;
        shader_time.* = next;
        return modulated;
    }
};

test "switching modulation off changes speed without rewinding the clock" {
    const loud = AudioUniformPayload.fromSnapshot(.{ .impact = 1, .drive = 1, .energy = 1 });
    var time: f64 = 0;
    var modulation = TimeModulation{ .strength = 10 };
    for ([_]bool{ false, true, false, true }, [_]f64{ 1, 21, 22, 42 }) |enabled, expected| {
        modulation.enabled = enabled;
        _ = modulation.advance(&time, 1, loud);
        try std.testing.expectEqual(expected, time);
    }
}

test "sustained maximum modulation keeps shader time finite and silence restores normal speed" {
    const loud = AudioUniformPayload.fromSnapshot(.{ .impact = 1, .drive = 1, .energy = 1 });
    const silent = AudioUniformPayload.fromSnapshot(.{});
    const modulation = TimeModulation{ .enabled = true, .strength = 10 };
    var shader_time: f64 = 0;
    for (0..36000) |_| {
        const delta = modulation.advance(&shader_time, 1.0 / 60.0, loud);
        try std.testing.expectApproxEqAbs(@as(f32, 20.0 / 60.0), delta, 0.00001);
        try std.testing.expect(std.math.isFinite(shader_time));
    }
    const before = shader_time;
    const extreme = TimeModulation{ .enabled = true, .strength = std.math.floatMax(f32) };
    try std.testing.expectEqual(@as(f32, 0), extreme.advance(&shader_time, 1, loud));
    try std.testing.expectEqual(@as(f32, 0.25), modulation.advance(&shader_time, 0.25, silent));
    try std.testing.expectEqual(before + 0.25, shader_time);
}

pub const VisualModulation = struct {
    enabled: bool = false,
    strength: f32 = 1.0,
    style: VisualStyle = .blend,
};

pub const VisualStyle = enum(i32) {
    blend = 0,
    pulse = 1,
    drift = 2,
    strobe = 3,
    heat = 4,
    aurora = 5,
    liquid = 6,
    prism = 7,
    vortex = 8,

    pub const names = "blend, pulse, drift, strobe, heat, aurora, liquid, prism, vortex";

    pub fn parse(name: []const u8) ?VisualStyle {
        return std.meta.stringToEnum(VisualStyle, name);
    }

    pub fn description(self: VisualStyle) []const u8 {
        return switch (self) {
            .blend => "Balanced pulse, hue shift, and contrast blend",
            .pulse => "Impact-driven radial zoom and contrast punch",
            .drift => "Slow, flowing hue drift and smooth coordinate swirl",
            .strobe => "High-contrast beat flash and sharp luminance strobe",
            .heat => "Warm palette shift and energy-driven contrast lift",
            .aurora => "Slow, lit curtains and undulating palette ribbons",
            .liquid => "Fluid ripples with moving specular highlights",
            .prism => "Crystalline radial shimmer and subtle hue facets",
            .vortex => "Gentle rotational swirl with luminous center falloff",
        };
    }
};

const VERTEX_SHADER_SOURCE =
    \\#version 330 core
    \\
    \\layout(location = 0) in vec2 position;
    \\
    \\void main() {
    \\    gl_Position = vec4(position, 0.0, 1.0);
    \\}
;
const SHADERTOY_PREAMBLE = @embedFile("shadertoy_preamble.glsl");
// Erase only the helper body, not its newline. User __LINE__ and mapped
// diagnostics must not depend on which overloads the shader defines.
fn withoutHelper(comptime text: []const u8, comptime signature: []const u8) []const u8 {
    const start = std.mem.indexOf(u8, text, signature).?;
    const end = std.mem.indexOfScalarPos(u8, text, start, '\n').?;
    return text[0..start] ++ text[end..];
}

const preambles = blk: {
    @setEvalBranchQuota(100000);
    const simple = "vec4 texture(sampler2D s, vec3 dir)";
    const biased = "vec4 texture(sampler2D s, vec3 dir, float bias)";
    const no_simple = withoutHelper(SHADERTOY_PREAMBLE, simple);
    break :blk [_][]const u8{
        SHADERTOY_PREAMBLE, no_simple, withoutHelper(SHADERTOY_PREAMBLE, biased), withoutHelper(no_simple, biased),
    };
};

const mapped_preambles = blk: {
    var result: [preambles.len][]const u8 = undefined;
    for (preambles, 0..) |text, i| result[i] = text ++ "\n#line 1 1\n";
    break :blk result;
};

fn textureConflict(log: []const u8) bool {
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "texture") == null) continue;
        for ([_][]const u8{ "redefin", "already defined", "already has a body", "duplicate", "previously defined" }) |reason| {
            if (std.ascii.indexOfIgnoreCase(line, reason) != null) return true;
        }
    }
    return false;
}

test "each directional fallback leaves all 48 preamble lines in place" {
    for (preambles, 0..) |prefix, mask| {
        try std.testing.expectEqual(48, std.mem.count(u8, prefix, "\n"));
        try std.testing.expect(std.mem.endsWith(u8, prefix, "\n"));
        try std.testing.expectEqual(mask & 1 == 0, std.mem.indexOf(u8, prefix, "vec3 dir) { return papertoySample") != null);
        try std.testing.expectEqual(mask & 2 == 0, std.mem.indexOf(u8, prefix, "vec3 dir, float bias)") != null);
    }
    try std.testing.expect(textureConflict("error: function `texture' redefined"));
    try std.testing.expect(!textureConflict("error: no matching function texture\nerror: main redefined"));
}

pub const PassRole = enum { image, buffer };
pub const FrameState = struct {
    time: f32,
    time_delta: f32,
    frame_rate: f32,
    frame: u32,
    audio_snapshot: AudioSnapshot,
    audio_uniforms: AudioUniformPayload,
    audio_texture: ?*const audio.TextureSnapshot,
    offline_ns: ?u64 = null,
    sample_rate: f32 = 48000,
};

const BUFFER_POSTAMBLE =
    \\#undef mainImage
    \\void main() {
    \\    vec4 color = vec4(0.0);
    \\    papertoyUserMainImage(color, gl_FragCoord.xy);
    \\    _fragColor = color;
    \\}
;

test "plain sources use a stable preamble line count and feedback is passed through" {
    try std.testing.expectEqual(48, std.mem.count(u8, SHADERTOY_PREAMBLE, "\n"));
    try std.testing.expect(std.mem.endsWith(u8, SHADERTOY_PREAMBLE, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, BUFFER_POSTAMBLE, "_fragColor = color;") != null);
}

test "preamble provides directional sampler2D overloads with optional bias" {
    try std.testing.expect(std.mem.indexOf(u8, SHADERTOY_PREAMBLE, "#define texture ") == null);
    for ([_][]const u8{ "vec4 texture(sampler2D s, vec3 dir)", "vec4 texture(sampler2D s, vec3 dir, float bias)", "papertoySample(s, papertoyDirToEquirect(dir), bias)" }) |helper| {
        try std.testing.expect(std.mem.indexOf(u8, SHADERTOY_PREAMBLE, helper) != null);
    }
}

/// Return null if the input can be used as-is. CRLF is one logical line;
/// lone CR is also one. No Unicode replacement adds or removes a line.
pub fn normalizeSource(allocator: Allocator, source: []const u8) !?[]u8 {
    const start = std.mem.indexOfAny(u8, source, "\r\xef\xc2\xe2") orelse return null;
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    var i = start;
    while (i < source.len) {
        const tail = source[i..];
        const len: usize = if (tail[0] == '\r')
            if (tail.len > 1 and tail[1] == '\n') 2 else 1
        else if (std.mem.startsWith(u8, tail, "\xc2\xa0"))
            2
        else if (std.mem.startsWith(u8, tail, "\xef\xbb\xbf") or
            (tail.len >= 3 and tail[0] == 0xe2 and tail[1] == 0x80 and tail[2] >= 0x8b and tail[2] <= 0x8d))
            3
        else
            0;
        if (len == 0) {
            if (output.capacity != 0) output.appendAssumeCapacity(tail[0]);
            i += 1;
            continue;
        }
        if (output.capacity == 0) {
            try output.ensureTotalCapacityPrecise(allocator, source.len);
            output.appendSliceAssumeCapacity(source[0..i]);
        }
        if (tail[0] == '\r') output.appendAssumeCapacity('\n');
        if (tail[0] == 0xc2) output.appendAssumeCapacity(' ');
        i += len;
    }
    return if (output.capacity == 0) null else try output.toOwnedSlice(allocator);
}

test "source normalization preserves exact logical lines and unrelated UTF-8" {
    const original = "\xef\xbb\xbf// café\r\nvoid\xc2\xa0main\u{200b}Im\u{200c}ag\u{200d}e()\r{\n}\r\n";
    const clean = (try normalizeSource(std.testing.allocator, original)).?;
    defer std.testing.allocator.free(clean);
    try std.testing.expectEqualStrings("// café\nvoid mainImage()\n{\n}\n", clean);
    try std.testing.expectEqual(4, std.mem.count(u8, clean, "\n"));
    try std.testing.expectEqual(@as(?[]u8, null), try normalizeSource(std.testing.allocator, "// café, “quote”\n"));
}

fn missingMainImage(log: []const u8) bool {
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "papertoyUserMainImage") == null) continue;
        for ([_][]const u8{ "no function with name", "no matching", "undefined", "not declared", "unresolved", "no definition" }) |reason| {
            if (std.ascii.indexOfIgnoreCase(line, reason) != null) return true;
        }
    }
    return false;
}

fn noteMissingMainImage(log: []const u8) void {
    if (missingMainImage(log)) std.debug.print("Note: No mainImage(out vec4, in vec2) entry point found (this looks like a Common/helper shader file).\n", .{});
}

test "missing mainImage detection distinguishes missing entry from unrelated errors" {
    try std.testing.expect(missingMainImage("0:91(2): error: no function with name 'papertoyUserMainImage'"));
    try std.testing.expect(missingMainImage("error: unresolved reference to function `papertoyUserMainImage'"));
    try std.testing.expect(!missingMainImage("error: 'samplingHelper' undefined\n0:1: papertoyUserMainImage"));
}

const SHADERTOY_POSTAMBLE =
    \\#undef mainImage
    \\
    \\vec3 papertoyRotateHue(vec3 c, float angle) {
    \\    const vec3 k = vec3(0.57735027);
    \\    float cs = cos(angle);
    \\    float sn = sin(angle);
    \\    return max(c * cs + cross(k, c) * sn + k * dot(k, c) * (1.0 - cs), vec3(0.0));
    \\}
    \\
    \\vec3 papertoyThemeHighlight(vec3 c) {
    \\    float peak = max(c.r, max(c.g, c.b));
    \\    float valley = min(c.r, min(c.g, c.b));
    \\    float chroma = peak - valley;
    \\    vec3 dir = peak > 1e-4 ? (c / peak) : vec3(1.0);
    \\    float tint = smoothstep(0.02, 0.22, chroma);
    \\    return mix(vec3(1.0), mix(vec3(1.0), dir, 0.72), tint);
    \\}
    \\
    \\vec3 papertoyApplyAudioVisuals(vec4 sampleColor, vec2 fragCoord) {
    \\    if (iAudioVisualFx == vec4(0.0)) return sampleColor.rgb;
    \\    vec3 color = sampleColor.rgb;
    \\    vec2 centered = (fragCoord - (iResolution.xy * 0.5)) / max(iResolution.y, 1.0);
    \\    float pulse = iAudioVisualPulse;
    \\    float warp = iAudioVisualWarp;
    \\    float glow = iAudioVisualGlow;
    \\    float energy = iAudioVisualEnergy;
    \\    float style = iAudioVisualStyle.x;
    \\
    \\    float luma = dot(color, vec3(0.2126, 0.7152, 0.0722));
    \\    vec3 themeLight = papertoyThemeHighlight(color);
    \\    vec3 themeWarm = papertoyRotateHue(themeLight, 0.26);
    \\    vec3 themeCool = papertoyRotateHue(themeLight, -0.32);
    \\    if (style < 0.5) {
    \\        color = mix(vec3(luma), color, 1.0 + glow * 0.65 + pulse * 0.35);
    \\        color = papertoyRotateHue(color, (pulse * 0.16 - glow * 0.12));
    \\        color = ((color - 0.5) * (1.0 + pulse * 1.10 + energy * 0.45)) + 0.5;
    \\        color += themeWarm * (0.14 * pulse);
    \\        color += themeCool * (0.12 * glow);
    \\        color += themeLight * (0.05 * energy * max(1.0 - length(centered), 0.0));
    \\    } else if (style < 1.5) {
    \\        color = mix(vec3(luma), color, 1.0 + pulse * 0.35);
    \\        color = papertoyRotateHue(color, pulse * 0.20);
    \\        color = ((color - 0.5) * (1.0 + pulse * 1.85 + energy * 0.50)) + 0.5;
    \\        color += themeWarm * (0.18 * pulse);
    \\    } else if (style < 2.5) {
    \\        float drift = sin(iTime * 0.55) * 0.36 * clamp(glow + energy * 0.5, 0.0, 1.5);
    \\        color = mix(vec3(luma), color, 1.0 + glow * 0.75);
    \\        color = papertoyRotateHue(color, drift);
    \\        color += themeCool * (0.11 * (glow + energy * 0.5));
    \\        color = ((color - 0.5) * (1.0 + glow * 0.70)) + 0.5;
    \\    } else if (style < 3.5) {
    \\        float flash = smoothstep(0.35, 0.95, pulse);
    \\        vec3 strobeTint = mix(vec3(max(luma, flash)), themeLight * max(luma + 0.35, flash), 0.58);
    \\        color = mix(color, strobeTint, flash * 0.92);
    \\        color = ((color - 0.5) * (1.0 + flash * 2.20)) + 0.5;
    \\    } else if (style < 4.5) {
    \\        color = papertoyRotateHue(color, 0.34 * clamp(energy + pulse * 0.5, 0.0, 1.4));
    \\        color += themeWarm * (0.15 * (energy + pulse * 0.6));
    \\        color = mix(vec3(luma * 0.92), color, 1.0 + glow * 0.55 + energy * 0.40);
    \\        color = ((color - 0.5) * (1.0 + energy * 0.95)) + 0.5;
    \\    } else if (style < 5.5) {
    \\        // Use short-side units for the curtain's spacing in either orientation.
    \\        centered = (fragCoord - 0.5 * iResolution.xy) / max(min(iResolution.x, iResolution.y), 1.0);
    \\        float hueWave = sin(centered.x * 5.0 + iTime * 0.9) * 0.25 * glow;
    \\        float veil = 0.5 + 0.5 * sin(centered.y * 5.0 + centered.x * 2.0 - iTime * 1.15);
    \\        float ribbon = pow(0.5 + 0.5 * cos(centered.x * 8.0 + veil * 1.7 + iTime * 0.65), 2.0);
    \\        color = papertoyRotateHue(color, hueWave);
    \\        color += mix(themeLight, themeCool, veil) * (0.04 + 0.16 * veil * ribbon) * (glow + energy * 0.45);
    \\    } else if (style < 6.5) {
    \\        centered = (fragCoord - 0.5 * iResolution.xy) / max(min(iResolution.x, iResolution.y), 1.0);
    \\        float ripple = sin(centered.y * 7.0 + iTime * 1.4);
    \\        float specular = pow(0.5 + 0.5 * cos(centered.x * 9.0 + ripple * 1.8 - iTime * 1.1), 4.0);
    \\        color += (color - vec3(luma)) * (0.13 * glow + 0.08 * pulse);
    \\        color += themeLight * specular * (0.10 * glow + 0.10 * pulse + 0.05 * warp);
    \\    } else {
    \\        centered = (fragCoord - 0.5 * iResolution.xy) / max(min(iResolution.x, iResolution.y), 1.0);
    \\        float radius = length(centered);
    \\        if (style < 7.5) {
    \\            float shimmer = sin(radius * 32.0 - iTime * 1.4);
    \\            vec3 light = papertoyRotateHue(themeLight, 0.24 * shimmer);
    \\            color += light * (0.65 + 0.35 * shimmer) * (0.11 * glow + 0.08 * pulse + 0.04 * warp);
    \\        } else {
    \\            float falloff = exp(-5.0 * radius * radius);
    \\            color += themeLight * falloff * (0.13 * pulse + 0.08 * energy);
    \\        }
    \\    }
    \\    // Gate every audio-induced color change, including contrast and flash offsets.
    \\    return max(mix(sampleColor.rgb, color, clamp(sampleColor.a, 0.0, 1.0)), vec3(0.0));
    \\}
    \\
    \\vec2 papertoyWarpAudioCoords(vec2 fragCoord) {
    \\    if (iAudioVisualFx == vec4(0.0)) return fragCoord;
    \\    vec2 centered = (fragCoord - (iResolution.xy * 0.5)) / max(iResolution.y, 1.0);
    \\    float pulse = iAudioVisualPulse;
    \\    float warp = iAudioVisualWarp;
    \\    float energy = iAudioVisualEnergy;
    \\    float style = iAudioVisualStyle.x;
    \\    vec2 radial = centered * (pulse * 72.0);
    \\    vec2 swirl = vec2(
    \\        sin(iTime * 1.7 + centered.y * 9.0),
    \\        cos(iTime * 1.3 + centered.x * 9.0)
    \\    ) * (warp * 34.0);
    \\    vec2 zoom = centered * ((pulse + energy) * -48.0);
    \\    if (style < 0.5) {
    \\        return fragCoord + radial + swirl + zoom;
    \\    } else if (style < 1.5) {
    \\        return fragCoord + (centered * (pulse * 120.0)) + (centered * (energy * -84.0));
    \\    } else if (style < 2.5) {
    \\        return fragCoord + (swirl * 1.55) + (centered.yx * vec2(12.0, -12.0) * warp);
    \\    } else if (style < 3.5) {
    \\        return fragCoord + (centered * (pulse * 96.0));
    \\    } else if (style < 4.5) {
    \\        return fragCoord + (centered * (energy * -36.0)) + (swirl * 0.75);
    \\    }
    \\    float shortSide = max(min(iResolution.x, iResolution.y), 1.0);
    \\    centered = (fragCoord - 0.5 * iResolution.xy) / shortSide;
    \\    if (style < 5.5) {
    \\        float curtain = sin(centered.x * 5.0 + centered.y * 2.2 + iTime * 0.9);
    \\        float billow = sin(centered.y * 4.0 - iTime * 0.7);
    \\        vec2 drift = vec2(0.38 * curtain + 0.24 * billow, curtain + 0.35 * billow);
    \\        return fragCoord + drift * shortSide * (0.035 * warp + 0.018 * energy + 0.014 * iAudioVisualGlow);
    \\    }
    \\    if (style < 6.5) {
    \\        float sway = sin(centered.y * 7.0 + iTime * 1.4);
    \\        float crossRipple = sin(centered.x * 8.0 + sway * (0.65 + warp * 0.75) - iTime * 1.2);
    \\        vec2 flow = vec2(sway + 0.35 * crossRipple, crossRipple + 0.28 * sway);
    \\        return fragCoord + flow * shortSide * (0.048 * warp + 0.025 * pulse);
    \\    }
    \\    float r2 = dot(centered, centered);
    \\    float angle;
    \\    if (style < 7.5) {
    \\        // Two diagonal waves form the facets. Move tangentially so
    \\        // even the shifting micro-grid preserves the radius of a sample.
    \\        vec2 diamond = vec2(centered.x + centered.y, centered.x - centered.y) * 52.0;
    \\        float facet = sin(diamond.x + iTime * 1.2) * cos(diamond.y - iTime * 0.9);
    \\        angle = 0.12 * warp * facet * exp(-2.0 * r2);
    \\    } else {
    \\        float breath = 0.85 + 0.15 * sin(iTime * 1.6);
    \\        angle = (0.26 * pulse + 0.16 * energy) * breath * exp(-5.0 * r2);
    \\    }
    \\    float c = cos(angle), s = sin(angle);
    \\    return 0.5 * iResolution.xy + (mat2(c, s, -s, c) * centered) * shortSide;
    \\}
    \\
    \\uniform float uPapertoyOpacity;
    \\uniform bool uPapertoyPremultiply;
    \\
    \\void main() {
    \\    vec2 papertoyFragCoord = papertoyWarpAudioCoords(gl_FragCoord.xy);
    \\    vec4 papertoyColor = vec4(0.0);
    \\    papertoyUserMainImage(papertoyColor, papertoyFragCoord);
    \\    papertoyColor.rgb = papertoyApplyAudioVisuals(papertoyColor, gl_FragCoord.xy);
    \\    float op = clamp(uPapertoyOpacity, 0.0, 1.0);
    \\    float alpha = clamp(papertoyColor.a * op, 0.0, 1.0);
    \\    vec3 rgb = uPapertoyPremultiply ? papertoyColor.rgb * op : papertoyColor.rgb;
    \\    _fragColor = vec4(rgb, alpha);
    \\}
;

/// A resolution for a shader program, defined by its width and height.
pub const Resolution = struct {
    width: u32,
    height: u32,
};

/// The vertices of a full-screen quad, used for rendering Shadertoy shaders.
// zig fmt: off
const SCREEN_VERTICES = [_]f32{
    -1.0, -1.0,
     1.0, -1.0,
     1.0,  1.0,
    -1.0,  1.0,
};
// zig fmt: on
const SCREEN_INDICES = [_]u8{
    0, 1, 2,
    2, 3, 0,
};

/// The data for Shadertoy uniforms.
const UniformData = extern struct {
    resolution: [3]f32 align(16) = .{ 0, 0, 0 },
    time: f32 align(4) = 1,
    time_delta: f32 align(4) = 1,
    frame_rate: f32 align(4) = 1,
    frame: i32 align(4) = 1,
    // std140 arrays have a 16-byte element stride, even for float and vec3.
    channel_time: [4][4]f32 align(16) = std.mem.zeroes([4][4]f32),
    channel_resolution: [4][4]f32 align(16) = std.mem.zeroes([4][4]f32),
    mouse: [4]f32 align(16) = .{ 0, 0, 0, 0 },
    date: [4]f32 align(16) = .{ 0, 0, 0, 0 },
    sample_rate: f32 align(4) = 48000,
    audio_bands: [4]f32 align(16) = .{ 0, 0, 0, 0 },
    audio_state: [4]f32 align(16) = .{ 0, 0, 0, 0 },
    audio_visualizer: [4]f32 align(16) = .{ 0, 0, 0, 0 },
    audio_visual_fx: [4]f32 align(16) = .{ 0, 0, 0, 0 },
    audio_visual_style: [4]f32 align(16) = .{ 0, 0, 0, 0 },
};

test "base shader packs channel arrays and audio vectors at GLSL std140 offsets" {
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(UniformData, "channel_time"));
    try std.testing.expectEqual(@as(usize, 96), @offsetOf(UniformData, "channel_resolution"));
    try std.testing.expectEqual(@as(usize, 208), @offsetOf(UniformData, "audio_bands"));
    try std.testing.expectEqual(@as(usize, 240), @offsetOf(UniformData, "audio_visualizer"));
    try std.testing.expectEqual(@as(usize, 288), @sizeOf(UniformData));
}

/// Wrapper around the UBO for Shadertoy uniforms.
const Uniforms = struct {
    /// The uniform buffer object for Shadertoy uniforms.
    ubo: gl.Buffer,
    /// The data for the uniforms. This can be changed as needed; before rendering,
    /// call `bind` to upload the data to the GPU and bind the UBO.
    data: UniformData,

    /// Initialize the uniforms object.
    pub fn init(data: UniformData) Uniforms {
        const ubo = gl.Buffer.gen();
        ubo.bind(.uniform_buffer);
        gl.bufferData(.uniform_buffer, UniformData, &.{data}, .dynamic_draw);
        gl.bindBufferBase(.uniform_buffer, 0, ubo);

        return Uniforms{ .ubo = ubo, .data = data };
    }

    /// Delete the uniforms object.
    pub fn deinit(self: *Uniforms) void {
        self.ubo.delete();
    }

    /// Bind and update the uniforms for rendering.
    pub fn bind(self: *Uniforms) void {
        gl.bindBufferBase(.uniform_buffer, 0, self.ubo);
        gl.bufferSubData(.uniform_buffer, 0, UniformData, &.{self.data});
    }
};

const AudioVisualUniforms = struct {
    fx: [4]f32 = .{ 0, 0, 0, 0 },
    style: [4]f32 = .{ 0, 0, 0, 0 },

    fn fromPayload(payload: AudioUniformPayload, modulation: VisualModulation) AudioVisualUniforms {
        if (!modulation.enabled) return .{};

        return .{
            .fx = payload.visualFx(modulation.strength),
            .style = .{ @floatFromInt(@intFromEnum(modulation.style)), 0, 0, 0 },
        };
    }
};

fn expectVec4Approx(expected: [4]f32, actual: [4]f32) !void {
    for (expected, actual) |expected_value, actual_value| {
        try std.testing.expectApproxEqAbs(expected_value, actual_value, 0.0001);
    }
}

test "AudioVisualUniforms derives modulation uniforms from audio payload" {
    const payload = AudioUniformPayload.fromSnapshot(.{
        .impact = 0.8,
        .energy = 0.6,
        .drive = 0.4,
        .brightness = 0.2,
    });

    const disabled = AudioVisualUniforms.fromPayload(payload, .{});
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 0 }, disabled.fx);
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 0 }, disabled.style);

    const enabled = AudioVisualUniforms.fromPayload(payload, .{
        .enabled = true,
        .strength = 2.0,
        .style = .heat,
    });
    try expectVec4Approx(.{ 1.5, 0.68, 0.3, 0.78 }, enabled.fx);
    try expectVec4Approx(.{ 4, 0, 0, 0 }, enabled.style);
    for ([_]VisualStyle{ .aurora, .liquid, .prism, .vortex }, [_]f32{ 5, 6, 7, 8 }) |style, value| {
        const uniforms = AudioVisualUniforms.fromPayload(payload, .{ .enabled = true, .strength = 2.0, .style = style });
        try expectVec4Approx(enabled.fx, uniforms.fx);
        try expectVec4Approx(.{ value, 0, 0, 0 }, uniforms.style);
    }
}

/// A Shadertoy-based shader program that will be rendered to an output.
pub const Shader = struct {
    /// The actual shader program.
    program: gl.Program,
    channels: ?ChannelResources = null,
    /// Uniforms specific to this shader.
    uniforms: Uniforms,
    /// The resolution of the shader.
    resolution: Resolution,
    /// The frame rate the shader is expected to run at.
    frame_rate: u32,
    /// The configured surface opacity.
    opacity: f32,
    /// The uniform location for the configured surface opacity.
    opacity_uniform: ?u32,
    premultiply_uniform: ?u32,
    /// The current frame number. Increments by one each time the shader is rendered.
    frame: u32 = 0,
    /// The last time the shader was rendered.
    last_rendered: std.time.Instant = undefined,
    /// Optional audio-driven time modulation for existing iTime-based shaders.
    time_modulation: TimeModulation = .{},
    /// Optional generic audio-driven visual modulation wrapper.
    visual_modulation: VisualModulation = .{},
    /// Keep sub-frame increments even after days of continuous playback.
    shader_time: f64 = 0,

    pub const Error = Allocator.Error || error{
        /// Failed to compile the shader.
        ShaderFailedToCompile,
        /// Failed to link the program.
        ProgramFailedToLink,
        ChannelUploadFailed,
    };

    /// Link the same stages without creating render buffers or drawing. Only the
    /// validator requests logical source numbers; existing wallpapers keep their
    /// historical __LINE__/__FILE__ values.
    pub fn buildProgram(allocator: Allocator, source: []const u8, common_source: ?[]const u8, comptime role: PassRole, comptime mode: enum { render, validate, mapped_diagnostic }, label: ?[]const u8) (Allocator.Error || error{ VertexFailedToCompile, ShaderFailedToCompile, ProgramFailedToLink })!gl.Program {
        const clean_source = try normalizeSource(allocator, source);
        defer if (clean_source) |bytes| allocator.free(bytes);
        const clean_common = if (common_source) |common| try normalizeSource(allocator, common) else null;
        defer if (clean_common) |bytes| allocator.free(bytes);
        var log: [8192]u8 = undefined;
        var used: i32 = 0;
        const vert = gl.Shader.create(.vertex);
        defer vert.delete();
        vert.source(1, &.{VERTEX_SHADER_SOURCE[0..]});
        vert.compile();
        if (vert.get(.compile_status) != gl.binding.TRUE) {
            if (label) |name| std.debug.print("[{s}] ", .{name});
            gl.binding.getShaderInfoLog(@intFromEnum(vert), log.len, &used, &log);
            std.log.err("vertex compile: {s}", .{log[0..@intCast(used)]});
            return error.VertexFailedToCompile;
        }

        const prefixes = if (mode == .mapped_diagnostic) mapped_preambles else preambles;
        for (prefixes, 0..) |preamble, attempt| {
            const frag = gl.Shader.create(.fragment);
            defer frag.delete();
            // OpenGL concatenates these strings directly. Keep the postamble's
            // #undef on its own line even if the shader ends without a newline.
            const postamble = if (role == .image) SHADERTOY_POSTAMBLE else BUFFER_POSTAMBLE;
            const suffix = if (mode == .mapped_diagnostic) "\n#line 1 2\n" ++ postamble else "\n" ++ postamble;
            if (common_source) |common|
                frag.source(5, &.{ preamble, clean_common orelse common, "\n", clean_source orelse source, suffix[0..] })
            else
                frag.source(3, &.{ preamble, clean_source orelse source, suffix[0..] });
            frag.compile();

            if (frag.get(.compile_status) != gl.binding.TRUE) {
                if (attempt != 0) continue;
                gl.binding.getShaderInfoLog(@intFromEnum(frag), log.len, &used, &log);
                if (textureConflict(log[0..@intCast(used)])) continue;
                break;
            }

            const program = gl.Program.create();
            program.attach(vert);
            program.attach(frag);
            program.link();
            if (program.get(.link_status) == gl.binding.TRUE) return program;
            defer program.delete();
            if (attempt != 0) continue;
            if (label) |name| std.debug.print("[{s}] ", .{name});
            gl.binding.getProgramInfoLog(@intFromEnum(program), log.len, &used, &log);
            std.log.err(if (mode == .render) "failed to link shader program!\n\nProgram log:\n{s}" else "program link: {s}", .{log[0..@intCast(used)]});
            if (mode != .mapped_diagnostic) noteMissingMainImage(log[0..@intCast(used)]);
            return error.ProgramFailedToLink;
        }
        if (label) |name| std.debug.print("[{s}] ", .{name});
        std.log.err(if (mode == .render) "failed to compile shader!\nThis might mean the shader is broken, or that it uses features of GLSL\nthat are beyond 3.30 core.\n\nShader log:\n{s}" else "fragment compile: {s}", .{log[0..@intCast(used)]});
        if (mode != .mapped_diagnostic) noteMissingMainImage(log[0..@intCast(used)]);
        return error.ShaderFailedToCompile;
    }

    /// Create the shader program with the given source code and parameters.
    pub fn create(allocator: Allocator, source: []const u8, resolution: Resolution, frame_rate: u32, opacity: f32, time_modulation: TimeModulation, visual_modulation: VisualModulation, slots: channel.Channels, common_source: ?[]const u8, comptime role: PassRole) Error!*Shader {
        const program = buildProgram(allocator, source, common_source, role, .render, null) catch |err| switch (err) {
            error.VertexFailedToCompile => return error.ShaderFailedToCompile,
            else => |e| return e,
        };
        errdefer program.delete();
        const self = try allocator.create(Shader);
        errdefer allocator.destroy(self);

        self.* = .{
            .program = program,
            .uniforms = .init(.{
                .resolution = .{ @floatFromInt(resolution.width), @floatFromInt(resolution.height), 1 },
                .frame_rate = @floatFromInt(frame_rate),
            }),
            .resolution = resolution,
            .frame_rate = frame_rate,
            .opacity = opacity,
            .opacity_uniform = program.uniformLocation("uPapertoyOpacity"),
            .premultiply_uniform = program.uniformLocation("uPapertoyPremultiply"),
            .time_modulation = time_modulation,
            .visual_modulation = visual_modulation,
        };
        errdefer self.uniforms.deinit();
        self.channels = try ChannelResources.init(allocator, slots, &self.uniforms.data.channel_resolution);

        // Reserve unit 4 as permanently unbound. A shader without channels
        // must never sample a postprocess target, even on its first draw.
        const unbound_unit = 4;
        program.use();
        inline for (0..4) |i| {
            const location = program.uniformLocation(std.fmt.comptimePrint("iChannel{d}", .{i}));
            gl.uniform1i(location, if (self.channels != null) i else unbound_unit);
        }

        return self;
    }

    /// Release the GL objects in their owning context.
    pub fn deinit(self: *Shader) void {
        if (self.channels) |*resources| resources.deinit();
        self.uniforms.deinit();
        self.program.delete();
    }

    pub fn updateAudioTexture(self: *Shader, image: *const audio.TextureSnapshot) void {
        if (self.channels) |*resources| resources.updateAudio(image, &self.uniforms.data.channel_time);
    }

    /// Render the shader to the currently bound framebuffer.
    pub fn render(self: *Shader, snapshot: AudioSnapshot) !void {
        const state = try self.beginFrame(snapshot, null);
        self.renderFrame(&state);
        self.frame += 1;
    }

    pub fn beginFrame(self: *Shader, snapshot: AudioSnapshot, texture: ?*const audio.TextureSnapshot) !FrameState {
        const now = try std.time.Instant.now();
        const delta_ns: f32 = if (self.frame == 0) 0 else @floatFromInt(now.since(self.last_rendered));
        const payload = AudioUniformPayload.fromSnapshot(snapshot);
        const delta = self.time_modulation.advance(&self.shader_time, delta_ns / std.time.ns_per_s, payload);
        self.last_rendered = now;
        return .{
            .time = @floatCast(self.shader_time),
            .time_delta = delta,
            .frame_rate = @floatFromInt(self.frame_rate),
            .frame = self.frame,
            .audio_snapshot = snapshot,
            .audio_uniforms = payload,
            .audio_texture = texture,
        };
    }

    pub fn offlineFrame(self: *const Shader, snapshot: AudioSnapshot, texture: ?*const audio.TextureSnapshot, sample_rate: u32) FrameState {
        const payload = AudioUniformPayload.fromSnapshot(snapshot);
        const rate: f64 = @floatFromInt(self.frame_rate);
        const delta: f32 = @floatCast(1 / rate);
        return .{
            .time = @floatCast(@as(f64, @floatFromInt(self.frame)) / rate),
            // Keep the export clock on the WAV timeline. The opt-in rate
            // multiplier is still available to shaders that integrate delta.
            .time_delta = if (self.frame == 0) 0 else if (self.time_modulation.enabled)
                delta * payload.timeMultiplier(self.time_modulation.strength)
            else
                delta,
            .frame_rate = @floatCast(rate),
            .frame = self.frame,
            .audio_snapshot = snapshot,
            .audio_uniforms = payload,
            .audio_texture = texture,
            .offline_ns = @as(u64, self.frame) * std.time.ns_per_s / self.frame_rate,
            .sample_rate = @floatFromInt(sample_rate),
        };
    }

    pub fn renderFrame(self: *Shader, state: *const FrameState) void {
        self.renderFrameWithOutput(state, self.opacity, false);
    }

    pub fn renderFrameWithOutput(self: *Shader, state: *const FrameState, opacity: f32, premultiply: bool) void {
        if (state.audio_texture) |texture| self.updateAudioTexture(texture);
        const data = &self.uniforms.data;
        data.resolution = .{ @floatFromInt(self.resolution.width), @floatFromInt(self.resolution.height), 1 };
        data.frame_rate = state.frame_rate;
        data.sample_rate = state.sample_rate;
        data.frame = @intCast(state.frame);
        data.time = state.time;
        data.time_delta = state.time_delta;
        self.draw(state.audio_uniforms, opacity, premultiply);
    }

    pub fn bindBuffer(self: *Shader, slot: usize, texture: gl.Texture, size: Resolution, time: f32) void {
        const resources = &self.channels.?;
        resources.textures[resources.texture_slots[slot]] = @intFromEnum(texture);
        self.uniforms.data.channel_resolution[slot] = .{ @floatFromInt(size.width), @floatFromInt(size.height), 1, 0 };
        self.uniforms.data.channel_time[slot] = .{ time, 0, 0, 0 };
    }

    /// Draw one silent frame without a wall clock or playback state.
    pub fn renderStill(self: *Shader, time: f32) void {
        self.uniforms.data.time = time;
        self.uniforms.data.time_delta = 0;
        self.uniforms.data.frame = 0;
        self.draw(AudioUniformPayload.fromSnapshot(.{}), self.opacity, false);
    }

    fn draw(self: *Shader, audio_uniforms: AudioUniformPayload, opacity: f32, premultiply: bool) void {
        self.program.use();
        gl.uniform1f(self.opacity_uniform, opacity);
        gl.uniform1i(self.premultiply_uniform, @intFromBool(premultiply));
        const visual_uniforms = AudioVisualUniforms.fromPayload(audio_uniforms, self.visual_modulation);
        self.uniforms.data.audio_bands = audio_uniforms.bands;
        self.uniforms.data.audio_state = audio_uniforms.state;
        self.uniforms.data.audio_visualizer = audio_uniforms.visualizer;
        self.uniforms.data.audio_visual_fx = visual_uniforms.fx;
        self.uniforms.data.audio_visual_style = visual_uniforms.style;
        self.uniforms.bind();

        if (self.channels) |*resources| resources.bind();
        defer if (self.channels != null) ChannelResources.unbind();
        gl.drawElements(.triangles, SCREEN_INDICES.len, .unsigned_byte, 0);
    }
};

/// OpenGL attributes common to all shaders. These only need to be created and used
/// once per thread.
pub const GlobalAttributes = struct {
    /// The vertex array object for the full-screen quad.
    vao: gl.VertexArray,
    /// The vertex buffer object for the full-screen quad.
    vbo: gl.Buffer,
    /// The Element Buffer Object for the full-screen quad, describing the indices
    /// of the vertices to draw.
    ebo: gl.Buffer,

    /// Initialize the global attributes for the current thread.
    /// An OpenGL context must be current when this is called.
    pub fn init() GlobalAttributes {
        const vao = gl.VertexArray.gen();
        errdefer vao.delete();

        const vbo = gl.Buffer.gen();
        errdefer vbo.delete();

        const ebo = gl.Buffer.gen();
        errdefer ebo.delete();

        vao.bind();
        vbo.bind(.array_buffer);
        ebo.bind(.element_array_buffer);

        // I'd like to use the glNamed* APIs here, but they are 4.5 only and we're
        // targeting 3.3 core. Too bad.
        gl.bufferData(.array_buffer, f32, &SCREEN_VERTICES, .static_draw);
        gl.vertexAttribPointer(0, 2, .float, false, 2 * @sizeOf(f32), 0);
        gl.enableVertexAttribArray(0);

        gl.bufferData(.element_array_buffer, u8, &SCREEN_INDICES, .static_draw);

        return GlobalAttributes{ .vao = vao, .vbo = vbo, .ebo = ebo };
    }

    /// Delete the global attributes.
    pub fn deinit(self: *GlobalAttributes) void {
        self.vbo.delete();
        self.vao.delete();
        self.ebo.delete();
    }

    /// Bind the global attributes for rendering.
    pub fn bind(self: GlobalAttributes) void {
        self.vao.bind();
        self.vbo.bind(.array_buffer);
        self.ebo.bind(.element_array_buffer);
    }
};
