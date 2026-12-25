//! Standalone, opt-in audio HUD. One small quad in the paper's own EGL context.
const std = @import("std");
const audio = @import("audio.zig");
const beat_clock = @import("beat_clock.zig");
const gl = @import("zgl");
const Resolution = @import("shader.zig").Resolution;
const glb = gl.binding;

const base_width: f32 = 104;
const badge_extra_width: f32 = 84;
const badge_width_phase_end: f32 = 0.55;
const badge_text_phase_start: f32 = 0.55;
const bpm_digits_right_edge: f32 = 173; // 3rd BPM digit: origin 167 + 3*2 px

fn smoothstep(edge0: f32, edge1: f32, x: f32) f32 {
    const t = std.math.clamp((x - edge0) / (edge1 - edge0), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

fn badgeWidthFactor(fade: f32) f32 {
    return smoothstep(0.0, badge_width_phase_end, std.math.clamp(fade, 0.0, 1.0));
}

fn badgePillWidth(fade: f32) f32 {
    return base_width + badge_extra_width * badgeWidthFactor(fade);
}

fn badgeTextAlpha(fade: f32) f32 {
    return smoothstep(badge_text_phase_start, 1.0, std.math.clamp(fade, 0.0, 1.0));
}

const Layout = struct {
    margin: f32,
    scale: f32,

    fn forOutput(resolution: Resolution) Layout {
        return forOutputWidth(resolution, base_width);
    }

    fn forOutputWidth(resolution: Resolution, width: f32) Layout {
        const short: f32 = @floatFromInt(@min(resolution.width, resolution.height));
        const output_width: f32 = @floatFromInt(resolution.width);
        // Scale the whole instrument isotropically, but never the one-pixel rim.
        const fit = @min(short / 128, output_width / (width + 24));
        const scale = @min(std.math.clamp(short / 1080, 0.75, 2), fit);
        return .{ .margin = @round(12 * scale), .scale = scale };
    }
};

const Levels = struct {
    bands: [4]f32 = @splat(0),
    kick: f32 = 0,
    lock_alpha: f32 = 0,
    lock_bpm: f32 = 0,
    lock_pulse: f32 = 0,

    fn update(self: *Levels, snapshot: audio.Snapshot, clock: beat_clock.ClockStatus, dt: f32) void {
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

        const target_alpha = std.math.clamp(clock.weight, 0, 1);
        const lock_attack = 1 - @exp(-dt / 0.080);
        const lock_release = 1 - @exp(-dt / 0.160);
        self.lock_alpha += (target_alpha - self.lock_alpha) * if (target_alpha > self.lock_alpha) lock_attack else lock_release;
        if (target_alpha == 0 and self.lock_alpha < 0.001) self.lock_alpha = 0;
        if (clock.weight > 0 and clock.bpm > 0) self.lock_bpm = clock.bpm;
        const sync_pulse = if (clock.locked and clock.playing) std.math.clamp(clock.pulse, 0, 1) else 0;
        self.lock_pulse = @max(sync_pulse, self.lock_pulse * @exp(-dt / 0.105));
        if (self.lock_alpha == 0) {
            self.lock_bpm = 0;
            self.lock_pulse = 0;
        }
    }
};

const VERTEX_SOURCE =
    \\#version 330 core
    \\layout(location = 0) in vec2 position;
    \\uniform vec2 uResolution;
    \\uniform vec2 uLayout; // margin, scale
    \\uniform vec3 uClock;  // lockFade, bpm, syncPulse
    \\out vec2 local;
    \\out vec2 pillPos;
    \\void main() {
    \\    float widthT = smoothstep(0.0, 0.55, clamp(uClock.x, 0.0, 1.0));
    \\    float extra = 84.0 * widthT;
    \\    vec2 halfSize = vec2(52.0 + extra * 0.5, 20.0);
    \\    local = position * halfSize;
    \\    pillPos = local + halfSize;
    \\    vec2 pixel = pillPos * uLayout.y + uLayout.x;
    \\    gl_Position = vec4(pixel * 2.0 / uResolution - 1.0, 0.0, 1.0);
    \\}
;

const FRAGMENT_SOURCE =
    \\#version 330 core
    \\in vec2 local;
    \\in vec2 pillPos;
    \\out vec4 color;
    \\uniform vec2 uLayout;
    \\uniform vec4 uBands; // Bass, Mid, Treble, Energy
    \\uniform float uKick;
    \\uniform float uGain;
    \\uniform vec3 uClock; // lockAlpha, bpm, syncPulse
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
    \\int glyphBits(int id) {
    \\    if (id == 0) return 31599;
    \\    if (id == 1) return 11415;
    \\    if (id == 2) return 29671;
    \\    if (id == 3) return 29647;
    \\    if (id == 4) return 23497;
    \\    if (id == 5) return 31183;
    \\    if (id == 6) return 31215;
    \\    if (id == 7) return 29257;
    \\    if (id == 8) return 31727;
    \\    if (id == 9) return 31695;
    \\    if (id == 10) return 18727; // L
    \\    if (id == 11) return 31599; // O
    \\    if (id == 12) return 31015; // C
    \\    if (id == 13) return 23469; // K
    \\    return 0;
    \\}
    \\float sampleGlyph(vec2 p, vec2 origin, int id) {
    \\    vec2 rel = (p - origin) * 0.5;
    \\    if (rel.x < 0.0 || rel.x >= 3.0 || rel.y < 0.0 || rel.y >= 5.0) return 0.0;
    \\    int cx = int(floor(rel.x));
    \\    int cy = int(floor(rel.y));
    \\    int bit = cy * 3 + (2 - cx);
    \\    return float((glyphBits(id) >> bit) & 1);
    \\}
    \\void main() {
    \\    float lockFade = clamp(uClock.x, 0.0, 1.0);
    \\    float widthT = smoothstep(0.0, 0.55, lockFade);
    \\    float textAlpha = smoothstep(0.55, 1.0, lockFade);
    \\    float extra = 84.0 * widthT;
    \\    vec2 halfSize = vec2(52.0 + extra * 0.5, 20.0);
    \\    float edge = roundedBox(local, halfSize, 20.0);
    \\    float outer = coverage(edge);
    \\    float inner = coverage(edge + 1.0 / uLayout.y);
    \\    vec3 glass = mix(vec3(0.034, 0.042, 0.046), vec3(0.069, 0.081, 0.084), local.y / 40.0 + 0.5);
    \\    color = vec4(glass, 1.0) * (inner * 0.69)
    \\          + vec4(0.49, 0.54, 0.55, 1.0) * ((outer - inner) * 0.43);
    \\    vec2 baseLocal = pillPos - vec2(52.0, 20.0);
    \\    for (int i = 0; i < 4; ++i) {
    \\        float x = baseLocal.x + 30.0 - float(i) * 11.0;
    \\        ink(vec3(0.63, 0.70, 0.70), 0.22 * coverage(roundedBox(vec2(x, baseLocal.y), vec2(2.5, 11.0), 2.5)));
    \\        float h = 22.0 * uBands[i];
    \\        vec2 fill = vec2(x, baseLocal.y + 11.0 - h * 0.5);
    \\        float alpha = coverage(roundedBox(fill, vec2(2.5, h * 0.5), min(2.5, h * 0.5)));
    \\        ink(vec3(0.79, 0.86, 0.83), 0.92 * alpha * min(h * uLayout.y, 1.0));
    \\    }
    \\    float roundDistance = length(baseLocal - vec2(29.0, 0.0));
    \\    ink(vec3(0.64, 0.84, 0.70), 0.22 * uKick * coverage(abs(roundDistance - 7.0) - 0.7));
    \\    ink(mix(vec3(0.52, 0.60, 0.58), vec3(0.77, 0.95, 0.80), uKick),
    \\        (0.36 + 0.60 * uKick) * coverage(roundDistance - 3.0 - 1.2 * uKick));
    \\    if (textAlpha > 0.001) {
    \\        float badgeMask = textAlpha * inner;
    \\        ink(vec3(0.63, 0.70, 0.70), 0.24 * badgeMask * coverage(roundedBox(pillPos - vec2(96.5, 20.0), vec2(0.5, 9.0), 0.5)));
    \\        float syncDist = length(pillPos - vec2(106.0, 20.0));
    \\        float syncPulse = clamp(uClock.z, 0.0, 1.0);
    \\        ink(vec3(0.64, 0.84, 0.70), 0.24 * syncPulse * badgeMask * coverage(abs(syncDist - 6.0) - 0.65));
    \\        ink(mix(vec3(0.52, 0.74, 0.63), vec3(0.77, 0.95, 0.80), syncPulse),
    \\            (0.55 + 0.41 * syncPulse) * badgeMask * coverage(syncDist - 2.6 - 0.9 * syncPulse));
    \\        float labelMask = max(
    \\            max(sampleGlyph(pillPos, vec2(115.0, 15.0), 10), sampleGlyph(pillPos, vec2(123.0, 15.0), 11)),
    \\            max(sampleGlyph(pillPos, vec2(131.0, 15.0), 12), sampleGlyph(pillPos, vec2(139.0, 15.0), 13))
    \\        );
    \\        ink(vec3(0.68, 0.84, 0.75), 0.85 * badgeMask * labelMask);
    \\        int bpm = clamp(int(floor(uClock.y + 0.5)), 0, 999);
    \\        float digitMask = 0.0;
    \\        if (bpm >= 100) {
    \\            digitMask = max(digitMask, sampleGlyph(pillPos, vec2(151.0, 15.0), (bpm / 100) % 10));
    \\            digitMask = max(digitMask, sampleGlyph(pillPos, vec2(159.0, 15.0), (bpm / 10) % 10));
    \\            digitMask = max(digitMask, sampleGlyph(pillPos, vec2(167.0, 15.0), bpm % 10));
    \\        } else if (bpm >= 10) {
    \\            digitMask = max(digitMask, sampleGlyph(pillPos, vec2(151.0, 15.0), (bpm / 10) % 10));
    \\            digitMask = max(digitMask, sampleGlyph(pillPos, vec2(159.0, 15.0), bpm % 10));
    \\        } else {
    \\            digitMask = max(digitMask, sampleGlyph(pillPos, vec2(151.0, 15.0), bpm));
    \\        }
    \\        ink(vec3(0.84, 0.92, 0.88), 0.95 * badgeMask * digitMask);
    \\    }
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
    clock: ?u32,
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
            .clock = program.uniformLocation("uClock"),
        };
    }

    /// The paper's context, presentation framebuffer, and shared quad are current.
    /// The context owns the program and releases it when the paper is retired.
    pub fn render(self: *Hud, snapshot: audio.Snapshot, clock: beat_clock.ClockStatus, resolution: Resolution, gain: f32) void {
        const now = std.time.Instant.now() catch null;
        const ns = if (now != null and self.last_frame != null)
            now.?.since(self.last_frame.?)
        else
            std.time.ns_per_s / 60;
        self.last_frame = now;
        self.levels.update(snapshot, clock, @as(f32, @floatFromInt(ns)) / std.time.ns_per_s);
        const pill_width = badgePillWidth(self.levels.lock_alpha);
        const layout = Layout.forOutputWidth(resolution, pill_width);
        if (layout.scale <= 0) return;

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
        gl.uniform3f(self.clock, self.levels.lock_alpha, self.levels.lock_bpm, self.levels.lock_pulse);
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
    }) |size| {
        try std.testing.expectEqual(Layout{ .margin = 12, .scale = 1 }, Layout.forOutput(size));
        try std.testing.expectEqual(Layout{ .margin = 12, .scale = 1 }, Layout.forOutputWidth(size, base_width + badge_extra_width));
    }
    try std.testing.expectEqual(Layout{ .margin = 24, .scale = 2 }, Layout.forOutput(.{ .width = 3840, .height = 2160 }));
    try std.testing.expectEqual(Layout{ .margin = 24, .scale = 2 }, Layout.forOutputWidth(.{ .width = 3840, .height = 2160 }, base_width + badge_extra_width));
    const tiny = Layout.forOutput(.{ .width = 60, .height = 180 });
    try std.testing.expect(tiny.margin + 104 * tiny.scale < 60);
    const tiny_locked = Layout.forOutputWidth(.{ .width = 60, .height = 180 }, base_width + badge_extra_width);
    try std.testing.expect(tiny_locked.margin + (base_width + badge_extra_width) * tiny_locked.scale < 60);
}

