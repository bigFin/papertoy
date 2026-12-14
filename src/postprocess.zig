const std = @import("std");
const Allocator = std.mem.Allocator;

const audio = @import("audio.zig");
const AudioSnapshot = audio.Snapshot;
const AudioUniformPayload = audio.UniformPayload;
const effects = @import("effects.zig");
const gl = @import("zgl");
const shader = @import("shader.zig");

const glb = gl.binding;

const PostProcessEffect = effects.PostProcessEffect;

pub const RenderTarget = struct {
    pub const Format = enum { rgba8, rgba16f };
    format: Format,
    framebuffer: gl.Framebuffer,
    texture: gl.Texture,
    resolution: shader.Resolution,

    pub fn init(resolution: shader.Resolution) !RenderTarget {
        return initWithFormat(resolution, .rgba8);
    }

    pub fn initFeedbackPair(resolution: shader.Resolution) ![2]RenderTarget {
        var first = try initWithFormat(resolution, .rgba16f);
        errdefer first.deinit();
        var second = try initWithFormat(resolution, first.format);
        first.clearTransparent();
        second.clearTransparent();
        return .{ first, second };
    }

    pub fn initWithFormat(resolution: shader.Resolution, format: Format) !RenderTarget {
        return allocate(resolution, format) catch |err| {
            if (format != .rgba16f or err != error.FramebufferIncomplete) return err;
            std.log.warn("RGBA16F framebuffer unsupported; falling back to RGBA8 (feedback clamped to 0..1)", .{});
            return allocate(resolution, .rgba8);
        };
    }

    fn allocate(resolution: shader.Resolution, format: Format) !RenderTarget {
        const texture = gl.Texture.gen();
        errdefer texture.delete();
        configureTexture2D(texture, resolution, format);
        const failure = glb.getError();
        if (failure == glb.OUT_OF_MEMORY) return error.TargetAllocationFailed;
        if (failure != glb.NO_ERROR) return error.FramebufferIncomplete;

        const framebuffer = gl.Framebuffer.gen();
        errdefer framebuffer.delete();
        framebuffer.bind(.buffer);
        defer gl.bindFramebuffer(.invalid, .buffer);
        framebuffer.texture2D(.buffer, .color0, .@"2d", texture, 0);

        // zgl's status enum has only .complete, so an unsupported format
        // would trap during the enum conversion instead of reaching fallback.
        if (glb.checkFramebufferStatus(glb.FRAMEBUFFER) != glb.FRAMEBUFFER_COMPLETE)
            return error.FramebufferIncomplete;

        return .{
            .format = format,
            .framebuffer = framebuffer,
            .texture = texture,
            .resolution = resolution,
        };
    }

    pub fn deinit(self: *RenderTarget) void {
        self.framebuffer.delete();
        self.texture.delete();
    }

    pub fn bind(self: *RenderTarget) void {
        self.framebuffer.bind(.buffer);
    }

    pub fn clearTransparent(self: *RenderTarget) void {
        self.bind();
        defer gl.bindFramebuffer(.invalid, .buffer);
        gl.clearColor(0, 0, 0, 0);
        gl.clear(.{ .color = true });
    }

    pub fn resize(self: *RenderTarget, resolution: shader.Resolution) !bool {
        return resizeTarget(self, resolution);
    }

    fn replace(self: *RenderTarget, resolution: shader.Resolution) !void {
        const new_target = try initWithFormat(resolution, self.format);
        self.deinit();
        self.* = new_target;
    }
};

fn resizeTarget(target: anytype, resolution: shader.Resolution) !bool {
    if (std.meta.eql(target.resolution, resolution)) return false;
    try target.replace(resolution);
    return true;
}

test "same-size resize preserves target state without reallocation" {
    const Target = struct {
        resolution: shader.Resolution,
        allocations: usize = 1,

        fn replace(self: *@This(), size: shader.Resolution) !void {
            self.allocations += 1;
            self.resolution = size;
        }
    };
    const original = Target{ .resolution = .{ .width = 800, .height = 600 } };
    var target = original;
    try std.testing.expect(!try resizeTarget(&target, original.resolution));
    try std.testing.expectEqualDeep(original, target);
    try std.testing.expect(try resizeTarget(&target, .{ .width = 801, .height = 600 }));
    try std.testing.expectEqual(2, target.allocations);
}

