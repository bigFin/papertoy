const std = @import("std");

pub fn supportedConfigNames() []const u8 {
    return "pulse_zoom, glow_grade, heat_shift, impact_flash, shock_ring, prism_bloom, bass_ripple, kaleido_pulse, film_grain, radial_blur, vignette_pulse, scanline_sync, chroma_split, zoom_twist, velvet_pulse, horizon_sway";
}

pub const PostProcessEffectInfo = struct {
    effect: PostProcessEffect,
    summary: []const u8,
    drivers: []const u8,
    good_use: []const u8,
    strength: StrengthHint,
};

pub const StrengthHint = struct {
    default: f32,
    useful_min: f32,
    useful_max: f32,
};

pub const PostProcessEffect = enum(i32) {
    pulse_zoom = 0,
    glow_grade = 1,
    heat_shift = 2,
    impact_flash = 3,
    shock_ring = 4,
    prism_bloom = 5,
    bass_ripple = 6,
    kaleido_pulse = 7,
    film_grain = 8,
    radial_blur = 9,
    vignette_pulse = 10,
    scanline_sync = 11,
    chroma_split = 12,
    zoom_twist = 13,
    velvet_pulse = 14,
    horizon_sway = 15,

    pub fn parseConfigName(name: []const u8) ?PostProcessEffect {
        return std.meta.stringToEnum(PostProcessEffect, name);
    }

    pub fn configName(self: PostProcessEffect) []const u8 {
        return @tagName(self);
    }

    pub fn shaderValue(self: PostProcessEffect) i32 {
        return @intFromEnum(self);
    }

    pub fn parseRecipeId(id: []const u8) ?PostProcessEffect {
        for (post_process_effect_infos) |info| {
            if (std.mem.eql(u8, id, info.effect.recipeId())) return info.effect;
        }
        return null;
    }

    pub fn recipeId(self: PostProcessEffect) []const u8 {
        return switch (self) {
            .glow_grade => "soft-glow",
            .pulse_zoom => "pulse-zoom",
            .heat_shift => "heat-shift",
            .impact_flash => "impact-flash",
            .shock_ring => "shock-ring",
            .prism_bloom => "prism-bloom",
            .bass_ripple => "bass-ripple",
            .kaleido_pulse => "kaleido-pulse",
            .film_grain => "film-grain",
            .radial_blur => "radial-blur",
            .vignette_pulse => "vignette-pulse",
            .scanline_sync => "scanline-sync",
            .chroma_split => "chroma-split",
            .zoom_twist => "zoom-twist",
            .velvet_pulse => "velvet-pulse",
            .horizon_sway => "horizon-sway",
        };
    }

    pub fn summary(self: PostProcessEffect) []const u8 {
        for (post_process_effect_infos) |info| {
            if (info.effect == self) return info.summary;
        }
        unreachable;
    }

    pub fn defaultStrength(self: PostProcessEffect) f32 {
        for (post_process_effect_infos) |info| {
            if (info.effect == self) return info.strength.default;
        }
        unreachable;
    }
};

pub const soft_glow_default: f32 = 0.70;

