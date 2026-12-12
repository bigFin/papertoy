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

pub const TimeModulation = struct {
    enabled: bool = false,
    strength: f32 = 1.0,

    fn advance(self: TimeModulation, shader_time: *f32, delta: f32, payload: AudioUniformPayload) f32 {
        const modulated = delta * payload.timeMultiplier(self.strength);
        const next = shader_time.* + modulated;
        // Pipeline files can supply larger strengths than the CLI. Never
        // persist an overflow into subsequent frames, even after silence.
        if (!std.math.isFinite(next)) return 0;
        shader_time.* = next;
        return modulated;
    }
};

test "sustained maximum modulation keeps shader time finite and silence restores normal speed" {
    const loud = AudioUniformPayload.fromSnapshot(.{ .impact = 1, .drive = 1, .energy = 1 });
    const silent = AudioUniformPayload.fromSnapshot(.{});
    const modulation = TimeModulation{ .enabled = true, .strength = 10 };
    var shader_time: f32 = 0;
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
pub const PassRole = enum { image, buffer };
pub const FrameState = struct {
    time: f32,
    time_delta: f32,
    frame_rate: f32,
    frame: u32,
    audio_snapshot: AudioSnapshot,
    audio_uniforms: AudioUniformPayload,
    audio_texture: ?*const audio.TextureSnapshot,
};

const BUFFER_POSTAMBLE =
    \\#undef mainImage
    \\void main() {
    \\    vec4 color = vec4(0.0);
    \\    papertoyUserMainImage(color, gl_FragCoord.xy);
    \\    _fragColor = color;
    \\}
;

test "plain sources retain the 48 line prefix and feedback is passed through" {
    try std.testing.expectEqual(48, std.mem.count(u8, SHADERTOY_PREAMBLE, "\n"));
    try std.testing.expect(std.mem.endsWith(u8, SHADERTOY_PREAMBLE, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, BUFFER_POSTAMBLE, "_fragColor = color;") != null);
}
const SHADERTOY_POSTAMBLE =
    \\#undef mainImage
    \\
    \\vec3 papertoyApplyAudioVisuals(vec3 color, vec2 fragCoord) {
    \\    vec2 centered = (fragCoord - (iResolution.xy * 0.5)) / max(iResolution.y, 1.0);
    \\    float pulse = iAudioVisualPulse;
    \\    float warp = iAudioVisualWarp;
    \\    float glow = iAudioVisualGlow;
    \\    float energy = iAudioVisualEnergy;
    \\    float style = iAudioVisualStyle.x;
    \\
    \\    float luma = dot(color, vec3(0.2126, 0.7152, 0.0722));
    \\    if (style < 0.5) {
    \\        color = mix(vec3(luma), color, 1.0 + glow * 0.85 + pulse * 0.45);
    \\        color = ((color - 0.5) * (1.0 + pulse * 1.10 + energy * 0.45)) + 0.5;
    \\        color += vec3(0.18, 0.08, 0.03) * pulse;
    \\        color += vec3(0.05, 0.10, 0.18) * glow;
    \\        color += vec3(0.05, 0.035, 0.02) * (energy * (1.0 - length(centered)));
    \\    } else if (style < 1.5) {
    \\        color = ((color - 0.5) * (1.0 + pulse * 1.85 + energy * 0.50)) + 0.5;
    \\        color += vec3(0.24, 0.12, 0.04) * pulse;
    \\    } else if (style < 2.5) {
    \\        color = mix(vec3(luma), color, 1.0 + glow * 1.05);
    \\        color += vec3(0.04, 0.08, 0.18) * (glow + energy * 0.5);
    \\        color = ((color - 0.5) * (1.0 + glow * 0.70)) + 0.5;
    \\    } else if (style < 3.5) {
    \\        float flash = smoothstep(0.35, 0.95, pulse);
    \\        color = mix(color, vec3(max(luma, flash)), flash * 0.95);
    \\        color = ((color - 0.5) * (1.0 + flash * 2.20)) + 0.5;
    \\    } else {
    \\        color += vec3(0.22, 0.06, 0.01) * (energy + pulse * 0.6);
    \\        color = mix(vec3(luma * 0.9), color, 1.0 + glow * 0.65 + energy * 0.45);
    \\        color = ((color - 0.5) * (1.0 + energy * 0.95)) + 0.5;
    \\    }
    \\    return max(color, vec3(0.0));
    \\}
    \\
    \\vec2 papertoyWarpAudioCoords(vec2 fragCoord) {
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
    \\    } else {
    \\        return fragCoord + (centered * (energy * -36.0)) + (swirl * 0.75);
    \\    }
    \\}
    \\
    \\uniform float uPapertoyOpacity;
    \\
    \\void main() {
    \\    vec2 papertoyFragCoord = papertoyWarpAudioCoords(gl_FragCoord.xy);
    \\    vec4 papertoyColor = vec4(0.0);
    \\    papertoyUserMainImage(papertoyColor, papertoyFragCoord);
    \\    papertoyColor.rgb = papertoyApplyAudioVisuals(papertoyColor.rgb, gl_FragCoord.xy);
    \\    _fragColor = vec4(papertoyColor.rgb, clamp(papertoyColor.a * uPapertoyOpacity, 0.0, 1.0));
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
    /// The current frame number. Increments by one each time the shader is rendered.
    frame: u32 = 0,
    /// The first time the shader was rendered.
    first_rendered: std.time.Instant = undefined,
    /// The last time the shader was rendered.
    last_rendered: std.time.Instant = undefined,
    /// Optional audio-driven time modulation for existing iTime-based shaders.
    time_modulation: TimeModulation = .{},
    /// Optional generic audio-driven visual modulation wrapper.
    visual_modulation: VisualModulation = .{},
    /// The time value currently exposed to the shader.
    shader_time: f32 = 0,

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
    pub fn buildProgram(source: []const u8, common_source: ?[]const u8, comptime role: PassRole, comptime mode: enum { render, validate, mapped_diagnostic }, label: ?[]const u8) error{ VertexFailedToCompile, ShaderFailedToCompile, ProgramFailedToLink }!gl.Program {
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

        const frag = gl.Shader.create(.fragment);
        defer frag.delete();
        {
            const prefix = if (mode == .mapped_diagnostic) SHADERTOY_PREAMBLE ++ "\n#line 1 1\n" else SHADERTOY_PREAMBLE;
            // OpenGL concatenates these strings directly. Keep the postamble's
            // #undef on its own line even if the shader ends without a newline.
            const postamble = if (role == .image) SHADERTOY_POSTAMBLE else BUFFER_POSTAMBLE;
            const suffix = if (mode == .mapped_diagnostic) "\n#line 1 2\n" ++ postamble else "\n" ++ postamble;
            if (common_source) |common|
                frag.source(5, &.{ prefix[0..], common, "\n", source, suffix[0..] })
            else
                frag.source(3, &.{ prefix[0..], source, suffix[0..] });
            frag.compile();

            const frag_compiled = frag.get(.compile_status) == gl.binding.TRUE;
            if (!frag_compiled) {
                if (label) |name| std.debug.print("[{s}] ", .{name});
                gl.binding.getShaderInfoLog(@intFromEnum(frag), log.len, &used, &log);
                std.log.err(if (mode == .render) "failed to compile shader!\nThis might mean the shader is broken, or that it uses features of GLSL\nthat are beyond 3.30 core.\n\nShader log:\n{s}" else "fragment compile: {s}", .{log[0..@intCast(used)]});
                return error.ShaderFailedToCompile;
            }
        }

        const program = gl.Program.create();
        errdefer program.delete();

        program.attach(vert);
        program.attach(frag);
        program.link();
        const program_linked = program.get(.link_status) == gl.binding.TRUE;
        if (!program_linked) {
            if (label) |name| std.debug.print("[{s}] ", .{name});
            gl.binding.getProgramInfoLog(@intFromEnum(program), log.len, &used, &log);
            std.log.err(if (mode == .render) "failed to link shader program!\n\nProgram log:\n{s}" else "program link: {s}", .{log[0..@intCast(used)]});
            return error.ProgramFailedToLink;
        }
        return program;
    }

    /// Create the shader program with the given source code and parameters.
    pub fn create(allocator: Allocator, source: []const u8, resolution: Resolution, frame_rate: u32, opacity: f32, time_modulation: TimeModulation, visual_modulation: VisualModulation, slots: channel.Channels, common_source: ?[]const u8, comptime role: PassRole) Error!*Shader {
        const program = buildProgram(source, common_source, role, .render, null) catch |err| switch (err) {
            error.VertexFailedToCompile => return error.ShaderFailedToCompile,
            else => |e| return e,
        };
        errdefer program.delete();
        const self = try allocator.create(Shader);
        errdefer allocator.destroy(self);

        self.* = .{
            .program = program,
            .uniforms = .init(.{
                .resolution = .{ @floatFromInt(resolution.width), @floatFromInt(resolution.height), 0 },
                .frame_rate = @floatFromInt(frame_rate),
            }),
            .resolution = resolution,
            .frame_rate = frame_rate,
            .opacity = opacity,
            .opacity_uniform = program.uniformLocation("uPapertoyOpacity"),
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
        if (self.frame == 0) {
            self.first_rendered = try std.time.Instant.now();
            self.last_rendered = self.first_rendered;
        }

        const now = try std.time.Instant.now();
        const total_ns: f32 = @floatFromInt(now.since(self.first_rendered));
        const delta_ns: f32 = @floatFromInt(now.since(self.last_rendered));

        var delta = delta_ns / std.time.ns_per_s;
        const payload = AudioUniformPayload.fromSnapshot(snapshot);
        if (self.time_modulation.enabled) {
            delta = self.time_modulation.advance(&self.shader_time, delta, payload);
        } else {
            self.shader_time = total_ns / std.time.ns_per_s;
        }
        self.last_rendered = now;
        return .{
            .time = self.shader_time,
            .time_delta = delta,
            .frame_rate = @floatFromInt(self.frame_rate),
            .frame = self.frame,
            .audio_snapshot = snapshot,
            .audio_uniforms = payload,
            .audio_texture = texture,
        };
    }

    pub fn renderFrame(self: *Shader, state: *const FrameState) void {
        if (state.audio_texture) |texture| self.updateAudioTexture(texture);
        const data = &self.uniforms.data;
        data.resolution = .{ @floatFromInt(self.resolution.width), @floatFromInt(self.resolution.height), 0 };
        data.frame_rate = state.frame_rate;
        data.frame = @intCast(state.frame);
        data.time = state.time;
        data.time_delta = state.time_delta;
        self.draw(state.audio_uniforms);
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
        self.draw(AudioUniformPayload.fromSnapshot(.{}));
    }

    fn draw(self: *Shader, audio_uniforms: AudioUniformPayload) void {
        self.program.use();
        gl.uniform1f(self.opacity_uniform, self.opacity);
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