fn configureTexture2D(texture: gl.Texture, resolution: shader.Resolution, format: RenderTarget.Format) void {
    gl.activeTexture(.texture_0);
    bindTexture2D(texture);
    defer glb.bindTexture(glb.TEXTURE_2D, 0);
    glb.texImage2D(
        glb.TEXTURE_2D,
        0,
        if (format == .rgba16f) glb.RGBA16F else glb.RGBA8,
        @intCast(resolution.width),
        @intCast(resolution.height),
        0,
        glb.RGBA,
        if (format == .rgba16f) glb.HALF_FLOAT else glb.UNSIGNED_BYTE,
        null,
    );
    glb.texParameteri(glb.TEXTURE_2D, glb.TEXTURE_MIN_FILTER, glb.LINEAR);
    glb.texParameteri(glb.TEXTURE_2D, glb.TEXTURE_MAG_FILTER, glb.LINEAR);
    glb.texParameteri(glb.TEXTURE_2D, glb.TEXTURE_WRAP_S, glb.CLAMP_TO_EDGE);
    glb.texParameteri(glb.TEXTURE_2D, glb.TEXTURE_WRAP_T, glb.CLAMP_TO_EDGE);
}

fn bindTexture2D(texture: gl.Texture) void {
    glb.bindTexture(glb.TEXTURE_2D, @intFromEnum(texture));
}

fn setUniform4f(location: ?u32, values: [4]f32) void {
    gl.uniform4f(location, values[0], values[1], values[2], values[3]);
}

const POST_PROCESS_VERTEX_SOURCE =
    \\#version 330 core
    \\
    \\layout(location = 0) in vec2 position;
    \\out vec2 vUv;
    \\
    \\void main() {
    \\    vUv = position * 0.5 + 0.5;
    \\    gl_Position = vec4(position, 0.0, 1.0);
    \\}
;