const post_process_effect_infos = [_]PostProcessEffectInfo{
    .{
        .effect = .pulse_zoom,
        .summary = "zoom, contrast, and subtle swirl",
        .drivers = "impact, energy, brightness",
        .good_use = "first pass after the base shader",
        .strength = .{ .default = 0.75, .useful_min = 0.35, .useful_max = 1.15 },
    },
    .{
        .effect = .glow_grade,
        .summary = "glow, saturation, and contrast lift",
        .drivers = "energy, brightness",
        .good_use = "grading and bloom-like polish",
        .strength = .{ .default = soft_glow_default, .useful_min = 0.40, .useful_max = 1.00 },
    },
    .{
        .effect = .heat_shift,
        .summary = "warm chromatic shimmer",
        .drivers = "bass, impact, energy",
        .good_use = "color movement and heat haze",
        .strength = .{ .default = 0.50, .useful_min = 0.20, .useful_max = 0.85 },
    },
    .{
        .effect = .impact_flash,
        .summary = "flash, ring, and vignette",
        .drivers = "beat, impact, brightness",
        .good_use = "beat accents near the end of a chain",
        .strength = .{ .default = 0.55, .useful_min = 0.25, .useful_max = 0.90 },
    },
    .{
        .effect = .shock_ring,
        .summary = "radial ripple and color separation",
        .drivers = "beat, impact, drive, brightness",
        .good_use = "deliberately trippy accent chains",
        .strength = .{ .default = 0.75, .useful_min = 0.35, .useful_max = 0.95 },
    },
    .{
        .effect = .prism_bloom,
        .summary = "soft bloom with a radial prism shimmer",
        .drivers = "treble, impact, energy",
        .good_use = "luminous edges and soft highlights",
        .strength = .{ .default = 0.75, .useful_min = 0.30, .useful_max = 1.00 },
    },
    .{
        .effect = .bass_ripple,
        .summary = "concentric liquid waves with soft crests",
        .drivers = "bass, beat, impact",
        .good_use = "making bass and kicks travel across the frame",
        .strength = .{ .default = 0.75, .useful_min = 0.30, .useful_max = 1.00 },
    },
    .{
        .effect = .kaleido_pulse,
        .summary = "radial mirror folds that open on musical peaks",
        .drivers = "impact, energy",
        .good_use = "revealing symmetry in textured shaders",
        .strength = .{ .default = 0.70, .useful_min = 0.25, .useful_max = 1.00 },
    },
    .{
        .effect = .film_grain,
        .summary = "monochrome grain, micro-contrast, and a palette-aware edge breath",
        .drivers = "energy, treble",
        .good_use = "adding subtle texture to smooth tones",
        .strength = .{ .default = 0.65, .useful_min = 0.25, .useful_max = 1.00 },
    },
    .{
        .effect = .radial_blur,
        .summary = "eight-tap outward zoom trails with a palette-aware glow",
        .drivers = "beat, impact",
        .good_use = "accenting kicks in high-contrast shaders",
        .strength = .{ .default = 0.80, .useful_min = 0.30, .useful_max = 1.00 },
    },
    .{
        .effect = .vignette_pulse,
        .summary = "breathing dark and luminous edge vignette synced to the beat",
        .drivers = "beat, impact, energy",
        .good_use = "framing shaders with rhythmic edge breathing",
        .strength = .{ .default = 0.70, .useful_min = 0.25, .useful_max = 1.00 },
    },
    .{
        .effect = .scanline_sync,
        .summary = "subtle CRT phosphor scanline shimmer synced to beat and energy",
        .drivers = "beat, energy, treble",
        .good_use = "adding clean CRT texture without color tinting",
        .strength = .{ .default = 0.65, .useful_min = 0.25, .useful_max = 1.00 },
    },
    .{
        .effect = .chroma_split,
        .summary = "radial and horizontal RGB micro-dispersion on kick impacts",
        .drivers = "beat, impact, treble",
        .good_use = "crisp kick accents with zero shift at rest",
        .strength = .{ .default = 0.70, .useful_min = 0.25, .useful_max = 1.00 },
    },
    .{
        .effect = .zoom_twist,
        .summary = "gentle micro-rotation and zoom sway on beat impacts",
        .drivers = "beat, impact, energy",
        .good_use = "organic kinetic sway with smooth edge clamping",
        .strength = .{ .default = 0.70, .useful_min = 0.25, .useful_max = 1.00 },
    },
    .{
        .effect = .velvet_pulse,
        .summary = "deep sub-bass breathing radial vignette with highlight-safe palette bloom",
        .drivers = "bass, beat, impact, energy",
        .good_use = "lush sub-bass breathing that hugs the shader's own hue without washing highlights",
        .strength = .{ .default = 0.70, .useful_min = 0.25, .useful_max = 1.00 },
    },
    .{
        .effect = .horizon_sway,
        .summary = "gentle beat-locked horizon parallax micro-drift with subtle edge refraction halo",
        .drivers = "mid, beat, impact, drive, energy",
        .good_use = "subtle horizontal parallax sway and glassy palette-matched edge shimmer",
        .strength = .{ .default = 0.70, .useful_min = 0.25, .useful_max = 1.00 },
    },
};

pub fn postProcessEffectInfos() []const PostProcessEffectInfo {
    return post_process_effect_infos[0..];
}

