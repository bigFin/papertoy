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
    \\uniform float uShockAge;
    \\uniform float uShockStrength;
    \\uniform int uEffect;
    \\uniform float uStrength;
    \\uniform float uPapertoyOutputOpacity;
    \\
    \\vec4 sampleInput(vec2 uv) {
    \\    return texture(uInputTexture, clamp(uv, 0.0, 1.0));
    \\}
    \\vec4 gradeWithCoverage(vec4 sampleColor, vec3 graded) {
    \\    float vis = max(clamp(sampleColor.a, 0.0, 1.0), clamp(max(sampleColor.r, max(sampleColor.g, sampleColor.b)), 0.0, 1.0));
    \\    return vec4(max(mix(sampleColor.rgb, graded, vis), vec3(0.0)), clamp(sampleColor.a, 0.0, 1.0));
    \\}
    \\vec3 rotateHue(vec3 c, float angle) {
    \\    const vec3 k = vec3(0.57735027);
    \\    float cs = cos(angle);
    \\    float sn = sin(angle);
    \\    return max(c * cs + cross(k, c) * sn + k * dot(k, c) * (1.0 - cs), vec3(0.0));
    \\}
    \\float chromaOf(vec3 c) {
    \\    return max(c.r, max(c.g, c.b)) - min(c.r, min(c.g, c.b));
    \\}
    \\vec4 splitThemeChannels(vec4 red, vec4 green, vec4 blue) {
    \\    // Keep spatial movement on gray textures, but never turn a luminance
    \\    // edge into an RGB fringe just because the taps moved apart.
    \\    float chroma = max(chromaOf(red.rgb), max(chromaOf(green.rgb), chromaOf(blue.rgb)));
    \\    float split = smoothstep(0.004, 0.028, chroma);
    \\    vec3 color = mix((red.rgb + green.rgb + blue.rgb) / 3.0, vec3(red.r, green.g, blue.b), split);
    \\    return vec4(color, (red.a + green.a + blue.a) / 3.0);
    \\}
    \\vec4 sampleThemePalette() {
    \\    // Sample five points across the shader frame to derive a palette-consistent
    \\    // accent weighted by chroma so dark backgrounds do not wash out theme hues.
    \\    vec3 taps[5];
    \\    taps[0] = sampleInput(vec2(0.50, 0.50)).rgb;
    \\    taps[1] = sampleInput(vec2(0.25, 0.25)).rgb;
    \\    taps[2] = sampleInput(vec2(0.75, 0.25)).rgb;
    \\    taps[3] = sampleInput(vec2(0.25, 0.75)).rgb;
    \\    taps[4] = sampleInput(vec2(0.75, 0.75)).rgb;
    \\    vec3 accum = vec3(0.0);
    \\    float wSum = 0.0;
    \\    float maxChroma = 0.0;
    \\    for (int i = 0; i < 5; i++) {
    \\        vec3 c = taps[i];
    \\        float chroma = chromaOf(c);
    \\        float luma = dot(c, vec3(0.2126, 0.7152, 0.0722));
    \\        float w = chroma * chroma + 0.025 * luma + 1e-4;
    \\        accum += c * w;
    \\        wSum += w;
    \\        maxChroma = max(maxChroma, chroma);
    \\    }
    \\    return vec4(accum / max(wSum, 1e-4), maxChroma);
    \\}
    \\vec4 framePalette;
    \\vec3 themeAccent(vec3 localColor) {
    \\    float localChroma = chromaOf(localColor);
    \\    vec3 blended = mix(framePalette.rgb, localColor, 0.35);
    \\    float peak = max(blended.r, max(blended.g, blended.b));
    \\    vec3 dir = peak > 1e-4 ? (blended / peak) : vec3(1.0);
    \\    float tint = smoothstep(0.02, 0.22, max(framePalette.a, localChroma));
    \\    return mix(vec3(1.0), mix(vec3(1.0), dir, 0.78), tint);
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
    \\    vec3 accent = themeAccent(color);
    \\    float luma = dot(color, vec3(0.2126, 0.7152, 0.0722));
    \\    color = mix(vec3(luma), color, 1.0 + brightness * 0.18);
    \\    color = ((color - 0.5) * (1.0 + impact * 0.35 + energy * 0.16)) + 0.5;
    \\    color += accent * (0.055 * impact);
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
    \\    vec4 sampleColor = splitThemeChannels(red, green, blue);
    \\    vec3 color = sampleColor.rgb;
    \\    vec3 accent = themeAccent(color);
    \\    float shiftAngle = 0.30 * clamp(impact * 0.75 + energy * 0.35, 0.0, 1.2);
    \\    color = rotateHue(color, shiftAngle);
    \\    float luma = dot(color, vec3(0.2126, 0.7152, 0.0722));
    \\    color = mix(vec3(luma), color, 1.0 + energy * 0.14 + bass * 0.08);
    \\    color += rotateHue(accent, 0.24) * (0.07 * impact);
    \\    return gradeWithCoverage(sampleColor, color);
    \\}
    \\
    \\vec4 applyImpactFlash(vec2 uv) {
    \\    vec2 aspect = uResolution / max(min(uResolution.x, uResolution.y), 1.0);
    \\    vec2 p = (uv - 0.5) * aspect;
    \\    float radius = length(p);
    \\    float beat = uAudioState.x;
    \\    float impact = uAudioVisualizer.x;
    \\    float brightness = uAudioVisualizer.w;
    \\    vec4 sampleColor = sampleInput(uv);
    \\    vec3 color = sampleColor.rgb;
    \\    vec3 accent = themeAccent(color);
    \\    vec3 highlight = mix(vec3(1.0), accent, 0.45);
    \\    float flash = clamp((impact * 0.75) + (beat * 0.55), 0.0, 1.5);
    \\    float ring = 1.0 - smoothstep(0.18, 0.46, abs(radius - (0.22 + flash * 0.10)));
    \\    float vignette = 1.0 - smoothstep(0.20, 0.82, radius);
    \\    color = mix(color, highlight, flash * (0.10 + ring * 0.20));
    \\    color += accent * (0.16 * flash * vignette);
    \\    color = ((color - 0.5) * (1.0 + flash * 0.22 + brightness * 0.18)) + 0.5;
    \\    return gradeWithCoverage(sampleColor, color);
    \\}
    \\
    \\vec4 applyShockRing(vec2 uv) {
    \\    if (uShockStrength <= 0.0) return sampleInput(uv);
    \\    vec2 aspect = uResolution / max(min(uResolution.x, uResolution.y), 1.0);
    \\    vec2 p = (uv - 0.5) * aspect;
    \\    float radius = length(p);
    \\    float phase = clamp(uShockAge / 0.42, 0.0, 1.0);
    \\    float distanceToFront = radius - mix(0.08, length(aspect) * 0.5, phase);
    \\    float ring = (1.0 - smoothstep(0.008, 0.052, abs(distanceToFront)))
    \\                 * (1.0 - smoothstep(0.48, 1.0, phase)) * uShockStrength;
    \\    if (ring <= 0.0) return sampleInput(uv);
    \\    float angle = atan(p.y, p.x);
    \\    vec2 direction = vec2(cos(angle), sin(angle));
    \\    vec2 warp = direction * (0.022 * sin(distanceToFront * 80.0) * ring);
    \\    vec4 red = sampleInput(uv + warp * 1.4 / aspect);
    \\    vec4 green = sampleInput(uv - warp * 0.6 / aspect);
    \\    vec4 blue = sampleInput(uv + vec2(-warp.y, warp.x) / aspect);
    \\    vec4 sampleColor = splitThemeChannels(red, green, blue);
    \\    vec3 color = sampleColor.rgb;
    \\    vec3 accent = themeAccent(color);
    \\    vec3 crest = mix(vec3(1.0), accent, 0.58);
    \\    vec3 rim = rotateHue(accent, -0.38);
    \\    color = mix(color, crest, ring * 0.34);
    \\    color += rim * (0.14 * ring);
    \\    return gradeWithCoverage(sampleColor, color);
    \\}
    \\
    \\vec4 applyPrismBloom(vec2 uv) {
    \\    const vec3 lumaWeights = vec3(0.2126, 0.7152, 0.0722);
    \\    float treble = clamp(uAudioBands.w * uStrength, 0.0, 1.0);
    \\    float impact = clamp(uAudioVisualizer.x * uStrength, 0.0, 1.0);
    \\    float energy = clamp(uAudioVisualizer.y * uStrength, 0.0, 1.0);
    \\    vec4 source = sampleInput(uv);
    \\    float lift = 0.10 * treble + 0.15 * impact + 0.15 * energy;
    \\    if (lift <= 0.0) return source;
    \\    vec3 accent = themeAccent(source.rgb);
    \\    vec2 aspect = uResolution / max(min(uResolution.x, uResolution.y), 1.0);
    \\    vec2 span = (0.009 + 0.011 * energy) / aspect;
    \\    float luma = dot(source.rgb, lumaWeights);
    \\    float halo = 0.24 * luma + 0.13 * (
    \\        dot(sampleInput(uv + vec2(span.x, 0.0)).rgb, lumaWeights) +
    \\        dot(sampleInput(uv - vec2(span.x, 0.0)).rgb, lumaWeights) +
    \\        dot(sampleInput(uv + vec2(0.0, span.y)).rgb, lumaWeights) +
    \\        dot(sampleInput(uv - vec2(0.0, span.y)).rgb, lumaWeights));
    \\    halo += 0.06 * (
    \\        dot(sampleInput(uv + span).rgb, lumaWeights) +
    \\        dot(sampleInput(uv - span).rgb, lumaWeights) +
    \\        dot(sampleInput(uv + vec2(span.x, -span.y)).rgb, lumaWeights) +
    \\        dot(sampleInput(uv + vec2(-span.x, span.y)).rgb, lumaWeights));
    \\    // Split luminance edges, not RGB channels, so even textured grays stay gray.
    \\    vec2 radial = (uv - 0.5) * (0.013 * treble + 0.008 * impact);
    \\    float inner = max(dot(sampleInput(uv - radial).rgb, lumaWeights) - luma, 0.0);
    \\    float outer = max(dot(sampleInput(uv + radial).rgb, lumaWeights) - luma, 0.0);
    \\    float angle = 0.28 * max(treble, impact);
    \\    vec3 prism = rotateHue(accent, angle) * inner + rotateHue(accent, -angle) * outer;
    \\    return gradeWithCoverage(source, source.rgb + accent * lift * halo + prism * (0.22 * treble + 0.15 * impact));
    \\}
    \\
    \\vec4 applyBassRipple(vec2 uv) {
    \\    vec2 aspect = uResolution / max(min(uResolution.x, uResolution.y), 1.0);
    \\    vec2 p = (uv - 0.5) * aspect;
    \\    float radius = length(p);
    \\    float bass = clamp(uAudioBands.y * uStrength, 0.0, 1.0);
    \\    float kick = clamp(uShockStrength * uStrength, 0.0, 1.0);
    \\    float beat = clamp((0.45 * uAudioState.x + 0.55 * uAudioVisualizer.x) * uStrength, 0.0, 1.0);
    \\    if (max(bass, max(kick, beat)) <= 0.0) return sampleInput(uv);
    \\    float age = clamp(uShockAge / 0.42, 0.0, 1.0);
    \\    float front = age * (length(aspect) * 0.5 + 0.18);
    \\    float wavefront = (1.0 - smoothstep(0.025, 0.19, abs(radius - front))) * (1.0 - smoothstep(0.70, 1.0, age));
    \\    float wave = (0.56 * bass + 0.22 * beat) * sin(radius * 28.0 - uTime * 5.8);
    \\    wave += kick * wavefront * cos((radius - front) * 23.0);
    \\    vec2 direction = p / max(radius, 0.055);
    \\    vec4 source = sampleInput(uv + direction * (0.043 * wave) / aspect);
    \\    vec3 accent = themeAccent(source.rgb);
    \\    vec3 crest = mix(vec3(1.0), accent, 0.55);
    \\    float crestAmount = smoothstep(0.0, 1.0, max(wave, 0.0));
    \\    vec3 color = mix(source.rgb, crest, 0.20 * crestAmount);
    \\    color += rotateHue(accent, 0.16 * beat) * (0.04 * kick * wavefront);
    \\    return gradeWithCoverage(source, color);
    \\}
    \\
    \\vec4 applyKaleidoPulse(vec2 uv) {
    \\    float impact = uAudioVisualizer.x;
    \\    float energy = uAudioVisualizer.y;
    \\    float blend = clamp((impact * 0.65 + energy * 0.45) * uStrength, 0.0, 0.65);
    \\    vec4 source = sampleInput(uv);
    \\    if (blend <= 0.0) return source;
    \\    vec2 aspect = uResolution / max(min(uResolution.x, uResolution.y), 1.0);
    \\    vec2 p = (uv - 0.5) * aspect;
    \\    float radius = length(p);
    \\    float angle = p.x != 0.0 ? atan(p.y, p.x) : (p.y < 0.0 ? -1.5707963 : 1.5707963);
    \\    const float sector = 1.04719755;
    \\    float axis = 0.21 + 0.16 * sin(uTime * 1.3);
    \\    float fold = abs(mod(angle - axis + sector, 2.0 * sector) - sector) + axis;
    \\    vec4 reflected = sampleInput(vec2(cos(fold), sin(fold)) * radius / aspect + 0.5);
    \\    source = mix(source, reflected, blend);
    \\    float luma = dot(source.rgb, vec3(0.2126, 0.7152, 0.0722));
    \\    vec3 color = mix(vec3(luma), source.rgb, 1.0 + 0.28 * blend);
    \\    vec3 accent = rotateHue(themeAccent(color), 0.12 * blend * sin(fold * 3.0));
    \\    return gradeWithCoverage(source, color + accent * (0.09 * luma * blend));
    \\}
    \\
    \\vec4 applyFilmGrain(vec2 uv) {
    \\    vec4 source = sampleInput(uv);
    \\    float breath = clamp((0.72 * uAudioVisualizer.y + 0.55 * uAudioBands.w) * uStrength, 0.0, 1.0);
    \\    if (breath <= 0.0) return source;
    \\    // A single zero-mean scalar adds luminance texture, never RGB speckle.
    \\    uvec2 pixel = uvec2(gl_FragCoord.xy);
    \\    uint hash = pixel.x * 1597334677u ^ pixel.y * 3812015801u ^ uint(mod(floor(uTime * 24.0), 65536.0)) * 2798796415u;
    \\    hash = (hash ^ (hash >> 16u)) * 2246822519u;
    \\    hash = (hash ^ (hash >> 13u)) * 3266489917u;
    \\    float noise = float((hash ^ (hash >> 16u)) & 65535u) / 65535.0 - 0.5;
    \\    float luma = dot(source.rgb, vec3(0.2126, 0.7152, 0.0722));
    \\    float midtone = 4.0 * luma * (1.0 - luma);
    \\    float tone = midtone * (noise * 0.22 + 0.022 + (luma - 0.5) * 0.10);
    \\    vec2 aspect = uResolution / max(min(uResolution.x, uResolution.y), 1.0);
    \\    float edge = smoothstep(0.24, 0.70, length((uv - 0.5) * aspect));
    \\    vec3 accent = rotateHue(themeAccent(source.rgb), 0.16 * sin(uTime * 2.0));
    \\    return gradeWithCoverage(source, source.rgb + breath * (vec3(tone) + accent * (0.045 * edge)));
    \\}
    \\
    \\vec4 applyRadialBlur(vec2 uv) {
    \\    float hit = clamp((0.78 * uAudioVisualizer.x + 0.48 * uAudioState.x) * uStrength, 0.0, 1.0);
    \\    if (hit <= 0.0) return sampleInput(uv);
    \\    vec2 aspect = uResolution / max(min(uResolution.x, uResolution.y), 1.0);
    \\    vec2 p = (uv - 0.5) * aspect;
    \\    float radius = length(p);
    \\    float burst = smoothstep(0.0, 0.85, hit);
    \\    // Read inward so features trail outward; measure the span in pixels.
    \\    vec2 span = p / max(radius, 0.20) / aspect * (0.15 * burst);
    \\    vec4 source = vec4(0.0);
    \\    for (int tap = 0; tap < 8; tap++) {
    \\        source += sampleInput(uv - span * (float(tap) / 7.0)) * (float(8 - tap) / 36.0);
    \\    }
    \\    float glow = 0.11 * hit * (1.0 - smoothstep(0.06, 0.75, radius));
    \\    return gradeWithCoverage(source, source.rgb + themeAccent(source.rgb) * glow);
    \\}
    \\
    \\vec4 applyVignettePulse(vec2 uv) {
    \\    float pulse = clamp((0.68 * uAudioVisualizer.x + 0.52 * uAudioState.x + 0.30 * uAudioVisualizer.y) * uStrength, 0.0, 1.0);
    \\    if (pulse <= 0.0) return sampleInput(uv);
    \\    vec4 source = sampleInput(uv);
    \\    vec2 aspect = uResolution / max(min(uResolution.x, uResolution.y), 1.0);
    \\    float radius = length((uv - 0.5) * aspect);
    \\    float inner = mix(0.42, 0.24, pulse);
    \\    float outer = mix(0.88, 0.68, pulse);
    \\    float edgeMask = smoothstep(inner, outer, radius);
    \\    float darken = 1.0 - edgeMask * (0.48 * pulse);
    \\    float rimBand = smoothstep(inner - 0.10, inner + 0.06, radius) * (1.0 - smoothstep(inner + 0.06, outer + 0.08, radius));
    \\    float centerLift = (1.0 - smoothstep(0.0, 0.55, radius)) * (0.14 * pulse);
    \\    vec3 accent = themeAccent(source.rgb);
    \\    vec3 color = source.rgb * darken + accent * (centerLift + 0.12 * pulse * rimBand);
    \\    return gradeWithCoverage(source, color);
    \\}
    \\
    \\vec4 applyScanlineSync(vec2 uv) {
    \\    float drive = clamp((0.55 * uAudioVisualizer.y + 0.45 * uAudioState.x + 0.35 * uAudioBands.w) * uStrength, 0.0, 1.0);
    \\    if (drive <= 0.0) return sampleInput(uv);
    \\    vec4 source = sampleInput(uv);
    \\    float period = clamp(min(uResolution.x, uResolution.y) / 320.0, 1.5, 4.0) * 2.0;
    \\    float scan = 0.5 + 0.5 * cos(gl_FragCoord.y * (6.2831853 / period));
    \\    float sweep = 0.5 + 0.5 * sin(uv.y * 12.56637 - uTime * 3.5);
    \\    float shimmer = mix(0.65, 1.0, sweep);
    \\    float depth = (0.14 + 0.22 * drive) * drive;
    \\    float modulation = 1.0 - depth * (1.0 - scan);
    \\    vec3 accent = themeAccent(source.rgb);
    \\    float luma = dot(source.rgb, vec3(0.2126, 0.7152, 0.0722));
    \\    float beatBoost = clamp(uAudioState.x * uStrength, 0.0, 1.0);
    \\    float glow = scan * shimmer * (0.045 + 0.095 * beatBoost) * drive * (0.35 + 0.65 * luma);
    \\    vec3 color = source.rgb * modulation + accent * glow;
    \\    return gradeWithCoverage(source, color);
    \\}
    \\
    \\vec4 applyChromaSplit(vec2 uv) {
    \\    const vec3 lumaWeights = vec3(0.2126, 0.7152, 0.0722);
    \\    float kick = clamp((0.75 * uAudioVisualizer.x + 0.55 * uAudioState.x) * uStrength, 0.0, 1.0);
    \\    if (kick <= 0.0) return sampleInput(uv);
    \\    vec2 aspect = uResolution / max(min(uResolution.x, uResolution.y), 1.0);
    \\    vec2 p = (uv - 0.5) * aspect;
    \\    float radius = length(p);
    \\    vec2 radialDir = radius > 1e-4 ? (p / radius) : vec2(1.0, 0.0);
    \\    vec2 disp = (radialDir * (0.35 + 0.95 * radius) + vec2(0.45, 0.0)) / aspect;
    \\    float mag = (0.008 + 0.010 * clamp(uAudioBands.w, 0.0, 1.0)) * kick;
    \\    vec2 offset = disp * mag;
    \\    vec4 tapOut = sampleInput(uv + offset);
    \\    vec4 tapMid = sampleInput(uv);
    \\    vec4 tapIn = sampleInput(uv - offset);
    \\    // Stay strictly within the scene's own palette even across high-contrast
    \\    // edges: split along the theme's warm/cool hue axis instead of pairing
    \\    // mismatched luminances across raw R/G/B channels.
    \\    vec4 base = mix(tapMid, 0.5 * (tapOut + tapIn), 0.28 * kick);
    \\    float lumaMid = dot(tapMid.rgb, lumaWeights);
    \\    float edgeOut = max(dot(tapOut.rgb, lumaWeights) - lumaMid, 0.0);
    \\    float edgeIn = max(dot(tapIn.rgb, lumaWeights) - lumaMid, 0.0);
    \\    vec3 accent = themeAccent(base.rgb);
    \\    float spread = 0.22 * kick;
    \\    vec3 warmFringe = rotateHue(accent, -spread);
    \\    vec3 coolFringe = rotateHue(accent, spread);
    \\    float edge = smoothstep(0.10, 0.75, radius);
    \\    float luma = dot(base.rgb, lumaWeights);
    \\    vec3 color = mix(vec3(luma), base.rgb, 1.0 + 0.16 * kick);
    \\    color += (warmFringe * edgeOut + coolFringe * edgeIn) * (0.48 * kick);
    \\    color += accent * (0.065 * kick * (0.45 + 0.55 * edge));
    \\    return gradeWithCoverage(base, color);
    \\}
    \\
    \\vec4 applyZoomTwist(vec2 uv) {
    \\    float sway = clamp((0.68 * uAudioVisualizer.x + 0.50 * uAudioState.x + 0.25 * uAudioVisualizer.y) * uStrength, 0.0, 1.0);
    \\    if (sway <= 0.0) return sampleInput(uv);
    \\    vec2 aspect = uResolution / max(min(uResolution.x, uResolution.y), 1.0);
    \\    vec2 p = (uv - 0.5) * aspect;
    \\    float radius = length(p);
    \\    vec2 edgeDist = min(uv, 1.0 - uv);
    \\    float edgeEase = smoothstep(0.0, 0.14, min(edgeDist.x, edgeDist.y));
    \\    float zoom = 1.0 - (0.065 * sway * (0.4 + 0.6 * edgeEase));
    \\    float theta = sin(uTime * 1.85 + 0.55) * (0.055 * sway * edgeEase);
    \\    float cs = cos(theta);
    \\    float sn = sin(theta);
    \\    vec2 rotated = vec2(p.x * cs - p.y * sn, p.x * sn + p.y * cs) * zoom;
    \\    vec2 sampleUv = clamp(rotated / aspect + 0.5, vec2(0.0), vec2(1.0));
    \\    vec4 source = sampleInput(sampleUv);
    \\    vec3 accent = themeAccent(source.rgb);
    \\    float luma = dot(source.rgb, vec3(0.2126, 0.7152, 0.0722));
    \\    vec3 color = mix(vec3(luma), source.rgb, 1.0 + 0.14 * sway);
    \\    color = ((color - 0.5) * (1.0 + 0.16 * sway)) + 0.5;
    \\    color += accent * (0.055 * sway * (1.0 - smoothstep(0.10, 0.85, radius)));
    \\    return gradeWithCoverage(source, color);
    \\}
    \\
    \\vec4 applyVelvetPulse(vec2 uv) {
    \\    const vec3 lumaWeights = vec3(0.2126, 0.7152, 0.0722);
    \\    float subBass = clamp(uAudioBands.y, 0.0, 1.0);
    \\    float beat = clamp(uAudioState.x, 0.0, 1.0);
    \\    float impact = clamp(uAudioVisualizer.x, 0.0, 1.0);
    \\    float energy = clamp(uAudioVisualizer.y, 0.0, 1.0);
    \\    float breath = clamp((0.62 * subBass + 0.42 * impact + 0.28 * beat + 0.34 * energy) * uStrength, 0.0, 1.0);
    \\    if (breath <= 0.0) return sampleInput(uv);
    \\    vec4 source = sampleInput(uv);
    \\    vec2 aspect = uResolution / max(min(uResolution.x, uResolution.y), 1.0);
    \\    float radius = length((uv - 0.5) * aspect);
    \\    float vigStart = mix(0.46, 0.26, breath);
    \\    float vigEnd = mix(0.95, 0.74, breath);
    \\    float vigMask = smoothstep(vigStart, vigEnd, radius);
    \\    float velvetShade = 1.0 - vigMask * (0.44 * breath);
    \\    vec2 span = (0.008 + 0.010 * breath) / aspect;
    \\    float luma = dot(source.rgb, lumaWeights);
    \\    float bloomLuma = 0.28 * luma + 0.18 * (
    \\        dot(sampleInput(uv + vec2(span.x, 0.0)).rgb, lumaWeights) +
    \\        dot(sampleInput(uv - vec2(span.x, 0.0)).rgb, lumaWeights) +
    \\        dot(sampleInput(uv + vec2(0.0, span.y)).rgb, lumaWeights) +
    \\        dot(sampleInput(uv - vec2(0.0, span.y)).rgb, lumaWeights)
    \\    );
    \\    float peak = max(source.r, max(source.g, source.b));
    \\    float headroom = (1.0 - smoothstep(0.55, 0.98, peak)) * (0.35 + 0.65 * smoothstep(0.05, 0.55, bloomLuma));
    \\    float coreWarmth = 1.0 - 0.45 * vigMask;
    \\    vec3 accent = themeAccent(source.rgb);
    \\    vec3 velvetTint = mix(accent, rotateHue(accent, 0.10 * breath), 0.35);
    \\    vec3 shaded = source.rgb * velvetShade;
    \\    float shadedLuma = dot(shaded, lumaWeights);
    \\    shaded = mix(vec3(shadedLuma), shaded, 1.0 + 0.12 * breath);
    \\    vec3 bloom = velvetTint * (bloomLuma * headroom * coreWarmth * (0.28 * breath));
    \\    return gradeWithCoverage(source, shaded + bloom);
    \\}
    \\
    \\vec4 applyHorizonSway(vec2 uv) {
    \\    const vec3 lumaWeights = vec3(0.2126, 0.7152, 0.0722);
    \\    float mid = clamp(uAudioBands.z, 0.0, 1.0);
    \\    float beat = clamp(uAudioState.x, 0.0, 1.0);
    \\    float impact = clamp(uAudioVisualizer.x, 0.0, 1.0);
    \\    float drive = clamp(uAudioVisualizer.z, 0.0, 1.0);
    \\    float energy = clamp(uAudioVisualizer.y, 0.0, 1.0);
    \\    float sway = clamp((0.50 * mid + 0.48 * impact + 0.36 * beat + 0.30 * drive + 0.22 * energy) * uStrength, 0.0, 1.0);
    \\    if (sway <= 0.0) return sampleInput(uv);
    \\    vec2 aspect = uResolution / max(min(uResolution.x, uResolution.y), 1.0);
    \\    vec2 centered = uv - 0.5;
    \\    vec2 edgeDist = min(uv, 1.0 - uv);
    \\    float edgeEase = smoothstep(0.0, 0.12, min(edgeDist.x, edgeDist.y));
    \\    float horizonFactor = 0.45 + 0.55 * cos(centered.y * 3.14159265);
    \\    float swayPhase = sin(uTime * 1.45 + centered.y * 2.4);
    \\    float driftX = swayPhase * (0.016 * sway * horizonFactor * edgeEase);
    \\    float driftY = cos(uTime * 0.95) * (0.005 * sway * (0.4 + 0.6 * abs(centered.y * 2.0)) * edgeEase);
    \\    vec2 driftedUv = clamp(uv + vec2(driftX, driftY) / aspect, vec2(0.0), vec2(1.0));
    \\    float refractMag = (0.006 + 0.008 * sway) * (0.55 + 0.45 * abs(centered.y * 2.0));
    \\    vec2 refractStep = vec2(refractMag, 0.0) / aspect;
    \\    vec4 centerTap = sampleInput(driftedUv);
    \\    vec4 leftTap = sampleInput(driftedUv - refractStep);
    \\    vec4 rightTap = sampleInput(driftedUv + refractStep);
    \\    float lumaCenter = dot(centerTap.rgb, lumaWeights);
    \\    float edgeLeft = max(dot(leftTap.rgb, lumaWeights) - lumaCenter, 0.0);
    \\    float edgeRight = max(dot(rightTap.rgb, lumaWeights) - lumaCenter, 0.0);
    \\    float horizonHalo = smoothstep(0.18, 0.82, abs(centered.y * 2.0));
    \\    vec3 accent = themeAccent(centerTap.rgb);
    \\    float spread = 0.14 * sway;
    \\    vec3 refrLeft = rotateHue(accent, -spread);
    \\    vec3 refrRight = rotateHue(accent, spread);
    \\    vec4 blended = mix(centerTap, 0.5 * (leftTap + rightTap), 0.22 * sway);
    \\    float luma = dot(blended.rgb, lumaWeights);
    \\    vec3 color = mix(vec3(luma), blended.rgb, 1.0 + 0.10 * sway);
    \\    color += (refrLeft * edgeLeft + refrRight * edgeRight) * (0.42 * sway);
    \\    color += accent * (0.055 * sway * (0.35 + 0.65 * horizonHalo));
    \\    return gradeWithCoverage(blended, color);
    \\}
    \\
    \\void main() {
    \\    // Share the frame taps before dispatch. Otherwise Mesa inlines and
    \\    // compiles the same texture-sampling loop separately for every recipe.
    \\    if (uEffect >= 0 && uEffect <= 15 && uEffect != 1 && (uEffect != 4 || uShockStrength > 0.0)
    \\        && (uEffect < 5 || uStrength > 0.0)) {
    \\        framePalette = sampleThemePalette();
    \\    }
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
    \\    } else if (uEffect == 5) {
    \\        result = applyPrismBloom(vUv);
    \\    } else if (uEffect == 6) {
    \\        result = applyBassRipple(vUv);
    \\    } else if (uEffect == 7) {
    \\        result = applyKaleidoPulse(vUv);
    \\    } else if (uEffect == 8) {
    \\        result = applyFilmGrain(vUv);
    \\    } else if (uEffect == 9) {
    \\        result = applyRadialBlur(vUv);
    \\    } else if (uEffect == 10) {
    \\        result = applyVignettePulse(vUv);
    \\    } else if (uEffect == 11) {
    \\        result = applyScanlineSync(vUv);
    \\    } else if (uEffect == 12) {
    \\        result = applyChromaSplit(vUv);
    \\    } else if (uEffect == 13) {
    \\        result = applyZoomTwist(vUv);
    \\    } else if (uEffect == 14) {
    \\        result = applyVelvetPulse(vUv);
    \\    } else if (uEffect == 15) {
    \\        result = applyHorizonSway(vUv);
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
    shock_age_uniform: ?u32,
    shock_strength_uniform: ?u32,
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
            .shock_age_uniform = program.uniformLocation("uShockAge"),
            .shock_strength_uniform = program.uniformLocation("uShockStrength"),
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

const Shock = struct {
    onset_ns: ?u64 = null,
    peak: f32 = 0,
    armed: bool = true,

    const Pulse = struct { age: f32 = 0, strength: f32 = 0 };

    fn update(self: *Shock, now_ns: u64, s: AudioSnapshot, strength: f32) Pulse {
        if (s.active <= 0 or strength <= 0) {
            // Kill the tail immediately but keep the refractory deadline
            // across a single silent block between two peaks.
            self.armed = true;
            self.peak = 0;
            return .{};
        }
        const transient = @max(s.beat, s.impact);
        if (transient < 0.36) self.armed = true;
        if (self.armed and transient >= 0.45) {
            self.armed = false;
            if (self.onset_ns == null or now_ns - self.onset_ns.? >= 140 * std.time.ns_per_ms) {
                self.onset_ns = now_ns;
                self.peak = transient;
            }
        }
        if (self.peak == 0) return .{};
        const age = now_ns - self.onset_ns.?;
        if (age >= 420 * std.time.ns_per_ms) return .{};
        return .{ .age = @as(f32, @floatFromInt(age)) / std.time.ns_per_s, .strength = self.peak * strength };
    }
};

test "shock launches on an onset, rejects rapid retriggers and sustained highs, and stops in silence" {
    var shock: Shock = .{};
    const kick = AudioSnapshot{ .active = 1, .beat = 0.8 };
    const quiet = AudioSnapshot{ .active = 1, .impact = 0.2 };
    const ms = std.time.ns_per_ms;
    try std.testing.expectEqual(Shock.Pulse{}, shock.update(0, quiet, 1));
    try std.testing.expectEqual(Shock.Pulse{ .strength = 0.4 }, shock.update(ms, kick, 0.5));
    _ = shock.update(50 * ms, quiet, 1);
    try std.testing.expectApproxEqAbs(@as(f32, 0.10), shock.update(101 * ms, kick, 1).age, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), shock.update(201 * ms, kick, 1).age, 0.0001);
    try std.testing.expectEqual(Shock.Pulse{}, shock.update(421 * ms, kick, 1));
    _ = shock.update(440 * ms, quiet, 1);
    try std.testing.expectEqual(Shock.Pulse{ .strength = 1 }, shock.update(480 * ms, .{ .active = 1, .impact = 1 }, 1));
    try std.testing.expectEqual(Shock.Pulse{}, shock.update(490 * ms, .{}, 1));
    try std.testing.expectEqual(Shock.Pulse{}, shock.update(500 * ms, quiet, 1));
    try std.testing.expectEqual(Shock.Pulse{}, shock.update(505 * ms, kick, 1));
    try std.testing.expectEqual(Shock.Pulse{}, shock.update(510 * ms, kick, 0));
    try std.testing.expectEqual(Shock.Pulse{ .strength = 0.8 }, shock.update(620 * ms, kick, 1));
}