const POST_PROCESS_FRAGMENT_SOURCE =
    \\#version 330 core
    \\
    \\in vec2 vUv;
    \\out vec4 fragColor;
    \\
    \\uniform sampler2D uInputTexture;
    \\uniform vec2 uResolution;
    \\uniform vec4 uAudioBands;
    \\uniform vec4 uAudioState;
    \\uniform vec4 uAudioVisualizer;
    \\uniform float uTime;
    \\uniform int uEffect;
    \\uniform float uPapertoyOutputOpacity;
    \\
    \\vec4 sampleInput(vec2 uv) {
    \\    return texture(uInputTexture, clamp(uv, 0.0, 1.0));
    \\}
    \\vec4 gradeWithCoverage(vec4 sampleColor, vec3 graded) {
    \\    float vis = max(clamp(sampleColor.a, 0.0, 1.0), clamp(max(sampleColor.r, max(sampleColor.g, sampleColor.b)), 0.0, 1.0));
    \\    return vec4(max(mix(sampleColor.rgb, graded, vis), vec3(0.0)), clamp(sampleColor.a, 0.0, 1.0));
    \\}
    \\vec4 applyPulseZoom(vec2 uv) {
    \\    vec2 centered = uv - 0.5;
    \\    float impact = uAudioVisualizer.x;
    \\    float energy = uAudioVisualizer.y;
    \\    float brightness = uAudioVisualizer.w;
    \\    float zoom = 1.0 - (impact * 0.07) + (energy * 0.025);
    \\    vec2 sampleUv = centered * zoom + 0.5;
    \\    vec2 swirl = vec2(
    \\        sin(uTime * 1.6 + centered.y * 11.0),
    \\        cos(uTime * 1.3 + centered.x * 11.0)
    \\    ) * (impact * 0.01);
    \\    vec4 sampleColor = sampleInput(sampleUv + swirl);
    \\    vec3 color = sampleColor.rgb;
    \\    float luma = dot(color, vec3(0.2126, 0.7152, 0.0722));
    \\    color = mix(vec3(luma), color, 1.0 + brightness * 0.18);
    \\    color = ((color - 0.5) * (1.0 + impact * 0.35 + energy * 0.16)) + 0.5;
    \\    color += vec3(0.05, 0.025, 0.01) * impact;
    \\    return gradeWithCoverage(sampleColor, color);
    \\}
    \\
    \\vec4 applyGlowGrade(vec2 uv) {
    \\    vec2 texel = 1.0 / max(uResolution, vec2(1.0));
    \\    float energy = uAudioVisualizer.y;
    \\    float brightness = uAudioVisualizer.w;
    \\    vec4 sampleColor = sampleInput(uv);
    \\    vec3 color = sampleColor.rgb;
    \\    vec3 glow = sampleInput(uv + texel * vec2(2.0, 0.0)).rgb;
    \\    glow += sampleInput(uv + texel * vec2(-2.0, 0.0)).rgb;
    \\    glow += sampleInput(uv + texel * vec2(0.0, 2.0)).rgb;
    \\    glow += sampleInput(uv + texel * vec2(0.0, -2.0)).rgb;
    \\    glow *= 0.25;
    \\    float luma = dot(color, vec3(0.2126, 0.7152, 0.0722));
    \\    vec3 graded = mix(vec3(luma), color, 1.0 + brightness * 0.22);
    \\    graded = ((graded - 0.5) * (1.0 + energy * 0.16)) + 0.5;
    \\    graded += glow * (energy * 0.10 + brightness * 0.06);
    \\    return gradeWithCoverage(sampleColor, graded);
    \\}
    \\
    \\vec4 applyHeatShift(vec2 uv) {
    \\    vec2 centered = uv - 0.5;
    \\    float bass = uAudioBands.y;
    \\    float impact = uAudioVisualizer.x;
    \\    float energy = uAudioVisualizer.y;
    \\    float wave = sin((centered.y * 18.0) + (uTime * 2.2)) * (bass * 0.002 + impact * 0.006);
    \\    vec2 offset = vec2(wave, 0.0);
    \\    vec4 red = sampleInput(uv + offset);
    \\    vec4 green = sampleInput(uv);
    \\    vec4 blue = sampleInput(uv - offset);
    \\    vec4 sampleColor = vec4(red.r, green.g, blue.b, (red.a + green.a + blue.a) / 3.0);
    \\    vec3 color = sampleColor.rgb;
    \\    vec3 warmth = vec3(1.0 + impact * 0.08, 1.0 + energy * 0.03, 1.0 - bass * 0.035);
    \\    color *= warmth;
    \\    color += vec3(0.08, 0.025, -0.02) * impact;
    \\    return gradeWithCoverage(sampleColor, color);
    \\}
    \\
    \\vec4 applyImpactFlash(vec2 uv) {
    \\    vec2 centered = uv - 0.5;
    \\    float radius = length(centered);
    \\    float beat = uAudioState.x;
    \\    float impact = uAudioVisualizer.x;
    \\    float brightness = uAudioVisualizer.w;
    \\    vec4 sampleColor = sampleInput(uv);
    \\    vec3 color = sampleColor.rgb;
    \\    float flash = clamp((impact * 0.75) + (beat * 0.55), 0.0, 1.5);
    \\    float ring = 1.0 - smoothstep(0.18, 0.46, abs(radius - (0.22 + flash * 0.10)));
    \\    float vignette = 1.0 - smoothstep(0.20, 0.82, radius);
    \\    color = mix(color, vec3(1.0, 0.92, 0.78), flash * (0.10 + ring * 0.20));
    \\    color += vec3(0.22, 0.12, 0.04) * flash * vignette;
    \\    color = ((color - 0.5) * (1.0 + flash * 0.22 + brightness * 0.18)) + 0.5;
    \\    return gradeWithCoverage(sampleColor, color);
    \\}
    \\
    \\vec4 applyShockRing(vec2 uv) {
    \\    vec2 centered = uv - 0.5;
    \\    float radius = length(centered);
    \\    float angle = atan(centered.y, centered.x);
    \\    float beat = uAudioState.x;
    \\    float impact = uAudioVisualizer.x;
    \\    float drive = uAudioVisualizer.z;
    \\    float brightness = uAudioVisualizer.w;
    \\    float phase = fract(uTime * 0.12 + impact * 0.18 + beat * 0.12);
    \\    float ring_radius = mix(0.12, 0.78, phase);
    \\    float ring_width = 0.035 + impact * 0.05;
    \\    float ring_activity = clamp(beat + impact + drive * 0.5 + brightness * 0.25, 0.0, 1.0);
    \\    float ring = (1.0 - smoothstep(ring_width, ring_width + 0.20, abs(radius - ring_radius))) * ring_activity;
    \\    float ripple = sin((radius * 68.0) - (uTime * 7.0) + angle * 4.0) * ring;
    \\    vec2 direction = normalize(centered + vec2(0.0001));
    \\    vec2 warp = direction * (ripple * (0.006 + impact * 0.018));
    \\    vec4 red = sampleInput(uv + warp * 1.4);
    \\    vec4 green = sampleInput(uv - warp * 0.6);
    \\    vec4 blue = sampleInput(uv + vec2(-warp.y, warp.x));
    \\    vec4 sampleColor = vec4(red.r, green.g, blue.b, (red.a + green.a + blue.a) / 3.0);
    \\    vec3 color = sampleColor.rgb;
    \\    color = mix(color, vec3(0.98, 0.72, 0.38), ring * impact * 0.24);
    \\    color = ((color - 0.5) * (1.0 + ring * (0.35 + drive * 0.25))) + 0.5;
    \\    color += vec3(0.16, 0.06, 0.22) * ring * brightness;
    \\    return gradeWithCoverage(sampleColor, color);
    \\}
    \\
    \\void main() {
    \\    vec4 result;
    \\    if (uEffect == 0) {
    \\        result = applyPulseZoom(vUv);
    \\    } else if (uEffect == 1) {
    \\        result = applyGlowGrade(vUv);
    \\    } else if (uEffect == 2) {
    \\        result = applyHeatShift(vUv);
    \\    } else if (uEffect == 3) {
    \\        result = applyImpactFlash(vUv);
    \\    } else if (uEffect == 4) {
    \\        result = applyShockRing(vUv);
    \\    } else {
    \\        result = sampleInput(vUv);
    \\    }
    \\    float op = clamp(uPapertoyOutputOpacity, 0.0, 1.0);
    \\    fragColor = vec4(max(result.rgb, vec3(0.0)) * op, clamp(result.a * op, 0.0, 1.0));
    \\}