test "PostProcessEffect maps config names and shader values" {
    try std.testing.expectEqualStrings("pulse_zoom, glow_grade, heat_shift, impact_flash, shock_ring, prism_bloom, bass_ripple, kaleido_pulse, film_grain, radial_blur, vignette_pulse, scanline_sync, chroma_split, zoom_twist, velvet_pulse, horizon_sway", supportedConfigNames());

    const cases = [_]struct {
        name: []const u8,
        effect: PostProcessEffect,
        shader_value: i32,
    }{
        .{ .name = "pulse_zoom", .effect = .pulse_zoom, .shader_value = 0 },
        .{ .name = "glow_grade", .effect = .glow_grade, .shader_value = 1 },
        .{ .name = "heat_shift", .effect = .heat_shift, .shader_value = 2 },
        .{ .name = "impact_flash", .effect = .impact_flash, .shader_value = 3 },
        .{ .name = "shock_ring", .effect = .shock_ring, .shader_value = 4 },
        .{ .name = "prism_bloom", .effect = .prism_bloom, .shader_value = 5 },
        .{ .name = "bass_ripple", .effect = .bass_ripple, .shader_value = 6 },
        .{ .name = "kaleido_pulse", .effect = .kaleido_pulse, .shader_value = 7 },
        .{ .name = "film_grain", .effect = .film_grain, .shader_value = 8 },
        .{ .name = "radial_blur", .effect = .radial_blur, .shader_value = 9 },
        .{ .name = "vignette_pulse", .effect = .vignette_pulse, .shader_value = 10 },
        .{ .name = "scanline_sync", .effect = .scanline_sync, .shader_value = 11 },
        .{ .name = "chroma_split", .effect = .chroma_split, .shader_value = 12 },
        .{ .name = "zoom_twist", .effect = .zoom_twist, .shader_value = 13 },
        .{ .name = "velvet_pulse", .effect = .velvet_pulse, .shader_value = 14 },
        .{ .name = "horizon_sway", .effect = .horizon_sway, .shader_value = 15 },
    };

    for (cases) |case| {
        const effect = PostProcessEffect.parseConfigName(case.name) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(case.effect, effect);
        try std.testing.expectEqualStrings(case.name, effect.configName());
        try std.testing.expectEqual(case.shader_value, effect.shaderValue());
    }

    try std.testing.expectEqual(@as(?PostProcessEffect, null), PostProcessEffect.parseConfigName("unknown"));
}

test "postprocess effect metadata covers every effect" {
    const infos = postProcessEffectInfos();
    const ids = [_][]const u8{
        "pulse-zoom",
        "soft-glow",
        "heat-shift",
        "impact-flash",
        "shock-ring",
        "prism-bloom",
        "bass-ripple",
        "kaleido-pulse",
        "film-grain",
        "radial-blur",
        "vignette-pulse",
        "scanline-sync",
        "chroma-split",
        "zoom-twist",
        "velvet-pulse",
        "horizon-sway",
    };
    try std.testing.expectEqual(ids.len, infos.len);
    try std.testing.expectEqual(std.meta.fields(PostProcessEffect).len, infos.len);

    for (infos) |info| {
        try std.testing.expectEqual(info.effect, PostProcessEffect.parseConfigName(info.effect.configName()).?);
        const id = ids[@intCast(info.effect.shaderValue())];
        try std.testing.expectEqualStrings(id, info.effect.recipeId());
        try std.testing.expectEqual(info.effect, PostProcessEffect.parseRecipeId(id).?);
        try std.testing.expect(info.summary.len > 0);
        try std.testing.expect(info.drivers.len > 0);
        try std.testing.expect(info.good_use.len > 0);
        try std.testing.expect(info.strength.useful_min >= 0.0);
        try std.testing.expect(info.strength.default >= info.strength.useful_min);
        try std.testing.expect(info.strength.default <= info.strength.useful_max);
    }
    try std.testing.expectEqual(@as(?PostProcessEffect, null), PostProcessEffect.parseRecipeId("prism_bloom"));
    try std.testing.expectEqual(@as(?PostProcessEffect, null), PostProcessEffect.parseRecipeId("vignette_pulse"));
    try std.testing.expectEqual(@as(?PostProcessEffect, null), PostProcessEffect.parseRecipeId("scanline_sync"));
    try std.testing.expectEqual(@as(?PostProcessEffect, null), PostProcessEffect.parseRecipeId("chroma_split"));
    try std.testing.expectEqual(@as(?PostProcessEffect, null), PostProcessEffect.parseRecipeId("zoom_twist"));
    try std.testing.expectEqual(@as(?PostProcessEffect, null), PostProcessEffect.parseRecipeId("velvet_pulse"));
    try std.testing.expectEqual(@as(?PostProcessEffect, null), PostProcessEffect.parseRecipeId("horizon_sway"));
}
