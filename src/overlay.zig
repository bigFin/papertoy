//! Standalone, opt-in audio HUD. One small quad in the paper's own EGL context.
const std = @import("std");
const audio = @import("audio.zig");
const gl = @import("zgl");
const Resolution = @import("shader.zig").Resolution;
const glb = gl.binding;

const Layout = struct {
    margin: f32,
    scale: f32,

    fn forOutput(resolution: Resolution) Layout {
        const short: f32 = @floatFromInt(@min(resolution.width, resolution.height));
        // Scale the whole instrument isotropically, but never the one-pixel rim.
        const scale = @min(std.math.clamp(short / 1080, 0.75, 2), short / 128);
        return .{ .margin = @round(12 * scale), .scale = scale };
    }
};

const Levels = struct {
    bands: [4]f32 = @splat(0),
    kick: f32 = 0,

    fn update(self: *Levels, snapshot: audio.Snapshot, dt: f32) void {
        const live = snapshot.active > 0;
        const attack = 1 - @exp(-dt / 0.045);
        const release = 1 - @exp(-dt / 0.135);
        for (&self.bands, [_]f32{ snapshot.bass, snapshot.mid, snapshot.treble, snapshot.energy }) |*band, value| {
            const target = if (live) std.math.clamp(value, 0, 1) else 0;
            band.* += (target - band.*) * if (target > band.*) attack else release;
        }
        // A short peak hold lights on onset even when the bars are still rising.
        const kick = if (live) std.math.clamp(@max(snapshot.beat, snapshot.impact * 0.65), 0, 1) else 0;
        self.kick = @max(kick, self.kick * @exp(-dt / 0.105));
    }
};

const VERTEX_SOURCE =
    \\#version 330 core
    \\layout(location = 0) in vec2 position;
    \\uniform vec2 uResolution;
    \\uniform vec2 uLayout; // margin, scale
    \\out vec2 local;
    \\void main() {
    \\    local = position * vec2(52.0, 20.0);
    \\    vec2 pixel = (local + vec2(52.0, 20.0)) * uLayout.y + uLayout.x;
    \\    gl_Position = vec4(pixel * 2.0 / uResolution - 1.0, 0.0, 1.0);
    \\}
;

const FRAGMENT_SOURCE =
    \\#version 330 core
    \\in vec2 local;
    \\out vec4 color;
    \\uniform vec2 uLayout;
    \\uniform vec4 uBands; // Bass, Mid, Treble, Energy
    \\uniform float uKick;
    \\uniform float uGain;
    \\float roundedBox(vec2 p, vec2 halfSize, float radius) {
    \\    vec2 q = abs(p) - halfSize + radius;
    \\    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
    \\}
    \\float coverage(float distance) {
    \\    return clamp(0.5 - distance * uLayout.y, 0.0, 1.0);
    \\}
    \\void ink(vec3 rgb, float alpha) {
    \\    color = vec4(rgb * alpha, alpha) + color * (1.0 - alpha);
    \\}
    \\void main() {
    \\    float edge = roundedBox(local, vec2(52.0, 20.0), 20.0);
    \\    float outer = coverage(edge);
    \\    float inner = coverage(edge + 1.0 / uLayout.y);
    \\    vec3 glass = mix(vec3(0.034, 0.042, 0.046), vec3(0.069, 0.081, 0.084), local.y / 40.0 + 0.5);
    \\    color = vec4(glass, 1.0) * (inner * 0.69)
    \\          + vec4(0.49, 0.54, 0.55, 1.0) * ((outer - inner) * 0.43);
    \\    for (int i = 0; i < 4; ++i) {
    \\        float x = local.x + 30.0 - float(i) * 11.0;
    \\        ink(vec3(0.63, 0.70, 0.70), 0.22 * coverage(roundedBox(vec2(x, local.y), vec2(2.5, 11.0), 2.5)));
    \\        float h = 22.0 * uBands[i];
    \\        vec2 fill = vec2(x, local.y + 11.0 - h * 0.5);
    \\        float alpha = coverage(roundedBox(fill, vec2(2.5, h * 0.5), min(2.5, h * 0.5)));
    \\        ink(vec3(0.79, 0.86, 0.83), 0.92 * alpha * min(h * uLayout.y, 1.0));
    \\    }
    \\    float roundDistance = length(local - vec2(29.0, 0.0));
    \\    ink(vec3(0.64, 0.84, 0.70), 0.22 * uKick * coverage(abs(roundDistance - 7.0) - 0.7));
    \\    ink(mix(vec3(0.52, 0.60, 0.58), vec3(0.77, 0.95, 0.80), uKick),
    \\        (0.36 + 0.60 * uKick) * coverage(roundDistance - 3.0 - 1.2 * uKick));
    \\    color.rgb *= uGain;
    \\}
;