;

pub const PostProcessProgram = struct {
    program: gl.Program,
    input_texture_uniform: ?u32,
    resolution_uniform: ?u32,
    audio_bands_uniform: ?u32,
    audio_state_uniform: ?u32,
    audio_visualizer_uniform: ?u32,
    time_uniform: ?u32,
    effect_uniform: ?u32,
    strength_uniform: ?u32,
    output_opacity_uniform: ?u32,

    pub fn init(allocator: Allocator) !PostProcessProgram {
        return initWithFragmentSource(allocator, POST_PROCESS_FRAGMENT_SOURCE, "built-in");
    }

    pub fn initCustom(allocator: Allocator, source: []const u8, label: []const u8) !PostProcessProgram {
        return initWithFragmentSource(allocator, source, label);
    }

    fn initWithFragmentSource(allocator: Allocator, source: []const u8, label: []const u8) !PostProcessProgram {
        const clean = try shader.normalizeSource(allocator, source);
        defer if (clean) |bytes| allocator.free(bytes);
        const vert = gl.Shader.create(.vertex);
        defer vert.delete();
        vert.source(1, &.{POST_PROCESS_VERTEX_SOURCE[0..]});
        vert.compile();

        const frag = gl.Shader.create(.fragment);
        defer frag.delete();
        frag.source(1, &.{clean orelse source});
        frag.compile();

        const frag_compiled = frag.get(.compile_status) == gl.binding.TRUE;
        if (!frag_compiled) {
            const log = try frag.getCompileLog(allocator);
            defer allocator.free(log);
            std.log.err("failed to compile {s} post-process shader:\n{s}", .{ label, log });
            return error.ShaderFailedToCompile;
        }

        const program = gl.Program.create();
        errdefer program.delete();
        program.attach(vert);
        program.attach(frag);
        program.link();
        if (program.get(.link_status) != gl.binding.TRUE) {
            const log = try program.getCompileLog(allocator);
            defer allocator.free(log);
            std.log.err("failed to link {s} post-process shader:\n{s}", .{ label, log });
            return error.ProgramFailedToLink;
        }

        return .{
            .program = program,
            .input_texture_uniform = program.uniformLocation("uInputTexture"),
            .resolution_uniform = program.uniformLocation("uResolution"),
            .audio_bands_uniform = program.uniformLocation("uAudioBands"),
            .audio_state_uniform = program.uniformLocation("uAudioState"),
            .audio_visualizer_uniform = program.uniformLocation("uAudioVisualizer"),
            .time_uniform = program.uniformLocation("uTime"),
            .effect_uniform = program.uniformLocation("uEffect"),
            .strength_uniform = program.uniformLocation("uStrength"),
            .output_opacity_uniform = program.uniformLocation("uPapertoyOutputOpacity"),
        };
    }

    pub fn deinit(self: *PostProcessProgram, allocator: Allocator) void {
        _ = allocator;
        self.program.delete();
    }
};