test "HUD smooths four clamped bands, decays a kick, and smoothly fades beat-clock lock badge" {
    var levels: Levels = .{};
    const loud: audio.Snapshot = .{ .bass = 2, .mid = 0.7, .treble = -1, .energy = 0.4, .beat = 2, .active = 1 };
    levels.update(loud, .{}, 1.0 / 60.0);
    const first = levels;
    try std.testing.expect(1 > first.bands[0] and first.bands[0] > first.bands[1] and
        first.bands[1] > first.bands[3] and first.bands[3] > first.bands[2]);
    try std.testing.expectEqual(@as(f32, 0), first.bands[2]);
    try std.testing.expectEqual(@as(f32, 1), first.kick);
    try std.testing.expectEqual(@as(f32, 0), first.lock_alpha);
    levels.update(loud, .{}, 1.0 / 60.0);
    try std.testing.expect(levels.bands[0] > first.bands[0]);
    var stale = loud;
    stale.active = 0;
    levels.update(stale, .{}, 1);
    try std.testing.expect(levels.bands[0] < 0.001 and levels.kick < 0.001);
    levels.update(loud, .{}, 1.0 / 60.0);
    try std.testing.expect(levels.bands[0] >= first.bands[0] and levels.kick == 1);

    // Beat-clock lock ramps smoothly in, tracks BPM & pulse, and fades smoothly out on stale/unlock.
    const locked: beat_clock.ClockStatus = .{ .locked = true, .playing = true, .weight = 1.0, .bpm = 124.0, .pulse = 1.0 };
    levels.update(loud, locked, 0.05);
    try std.testing.expect(levels.lock_alpha > 0.3 and levels.lock_alpha < 0.9);
    try std.testing.expectEqual(@as(f32, 124.0), levels.lock_bpm);
    try std.testing.expectEqual(@as(f32, 1.0), levels.lock_pulse);
    for (0..20) |_| levels.update(loud, .{ .locked = true, .playing = true, .weight = 1.0, .bpm = 124.0, .pulse = 0.0 }, 0.05);
    try std.testing.expect(levels.lock_alpha > 0.99);
    try std.testing.expect(levels.lock_pulse < 0.01);

    // Unlock/stale preserves last BPM while fading out, then clears cleanly at zero.
    levels.update(stale, .{}, 0.08);
    try std.testing.expect(levels.lock_alpha > 0.1 and levels.lock_alpha < 0.9);
    try std.testing.expectEqual(@as(f32, 124.0), levels.lock_bpm);
    for (0..30) |_| levels.update(stale, .{}, 0.1);
    try std.testing.expectEqual(@as(f32, 0), levels.lock_alpha);
    try std.testing.expectEqual(@as(f32, 0), levels.lock_bpm);
}