test "equal pixel offsets have equal radial distance in portrait and ultrawide" {
    for ([_]f32{ 1440, 3440 }, [_]f32{ 3440, 1440 }) |w, h| {
        const short = @min(w, h);
        const x = (360 / w) * (w / short);
        const y = (360 / h) * (h / short);
        try std.testing.expectApproxEqAbs(x, y, 0.000001);
        try std.testing.expectApproxEqAbs(@as(f32, 360), x / (h / short) * h, 0.001);
    }
}

pub const PostProcessPass = struct {
    resolution: shader.Resolution,
    effect: ?PostProcessEffect = null,
    custom_program: ?PostProcessProgram = null,
    strength: f32 = 1.0,
    started: bool = false,
    first_rendered: std.time.Instant = undefined,
    shock: Shock = .{},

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

    pub fn render(self: *PostProcessPass, shared_program: ?*PostProcessProgram, input_texture: gl.Texture, snapshot: AudioSnapshot, opacity: f32, offline_ns: ?u64) !void {
        const elapsed_ns = offline_ns orelse blk: {
            if (!self.started) {
                self.first_rendered = try std.time.Instant.now();
                self.started = true;
            }
            break :blk (try std.time.Instant.now()).since(self.first_rendered);
        };
        const total_time: f32 = @floatFromInt(elapsed_ns);

        const raw = AudioUniformPayload.fromSnapshot(snapshot);
        var audio_uniforms = raw.withEffectStrength(self.strength);
        if (self.effect) |effect| switch (effect) {
            // These recipes apply uStrength to raw drivers in GLSL, once.
            .prism_bloom, .bass_ripple, .kaleido_pulse, .film_grain, .radial_blur, .vignette_pulse, .scanline_sync, .chroma_split, .zoom_twist, .velvet_pulse, .horizon_sway => audio_uniforms = raw,
            else => {
                audio_uniforms.bands[1] *= self.strength;
                audio_uniforms.state[0] *= self.strength;
                audio_uniforms.visualizer[2] *= self.strength;
            },
        };
        const program = if (self.custom_program) |*custom_program| custom_program else shared_program orelse return error.InvalidPipelineValue;

        program.program.use();
        gl.uniform1i(program.input_texture_uniform, 0);
        gl.uniform2f(program.resolution_uniform, @floatFromInt(self.resolution.width), @floatFromInt(self.resolution.height));
        setUniform4f(program.audio_bands_uniform, audio_uniforms.bands);
        setUniform4f(program.audio_state_uniform, audio_uniforms.state);
        setUniform4f(program.audio_visualizer_uniform, audio_uniforms.visualizer);
        gl.uniform1f(program.time_uniform, total_time / std.time.ns_per_s);
        if (self.effect == .shock_ring or self.effect == .bass_ripple) {
            // Bass ripple needs the raw onset peak; its shader applies uStrength.
            const onset_strength = if (self.effect == .bass_ripple and self.strength > 0) 1.0 else self.strength;
            const pulse = self.shock.update(elapsed_ns, snapshot, onset_strength);
            gl.uniform1f(program.shock_age_uniform, pulse.age);
            gl.uniform1f(program.shock_strength_uniform, pulse.strength);
        }
        gl.uniform1f(program.strength_uniform, self.strength);
        if (self.effect != null) gl.uniform1f(program.output_opacity_uniform, opacity);
        gl.uniform1i(program.effect_uniform, if (self.effect) |effect| effect.shaderValue() else -1);

        gl.activeTexture(.texture_0);
        bindTexture2D(input_texture);
        defer glb.bindTexture(glb.TEXTURE_2D, 0);
        gl.drawElements(.triangles, 6, .unsigned_byte, 0);
    }
};