pub const PostProcessPass = struct {
    resolution: shader.Resolution,
    effect: ?PostProcessEffect = null,
    custom_program: ?PostProcessProgram = null,
    strength: f32 = 1.0,
    started: bool = false,
    first_rendered: std.time.Instant = undefined,

    pub fn init(resolution: shader.Resolution, effect: PostProcessEffect) PostProcessPass {
        return .{
            .resolution = resolution,
            .effect = effect,
        };
    }

    pub fn initCustom(allocator: Allocator, resolution: shader.Resolution, source: []const u8, label: []const u8) !PostProcessPass {
        return .{
            .resolution = resolution,
            .custom_program = try PostProcessProgram.initCustom(allocator, source, label),
        };
    }

    pub fn deinit(self: *PostProcessPass, allocator: Allocator) void {
        if (self.custom_program) |*program| {
            program.deinit(allocator);
            self.custom_program = null;
        }
    }

    pub fn render(self: *PostProcessPass, shared_program: ?*PostProcessProgram, input_texture: gl.Texture, snapshot: AudioSnapshot, opacity: f32) !void {
        if (!self.started) {
            self.first_rendered = try std.time.Instant.now();
            self.started = true;
        }
        const now = try std.time.Instant.now();
        const total_time: f32 = @floatFromInt(now.since(self.first_rendered));

        var audio_uniforms = AudioUniformPayload.fromSnapshot(snapshot).withEffectStrength(self.strength);
        if (self.effect != null) {
            // Built-in Heat, Flash and Ring also read bass, beat and drive directly.
            audio_uniforms.bands[1] *= self.strength;
            audio_uniforms.state[0] *= self.strength;
            audio_uniforms.visualizer[2] *= self.strength;
        }
        const program = if (self.custom_program) |*custom_program| custom_program else shared_program orelse return error.InvalidPipelineValue;

        program.program.use();
        gl.uniform1i(program.input_texture_uniform, 0);
        gl.uniform2f(program.resolution_uniform, @floatFromInt(self.resolution.width), @floatFromInt(self.resolution.height));
        setUniform4f(program.audio_bands_uniform, audio_uniforms.bands);
        setUniform4f(program.audio_state_uniform, audio_uniforms.state);
        setUniform4f(program.audio_visualizer_uniform, audio_uniforms.visualizer);
        gl.uniform1f(program.time_uniform, total_time / std.time.ns_per_s);
        gl.uniform1f(program.strength_uniform, self.strength);
        if (self.effect != null) gl.uniform1f(program.output_opacity_uniform, opacity);
        gl.uniform1i(program.effect_uniform, if (self.effect) |effect| effect.shaderValue() else -1);

        gl.activeTexture(.texture_0);
        bindTexture2D(input_texture);
        defer glb.bindTexture(glb.TEXTURE_2D, 0);
        gl.drawElements(.triangles, 6, .unsigned_byte, 0);
    }
};