pub const Hud = struct {
    program: gl.Program,
    resolution: ?u32,
    layout: ?u32,
    bands: ?u32,
    kick: ?u32,
    gain: ?u32,
    levels: Levels = .{},
    last_frame: ?std.time.Instant = null,

    pub fn init() !Hud {
        const vertex = try compile(.vertex, VERTEX_SOURCE);
        defer vertex.delete();
        const fragment = try compile(.fragment, FRAGMENT_SOURCE);
        defer fragment.delete();

        const program = gl.Program.create();
        errdefer program.delete();
        program.attach(vertex);
        program.attach(fragment);
        program.link();
        if (program.get(.link_status) != glb.TRUE) {
            var log: [4096]u8 = undefined;
            var used: i32 = 0;
            glb.getProgramInfoLog(@intFromEnum(program), log.len, &used, &log);
            std.log.err("audio HUD link: {s}", .{log[0..@intCast(used)]});
            return error.AudioHudLinkFailed;
        }
        return .{
            .program = program,
            .resolution = program.uniformLocation("uResolution"),
            .layout = program.uniformLocation("uLayout"),
            .bands = program.uniformLocation("uBands"),
            .kick = program.uniformLocation("uKick"),
            .gain = program.uniformLocation("uGain"),
        };
    }

    /// The paper's context, presentation framebuffer, and shared quad are current.
    /// The context owns the program and releases it when the paper is retired.
    pub fn render(self: *Hud, snapshot: audio.Snapshot, resolution: Resolution, gain: f32) void {
        const layout = Layout.forOutput(resolution);
        if (layout.scale <= 0) return;
        const now = std.time.Instant.now() catch null;
        const ns = if (now != null and self.last_frame != null)
            now.?.since(self.last_frame.?)
        else
            std.time.ns_per_s / 60;
        self.last_frame = now;
        self.levels.update(snapshot, @as(f32, @floatFromInt(ns)) / std.time.ns_per_s);

        const previous_program: glb.GLuint = @bitCast(gl.getInteger(.current_program));
        const blend_enabled = glb.isEnabled(glb.BLEND) == glb.TRUE;
        const src_rgb: glb.GLenum = @bitCast(gl.getInteger(.blend_src_rgb));
        const dst_rgb: glb.GLenum = @bitCast(gl.getInteger(.blend_dst_rgb));
        const src_alpha: glb.GLenum = @bitCast(gl.getInteger(.blend_src_alpha));
        const dst_alpha: glb.GLenum = @bitCast(gl.getInteger(.blend_dst_alpha));
        defer {
            glb.useProgram(previous_program);
            glb.blendFuncSeparate(src_rgb, dst_rgb, src_alpha, dst_alpha);
            if (blend_enabled) glb.enable(glb.BLEND) else glb.disable(glb.BLEND);
        }

        self.program.use();
        gl.uniform2f(self.resolution, @floatFromInt(resolution.width), @floatFromInt(resolution.height));
        gl.uniform2f(self.layout, layout.margin, layout.scale);
        const b = self.levels.bands;
        gl.uniform4f(self.bands, b[0], b[1], b[2], b[3]);
        gl.uniform1f(self.kick, self.levels.kick);
        gl.uniform1f(self.gain, gain);
        gl.blendFuncSeparate(.one, .one_minus_src_alpha, .one, .one_minus_src_alpha);
        glb.enable(glb.BLEND);
        gl.drawElements(.triangles, 6, .unsigned_byte, 0);
    }

    fn compile(stage: gl.ShaderType, source: []const u8) !gl.Shader {
        const handle = gl.Shader.create(stage);
        errdefer handle.delete();
        handle.source(1, &.{source});
        handle.compile();
        if (handle.get(.compile_status) != glb.TRUE) {
            var log: [4096]u8 = undefined;
            var used: i32 = 0;
            glb.getShaderInfoLog(@intFromEnum(handle), log.len, &used, &log);
            std.log.err("audio HUD {s} compile: {s}", .{ @tagName(stage), log[0..@intCast(used)] });
            return error.AudioHudCompileFailed;
        }
        return handle;
    }
};

test "HUD uses one short-side scale for landscape, ultrawide and portrait" {
    for ([_]Resolution{
        .{ .width = 1920, .height = 1080 }, .{ .width = 2520, .height = 1080 }, .{ .width = 1080, .height = 2520 },
    }) |size| try std.testing.expectEqual(Layout{ .margin = 12, .scale = 1 }, Layout.forOutput(size));
    try std.testing.expectEqual(Layout{ .margin = 24, .scale = 2 }, Layout.forOutput(.{ .width = 3840, .height = 2160 }));
    const tiny = Layout.forOutput(.{ .width = 60, .height = 180 });
    try std.testing.expect(tiny.margin + 104 * tiny.scale < 60);
}

test "HUD smooths four clamped bands and decays a kick after audio loss" {
    var levels: Levels = .{};
    const loud: audio.Snapshot = .{ .bass = 2, .mid = 0.7, .treble = -1, .energy = 0.4, .beat = 2, .active = 1 };
    levels.update(loud, 1.0 / 60.0);
    const first = levels;
    try std.testing.expect(1 > first.bands[0] and first.bands[0] > first.bands[1] and
        first.bands[1] > first.bands[3] and first.bands[3] > first.bands[2]);
    try std.testing.expectEqual(@as(f32, 0), first.bands[2]);
    try std.testing.expectEqual(@as(f32, 1), first.kick);
    levels.update(loud, 1.0 / 60.0);
    try std.testing.expect(levels.bands[0] > first.bands[0]);
    var stale = loud;
    stale.active = 0;
    levels.update(stale, 1);
    try std.testing.expect(levels.bands[0] < 0.001 and levels.kick < 0.001);
    levels.update(loud, 1.0 / 60.0);
    try std.testing.expect(levels.bands[0] >= first.bands[0] and levels.kick == 1);
}