const TestVec3 = struct {
    r: f32,
    g: f32,
    b: f32,

    fn chroma(self: TestVec3) f32 {
        return @max(self.r, @max(self.g, self.b)) - @min(self.r, @min(self.g, self.b));
    }

    fn luma(self: TestVec3) f32 {
        return self.r * 0.2126 + self.g * 0.7152 + self.b * 0.0722;
    }

    fn mix(a: TestVec3, b: TestVec3, t: f32) TestVec3 {
        return .{
            .r = a.r + (b.r - a.r) * t,
            .g = a.g + (b.g - a.g) * t,
            .b = a.b + (b.b - a.b) * t,
        };
    }

    fn scale(self: TestVec3, s: f32) TestVec3 {
        return .{ .r = self.r * s, .g = self.g * s, .b = self.b * s };
    }

    fn add(a: TestVec3, b: TestVec3) TestVec3 {
        return .{ .r = a.r + b.r, .g = a.g + b.g, .b = a.b + b.b };
    }

    fn clampNonNeg(self: TestVec3) TestVec3 {
        return .{ .r = @max(self.r, 0), .g = @max(self.g, 0), .b = @max(self.b, 0) };
    }
};

fn smoothstep(edge0: f32, edge1: f32, x: f32) f32 {
    const t = std.math.clamp((x - edge0) / (edge1 - edge0), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

fn evalThemeAccent(frame_palette: TestVec3, max_chroma: f32, local_color: TestVec3) TestVec3 {
    const local_chroma = local_color.chroma();
    const blended = TestVec3.mix(frame_palette, local_color, 0.35);
    const peak = @max(blended.r, @max(blended.g, blended.b));
    const dir: TestVec3 = if (peak > 1e-4)
        .{ .r = blended.r / peak, .g = blended.g / peak, .b = blended.b / peak }
    else
        .{ .r = 1, .g = 1, .b = 1 };
    const tint = smoothstep(0.02, 0.22, @max(max_chroma, local_chroma));
    const white = TestVec3{ .r = 1, .g = 1, .b = 1 };
    return TestVec3.mix(white, TestVec3.mix(white, dir, 0.78), tint);
}

fn evalSplitThemeChannels(red: TestVec3, green: TestVec3, blue: TestVec3) TestVec3 {
    const chroma = @max(red.chroma(), @max(green.chroma(), blue.chroma()));
    const split = smoothstep(0.004, 0.028, chroma);
    const avg = TestVec3{
        .r = (red.r + green.r + blue.r) / 3.0,
        .g = (red.g + green.g + blue.g) / 3.0,
        .b = (red.b + green.b + blue.b) / 3.0,
    };
    return TestVec3.mix(avg, .{ .r = red.r, .g = green.g, .b = blue.b }, split);
}

fn evalRotateHue(c: TestVec3, angle: f32) TestVec3 {
    const k: f32 = 0.57735027;
    const cs = @cos(angle);
    const sn = @sin(angle);
    const dot_kc = k * (c.r + c.g + c.b);
    const cross_r = k * (c.b - c.g);
    const cross_g = k * (c.r - c.b);
    const cross_b = k * (c.g - c.r);
    return (TestVec3{
        .r = c.r * cs + cross_r * sn + k * dot_kc * (1.0 - cs),
        .g = c.g * cs + cross_g * sn + k * dot_kc * (1.0 - cs),
        .b = c.b * cs + cross_b * sn + k * dot_kc * (1.0 - cs),
    }).clampNonNeg();
}

fn evalChromaSplitTaps(frame_palette: TestVec3, max_chroma: f32, tap_out: TestVec3, tap_mid: TestVec3, tap_in: TestVec3, radius: f32, strength: f32, s: AudioSnapshot) TestVec3 {
    const kick = std.math.clamp((0.75 * s.impact + 0.55 * s.beat) * strength, 0.0, 1.0);
    if (kick <= 0.0) return tap_mid;
    const avg_outer = TestVec3{
        .r = 0.5 * (tap_out.r + tap_in.r),
        .g = 0.5 * (tap_out.g + tap_in.g),
        .b = 0.5 * (tap_out.b + tap_in.b),
    };
    const base = TestVec3.mix(tap_mid, avg_outer, 0.28 * kick);
    const luma_mid = tap_mid.luma();
    const edge_out = @max(tap_out.luma() - luma_mid, 0.0);
    const edge_in = @max(tap_in.luma() - luma_mid, 0.0);
    const accent = evalThemeAccent(frame_palette, max_chroma, base);
    const spread = 0.22 * kick;
    const warm_fringe = evalRotateHue(accent, -spread);
    const cool_fringe = evalRotateHue(accent, spread);
    const edge = smoothstep(0.10, 0.75, radius);
    const l = base.luma();
    const luma_vec = TestVec3{ .r = l, .g = l, .b = l };
    const sat = TestVec3.mix(luma_vec, base, 1.0 + 0.16 * kick);
    const fringe = warm_fringe.scale(edge_out).add(cool_fringe.scale(edge_in)).scale(0.48 * kick);
    return sat.add(fringe).add(accent.scale(0.065 * kick * (0.45 + 0.55 * edge))).clampNonNeg();
}

fn evalHorizonSwayTaps(frame_palette: TestVec3, max_chroma: f32, left_tap: TestVec3, center_tap: TestVec3, right_tap: TestVec3, horizon_abs: f32, strength: f32, s: AudioSnapshot) TestVec3 {
    const sway = std.math.clamp((0.50 * s.mid + 0.48 * s.impact + 0.36 * s.beat + 0.30 * s.drive + 0.22 * s.energy) * strength, 0.0, 1.0);
    if (sway <= 0.0) return center_tap;
    const avg_side = TestVec3{
        .r = 0.5 * (left_tap.r + right_tap.r),
        .g = 0.5 * (left_tap.g + right_tap.g),
        .b = 0.5 * (left_tap.b + right_tap.b),
    };
    const luma_center = center_tap.luma();
    const edge_left = @max(left_tap.luma() - luma_center, 0.0);
    const edge_right = @max(right_tap.luma() - luma_center, 0.0);
    const horizon_halo = smoothstep(0.18, 0.82, horizon_abs);
    const accent = evalThemeAccent(frame_palette, max_chroma, center_tap);
    const spread = 0.14 * sway;
    const refr_left = evalRotateHue(accent, -spread);
    const refr_right = evalRotateHue(accent, spread);
    const blended = TestVec3.mix(center_tap, avg_side, 0.22 * sway);
    const l = blended.luma();
    const luma_vec = TestVec3{ .r = l, .g = l, .b = l };
    const sat = TestVec3.mix(luma_vec, blended, 1.0 + 0.10 * sway);
    const fringe = refr_left.scale(edge_left).add(refr_right.scale(edge_right)).scale(0.42 * sway);
    return sat.add(fringe).add(accent.scale(0.055 * sway * (0.35 + 0.65 * horizon_halo))).clampNonNeg();
}

fn evalNewRecipe(effect: PostProcessEffect, base: TestVec3, radius: f32, scan: f32, strength: f32, s: AudioSnapshot) TestVec3 {
    const accent = evalThemeAccent(base, base.chroma(), base);
    return switch (effect) {
        .vignette_pulse => {
            const pulse = std.math.clamp((0.68 * s.impact + 0.52 * s.beat + 0.30 * s.energy) * strength, 0.0, 1.0);
            if (pulse <= 0.0) return base;
            const inner = 0.42 + (0.24 - 0.42) * pulse;
            const outer = 0.88 + (0.68 - 0.88) * pulse;
            const edge_mask = smoothstep(inner, outer, radius);
            const darken = 1.0 - edge_mask * (0.48 * pulse);
            const rim_band = smoothstep(inner - 0.10, inner + 0.06, radius) * (1.0 - smoothstep(inner + 0.06, outer + 0.08, radius));
            const center_lift = (1.0 - smoothstep(0.0, 0.55, radius)) * (0.14 * pulse);
            return base.scale(darken).add(accent.scale(center_lift + 0.12 * pulse * rim_band)).clampNonNeg();
        },
        .scanline_sync => {
            const drive = std.math.clamp((0.55 * s.energy + 0.45 * s.beat + 0.35 * s.treble) * strength, 0.0, 1.0);
            if (drive <= 0.0) return base;
            const depth = (0.14 + 0.22 * drive) * drive;
            const modulation = 1.0 - depth * (1.0 - scan);
            const beat_boost = std.math.clamp(s.beat * strength, 0.0, 1.0);
            const glow = scan * (0.045 + 0.095 * beat_boost) * drive * (0.35 + 0.65 * base.luma());
            return base.scale(modulation).add(accent.scale(glow)).clampNonNeg();
        },
        .chroma_split => evalChromaSplitTaps(base, base.chroma(), base, base, base, radius, strength, s),
        .zoom_twist => {
            const sway = std.math.clamp((0.68 * s.impact + 0.50 * s.beat + 0.25 * s.energy) * strength, 0.0, 1.0);
            if (sway <= 0.0) return base;
            const l = base.luma();
            const luma_vec = TestVec3{ .r = l, .g = l, .b = l };
            const sat = TestVec3.mix(luma_vec, base, 1.0 + 0.14 * sway);
            const contrast = TestVec3{
                .r = (sat.r - 0.5) * (1.0 + 0.16 * sway) + 0.5,
                .g = (sat.g - 0.5) * (1.0 + 0.16 * sway) + 0.5,
                .b = (sat.b - 0.5) * (1.0 + 0.16 * sway) + 0.5,
            };
            return contrast.add(accent.scale(0.055 * sway * (1.0 - smoothstep(0.10, 0.85, radius)))).clampNonNeg();
        },
        .velvet_pulse => {
            const breath = std.math.clamp((0.62 * s.bass + 0.42 * s.impact + 0.28 * s.beat + 0.34 * s.energy) * strength, 0.0, 1.0);
            if (breath <= 0.0) return base;
            const vig_start = 0.46 + (0.26 - 0.46) * breath;
            const vig_end = 0.95 + (0.74 - 0.95) * breath;
            const vig_mask = smoothstep(vig_start, vig_end, radius);
            const velvet_shade = 1.0 - vig_mask * (0.44 * breath);
            const bloom_luma = base.luma();
            const peak_ch = @max(base.r, @max(base.g, base.b));
            const headroom = (1.0 - smoothstep(0.55, 0.98, peak_ch)) * (0.35 + 0.65 * smoothstep(0.05, 0.55, bloom_luma));
            const core_warmth = 1.0 - 0.45 * vig_mask;
            const velvet_tint = TestVec3.mix(accent, evalRotateHue(accent, 0.10 * breath), 0.35);
            const shaded_raw = base.scale(velvet_shade);
            const sl = shaded_raw.luma();
            const shaded = TestVec3.mix(.{ .r = sl, .g = sl, .b = sl }, shaded_raw, 1.0 + 0.12 * breath);
            return shaded.add(velvet_tint.scale(bloom_luma * headroom * core_warmth * (0.28 * breath))).clampNonNeg();
        },
        .horizon_sway => evalHorizonSwayTaps(base, base.chroma(), base, base, base, radius, strength, s),
        else => unreachable,
    };
}

test "new beat recipes wire GLSL dispatch, preserve zero-strength and rest bypass, and satisfy theme harmony" {
    // Verify built-in GLSL source dispatches all 6 recent recipes (uEffect 10..15).
    for ([_][]const u8{
        "applyVignettePulse",
        "applyScanlineSync",
        "applyChromaSplit",
        "applyZoomTwist",
        "applyVelvetPulse",
        "applyHorizonSway",
        "uEffect == 10",
        "uEffect == 11",
        "uEffect == 12",
        "uEffect == 13",
        "uEffect == 14",
        "uEffect == 15",
        "uEffect <= 15",
    }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, POST_PROCESS_FRAGMENT_SOURCE, needle) != null);
    }

    const new_recipes = [_]PostProcessEffect{ .vignette_pulse, .scanline_sync, .chroma_split, .zoom_twist, .velvet_pulse, .horizon_sway };
    const gray = TestVec3{ .r = 0.35, .g = 0.35, .b = 0.35 };
    const everforest = TestVec3{ .r = 0.30, .g = 0.62, .b = 0.50 };
    const peak = AudioSnapshot{ .level = 0.9, .bass = 0.95, .mid = 0.6, .treble = 0.85, .beat = 1.0, .active = 1.0, .impact = 1.0, .energy = 0.9, .drive = 0.85, .brightness = 0.8 };
    const rest = AudioSnapshot{};

    for (new_recipes) |recipe| {
        for ([_]f32{ 0.0, 0.25, 0.5, 0.85 }) |radius| {
            for ([_]f32{ 0.0, 0.5, 1.0 }) |scan| {
                // Zero-strength bypass and rest-state zero shift.
                try std.testing.expectEqual(everforest, evalNewRecipe(recipe, everforest, radius, scan, 0.0, peak));
                try std.testing.expectEqual(everforest, evalNewRecipe(recipe, everforest, radius, scan, 1.0, rest));
                try std.testing.expectEqual(gray, evalNewRecipe(recipe, gray, radius, scan, 0.0, peak));
                try std.testing.expectEqual(gray, evalNewRecipe(recipe, gray, radius, scan, 1.0, rest));

                // Grayscale stays strictly achromatic (0 chroma).
                const gray_out = evalNewRecipe(recipe, gray, radius, scan, 1.0, peak);
                try std.testing.expectApproxEqAbs(@as(f32, 0.0), gray_out.chroma(), 1e-6);

                // Everforest sage stays strictly in-palette (no foreign orange/blue hues).
                const sage_out = evalNewRecipe(recipe, everforest, radius, scan, 1.0, peak);
                try std.testing.expect(sage_out.r <= sage_out.g);
                try std.testing.expect(sage_out.b <= sage_out.g);
            }
        }
    }

    // Velvet pulse preserves bright highlights without washing them out.
    const bright_white = TestVec3{ .r = 0.98, .g = 0.98, .b = 0.98 };
    const velvet_hi = evalNewRecipe(.velvet_pulse, bright_white, 0.0, 0.0, 1.0, peak);
    try std.testing.expectApproxEqAbs(@as(f32, 0.98), velvet_hi.r, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), velvet_hi.chroma(), 1e-6);

    // Clock-only mode (spectral bands zero, beat/impact/drive/energy active) drives both new recipes cleanly.
    const clock_only = AudioSnapshot{ .beat = 1.0, .active = 1.0, .impact = 1.0, .energy = 0.8, .drive = 1.0 };
    for ([_]PostProcessEffect{ .velvet_pulse, .horizon_sway }) |recipe| {
        const out_sage = evalNewRecipe(recipe, everforest, 0.6, 0.5, 1.0, clock_only);
        try std.testing.expect(!std.meta.eql(everforest, out_sage));
        try std.testing.expect(out_sage.r <= out_sage.g);
        const out_gray = evalNewRecipe(recipe, gray, 0.6, 0.5, 1.0, clock_only);
        try std.testing.expect(!std.meta.eql(gray, out_gray));
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), out_gray.chroma(), 1e-6);
    }

    // Textured grayscale taps through splitThemeChannels, chroma_split, and horizon_sway keep exact 0 chroma.
    const textured_gray = evalSplitThemeChannels(
        .{ .r = 0.20, .g = 0.20, .b = 0.20 },
        .{ .r = 0.55, .g = 0.55, .b = 0.55 },
        .{ .r = 0.85, .g = 0.85, .b = 0.85 },
    );
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), textured_gray.chroma(), 1e-6);

    const gray_edge = evalChromaSplitTaps(
        gray,
        0.0,
        .{ .r = 0.92, .g = 0.92, .b = 0.92 },
        .{ .r = 0.08, .g = 0.08, .b = 0.08 },
        .{ .r = 0.08, .g = 0.08, .b = 0.08 },
        0.6,
        1.0,
        peak,
    );
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), gray_edge.chroma(), 1e-6);

    const horizon_gray_edge = evalHorizonSwayTaps(
        gray,
        0.0,
        .{ .r = 0.92, .g = 0.92, .b = 0.92 },
        .{ .r = 0.08, .g = 0.08, .b = 0.08 },
        .{ .r = 0.15, .g = 0.15, .b = 0.15 },
        0.6,
        1.0,
        peak,
    );
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), horizon_gray_edge.chroma(), 1e-6);

    // High-contrast Everforest edges (bright sage adjacent to dark sage/teal) must
    // stay strictly in-palette (zero positive R - G drift) across all tap orderings.
    const bright_sage = TestVec3{ .r = 0.52, .g = 0.82, .b = 0.65 };
    const dark_sage = TestVec3{ .r = 0.06, .g = 0.14, .b = 0.14 };
    const deep_teal = TestVec3{ .r = 0.08, .g = 0.18, .b = 0.19 };
    const edge_cases = [_][3]TestVec3{
        .{ bright_sage, dark_sage, dark_sage },
        .{ dark_sage, dark_sage, bright_sage },
        .{ bright_sage, deep_teal, dark_sage },
        .{ dark_sage, bright_sage, deep_teal },
        .{ bright_sage, dark_sage, bright_sage },
    };
    for (edge_cases) |taps| {
        for ([_]f32{ 0.1, 0.5, 0.9 }) |radius| {
            const chroma_out = evalChromaSplitTaps(everforest, everforest.chroma(), taps[0], taps[1], taps[2], radius, 1.0, peak);
            try std.testing.expect(chroma_out.r - chroma_out.g <= 0.0);
            const horizon_out = evalHorizonSwayTaps(everforest, everforest.chroma(), taps[0], taps[1], taps[2], radius, 1.0, peak);
            try std.testing.expect(horizon_out.r - horizon_out.g <= 0.0);
        }
    }
}