test "HUD shader wires beat-clock lock badge uniform and crisp 3x5 LOCK/digit glyphs" {
    for ([_][]const u8{
        "uniform vec3 uClock;",
        "glyphBits",
        "sampleGlyph",
        "smoothstep(0.0, 0.55",
        "smoothstep(0.55, 1.0",
        "if (textAlpha > 0.001)",
    }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, FRAGMENT_SOURCE, needle) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, VERTEX_SOURCE, "uniform vec3 uClock;") != null);
    try std.testing.expect(std.mem.indexOf(u8, VERTEX_SOURCE, "smoothstep(0.0, 0.55") != null);
}

test "HUD two-phase lock fade zeroes text alpha before pill contracts past BPM digits" {
    try std.testing.expectEqual(base_width, badgePillWidth(0.0));
    try std.testing.expectEqual(@as(f32, 0.0), badgeTextAlpha(0.0));
    try std.testing.expectEqual(base_width + badge_extra_width, badgePillWidth(1.0));
    try std.testing.expectEqual(@as(f32, 1.0), badgeTextAlpha(1.0));

    var prev_width: f32 = 0;
    var prev_alpha: f32 = 0;
    for (0..1001) |step| {
        const fade = @as(f32, @floatFromInt(step)) / 1000.0;
        const width = badgePillWidth(fade);
        const alpha = badgeTextAlpha(fade);
        try std.testing.expect(width >= prev_width);
        try std.testing.expect(alpha >= prev_alpha);
        prev_width = width;
        prev_alpha = alpha;

        // Text must be completely invisible whenever the pill is narrower than
        // the right edge of the 3-digit BPM readout (or even less than full width).
        if (width < bpm_digits_right_edge or width < base_width + badge_extra_width) {
            try std.testing.expectEqual(@as(f32, 0.0), alpha);
        }
    }
    // At 50% fade, pill is still contracting/expanding so text must be invisible.
    try std.testing.expectEqual(@as(f32, 0.0), badgeTextAlpha(0.50));
    try std.testing.expect(badgeTextAlpha(0.75) > 0.0 and badgePillWidth(0.75) == base_width + badge_extra_width);
}
