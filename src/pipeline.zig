const std = @import("std");
const Allocator = std.mem.Allocator;

const audio = @import("audio.zig");
const channels = @import("channels.zig");
const AudioSnapshot = audio.Snapshot;
const gl = @import("zgl");
const PostProcessEffect = @import("effects.zig").PostProcessEffect;
const pipeline_config = @import("pipeline_config.zig");
const postprocess = @import("postprocess.zig");
const shader = @import("shader.zig");
const Graph = @import("shadertoy_graph.zig").Graph;
const RenderParams = @import("managed.zig").RenderParams;

pub const PipelineConfig = pipeline_config.PipelineConfig;

pub const Destination = struct {
    framebuffer: gl.Framebuffer = .invalid,
    /// A temporary framebuffer can still contain final, premultiplied pixels.
    mode: OutputMode,
};

pub const OutputMode = enum {
    presentation,
    readback,

    fn premultiplied(self: OutputMode, offline: bool) bool {
        return self == .presentation or offline;
    }
};

test "live presentation premultiplies and offline callers preserve their readback semantics" {
    try std.testing.expect(OutputMode.presentation.premultiplied(false));
    try std.testing.expect(!OutputMode.readback.premultiplied(false));
    try std.testing.expect(OutputMode.readback.premultiplied(true));
}

pub const PipelineRunner = struct {
    graph: ?*Graph = null,
    base_pass: *shader.Shader,
    gain: f32,
    post_passes: ?[]postprocess.PostProcessPass = null,
    post_pass_count: usize = 0,
    post_program: ?postprocess.PostProcessProgram = null,
    render_targets: ?[]postprocess.RenderTarget = null,
    render_target_count: usize = 0,

    pub fn create(allocator: Allocator, config: PipelineConfig, opacity: f32, gain: f32) !PipelineRunner {
        const passes = try config.activePasses();

        const base_config = passes[0];
        if (base_config.kind != .base) return error.InvalidPipelineValue;
        const graph = if (config.buffers != null) try Graph.create(allocator, &config) else null;
        const base = blk: {
            errdefer if (graph) |g| {
                g.deinit();
                g.freeStorage(allocator);
            };
            break :blk try shader.Shader.create(
                allocator,
                base_config.source orelse return error.InvalidPipelineValue,
                config.resolution,
                config.frame_rate,
                opacity,
                base_config.time_modulation,
                base_config.visual_modulation,
                base_config.channels,
                config.common_source,
                .image,
            );
        };
        var self = PipelineRunner{ .gain = gain, .base_pass = base, .graph = graph };
        errdefer self.destroy(allocator);

        const post_count = passes.len - 1;
        if (post_count == 0) return self;

        const target_count: usize = if (post_count > 1) 2 else 1;
        self.render_targets = try allocator.alloc(postprocess.RenderTarget, target_count);
        for (self.render_targets.?[0..target_count]) |*target| {
            target.* = try postprocess.RenderTarget.init(config.resolution);
            self.render_target_count += 1;
        }

        const needs_builtin_program = for (passes[1..]) |post_config| {
            if (post_config.effect != null) break true;
        } else false;
        if (needs_builtin_program) {
            self.post_program = try postprocess.PostProcessProgram.init(allocator);
        }

        self.post_passes = try allocator.alloc(postprocess.PostProcessPass, post_count);
        for (passes[1..], 0..) |post_config, i| {
            if (post_config.kind != .postprocess) return error.InvalidPipelineValue;
            if (channels.hasAny(post_config.channels)) return error.InvalidPipelineValue;
            const has_effect = post_config.effect != null;
            const has_source = post_config.source != null;
            if (has_effect == has_source) return error.InvalidPipelineValue;

            self.post_passes.?[i] = if (post_config.effect) |effect|
                postprocess.PostProcessPass.init(config.resolution, effect)
            else
                try postprocess.PostProcessPass.initCustom(
                    allocator,
                    config.resolution,
                    post_config.source.?,
                    post_config.path orelse "custom",
                );
            self.post_pass_count += 1;
            self.post_passes.?[i].strength = post_config.strength;
        }

        return self;
    }

    // Managed shaders and previews have at most one built-in pass. Allocate
    // it in its owning context but keep the draw count zero until FINALIZE.
    pub fn reserveParams(self: *PipelineRunner, allocator: Allocator, params: RenderParams) !void {
        const effect = params.recipe orelse return;
        if (self.post_pass_count != 0) return;
        std.debug.assert(self.post_passes == null);
        const size = self.base_pass.resolution;
        errdefer self.releasePost(allocator);
        self.post_passes = try allocator.alloc(postprocess.PostProcessPass, 1);
        self.post_passes.?[0] = .init(size, effect);
        self.render_targets = try allocator.alloc(postprocess.RenderTarget, 1);
        self.render_targets.?[0] = try .init(size);
        self.render_target_count = 1;
        self.post_program = try .init(allocator);
    }

    pub fn cancelParams(self: *PipelineRunner, allocator: Allocator) void {
        if (self.post_pass_count == 0) self.releasePost(allocator);
    }

    pub fn installParams(self: *PipelineRunner, allocator: Allocator, params: RenderParams) void {
        self.gain = params.gain();
        self.base_pass.time_modulation = params.time;
        self.base_pass.visual_modulation = params.visual;
        if (self.graph) |g| g.setVisualModulation(params.visual);
        if (params.recipe) |effect| {
            const pass = &self.post_passes.?[0];
            // Skipped passes no longer tick, so discard any transient from
            // before the disable. Keep the reserved target and shared program.
            if (pass.effect != effect or params.strength <= 0) pass.* = .init(self.base_pass.resolution, effect);
            pass.strength = params.strength;
            self.post_pass_count = 1;
        } else self.releasePost(allocator);
    }

    fn releasePost(self: *PipelineRunner, allocator: Allocator) void {
        if (self.post_passes) |passes| {
            for (passes[0..self.post_pass_count]) |*pass| pass.deinit(allocator);
            allocator.free(passes);
        }
        if (self.post_program) |*program| program.deinit(allocator);
        if (self.render_targets) |targets| {
            for (targets[0..self.render_target_count]) |*target| target.deinit();
            allocator.free(targets);
        }
        self.post_passes = null;
        self.post_program = null;
        self.render_targets = null;
        self.post_pass_count = 0;
        self.render_target_count = 0;
    }

    pub fn destroy(self: *PipelineRunner, allocator: Allocator) void {
        self.releasePost(allocator);
        self.base_pass.deinit();
        if (self.graph) |g| g.deinit();
        self.freeStorage(allocator);
    }

    /// No GL calls: destroying this paper's unshared context releases its GL objects.
    pub fn freeStorage(self: *PipelineRunner, allocator: Allocator) void {
        if (self.post_passes) |passes| allocator.free(passes);
        if (self.render_targets) |targets| allocator.free(targets);
        allocator.destroy(self.base_pass);
        if (self.graph) |g| g.freeStorage(allocator);
    }

    pub fn resize(self: *PipelineRunner, resolution: shader.Resolution) !void {
        const targets: []postprocess.RenderTarget = if (self.render_targets) |all| all[0..self.render_target_count] else &.{};
        if (!try resizeOutput(self.graph, targets, self.base_pass.resolution, resolution)) return;
        if (self.graph != null) {
            self.base_pass.frame = 0;
            self.base_pass.shader_time = 0;
        }
        if (self.post_passes) |passes| {
            for (passes[0..self.post_pass_count]) |*pass| pass.resolution = resolution;
        }
        self.base_pass.resolution = resolution;
    }

    // The last draw writes RGB * gain and the shader's unchanged alpha.
    // No extra texture, draw or shader wrapper; leave intermediate targets alone.
    fn beginFinalDraw(self: *const PipelineRunner) void {
        if (self.gain == 1) return;
        gl.binding.blendColor(self.gain, self.gain, self.gain, 1);
        gl.blendFuncSeparate(.constant_color, .zero, .one, .zero);
        gl.binding.enable(gl.binding.BLEND);
    }

    fn endFinalDraw(self: *const PipelineRunner) void {
        if (self.gain != 1) gl.binding.disable(gl.binding.BLEND);
    }

    pub fn render(self: *PipelineRunner, snapshot: AudioSnapshot, image: *const audio.TextureSnapshot) !void {
        try self.renderToDestination(try self.base_pass.beginFrame(snapshot, image), .{ .mode = .presentation });
    }

    pub fn renderTo(self: *PipelineRunner, state: shader.FrameState, destination: gl.Framebuffer) !void {
        try self.renderToDestination(state, .{ .framebuffer = destination, .mode = if (destination == .invalid) .presentation else .readback });
    }

    pub fn renderToDestination(self: *PipelineRunner, state: shader.FrameState, destination: Destination) !void {
        errdefer bindDestination(destination.framebuffer, self.base_pass.resolution);
        if (self.graph) |g| {
            try g.renderBuffers(self.base_pass, &state);
        }
        try self.renderImage(&state, destination);
        if (self.graph) |g| {
            if (gl.binding.getError() != gl.binding.NO_ERROR) return error.FeedbackDrawFailed;
            g.commit(state.time);
        }
        self.base_pass.frame += 1;
    }

    fn renderImage(self: *PipelineRunner, state: *const shader.FrameState, destination: Destination) !void {
        const post_passes: []postprocess.PostProcessPass = if (self.post_passes) |passes| passes[0..self.post_pass_count] else &.{};
        const final_index = lastDrawnPass(post_passes) orelse {
            bindDestination(destination.framebuffer, self.base_pass.resolution);
            self.beginFinalDraw();
            defer self.endFinalDraw();
            self.base_pass.renderFrameWithOutput(state, self.base_pass.opacity, destination.mode.premultiplied(state.offline_ns != null));
            return;
        };

        const post_program: ?*postprocess.PostProcessProgram = if (self.post_program) |*program| program else null;
        const targets = self.render_targets.?[0..self.render_target_count];
        // Grade at full strength before fading. A custom final pass still
        // receives the configured opacity through its input texture.
        const final_builtin = post_passes[final_index].effect != null;
        const opacity = self.base_pass.opacity;

        bindRenderTarget(&targets[0]);
        self.base_pass.renderFrameWithOutput(state, if (final_builtin) 1 else opacity, true);
        const snapshot = state.audio_snapshot;

        var input_index: usize = 0;
        for (post_passes[0 .. final_index + 1], 0..) |*pass, i| {
            if (!drawsPostPass(pass.effect, pass.strength)) continue;
            const is_final_pass = i == final_index;
            if (is_final_pass) {
                bindDestination(destination.framebuffer, targets[input_index].resolution);
            } else {
                const output_index: usize = if (input_index == 0) 1 else 0;
                bindRenderTarget(&targets[output_index]);
                try pass.render(post_program, targets[input_index].texture, snapshot, 1, state.offline_ns);
                input_index = output_index;
                continue;
            }

            self.beginFinalDraw();
            defer self.endFinalDraw();
            try pass.render(post_program, targets[input_index].texture, snapshot, if (final_builtin) opacity else 1, state.offline_ns);
        }
    }

    pub fn frame(self: *const PipelineRunner) u32 {
        return self.base_pass.frame;
    }

    fn bindRenderTarget(target: *postprocess.RenderTarget) void {
        target.bind();
        gl.viewport(0, 0, target.resolution.width, target.resolution.height);
        gl.clearColor(0, 0, 0, 0);
        gl.clear(.{ .color = true });
    }

    fn bindDestination(destination: gl.Framebuffer, resolution: shader.Resolution) void {
        gl.bindFramebuffer(destination, .buffer);
        gl.viewport(0, 0, resolution.width, resolution.height);
    }
};

fn drawsPostPass(effect: ?PostProcessEffect, strength: f32) bool {
    // Custom GLSL defines its own behavior at zero strength.
    return effect == null or strength > 0;
}

fn lastDrawnPass(passes: anytype) ?usize {
    var i = passes.len;
    while (i > 0) {
        i -= 1;
        if (drawsPostPass(passes[i].effect, passes[i].strength)) return i;
    }
    return null;
}

test "zero-strength built-ins do not determine intermediate draws or final opacity" {
    const Pass = struct { effect: ?PostProcessEffect, strength: f32 };
    var passes = [_]Pass{
        .{ .effect = .prism_bloom, .strength = 0 },
        .{ .effect = .bass_ripple, .strength = -0.25 },
        .{ .effect = .kaleido_pulse, .strength = 0 },
        .{ .effect = .vignette_pulse, .strength = 0 },
        .{ .effect = .scanline_sync, .strength = 0 },
        .{ .effect = .chroma_split, .strength = 0 },
        .{ .effect = .zoom_twist, .strength = 0 },
        .{ .effect = .velvet_pulse, .strength = 0 },
        .{ .effect = .horizon_sway, .strength = 0 },
    };
    try std.testing.expectEqual(@as(?usize, null), lastDrawnPass(&passes));
    for (passes) |pass| try std.testing.expect(!drawsPostPass(pass.effect, pass.strength));

    passes[1].strength = 0.5;
    try std.testing.expectEqual(@as(?usize, 1), lastDrawnPass(&passes));
    try std.testing.expect(drawsPostPass(passes[1].effect, passes[1].strength));
    passes[8].strength = 0.7;
    try std.testing.expectEqual(@as(?usize, 8), lastDrawnPass(&passes));
    passes[8].strength = 0;
    passes[0].effect = null;
    try std.testing.expect(drawsPostPass(passes[0].effect, passes[0].strength));
    passes[1].strength = 0;
    try std.testing.expectEqual(@as(?usize, 0), lastDrawnPass(&passes));
}

fn resizeOutput(graph: anytype, targets: anytype, base: shader.Resolution, size: shader.Resolution) !bool {
    const feedback = graph orelse return resizeTargets(targets, base, size);
    if (!feedback.invalid and std.meta.eql(base, size)) return false;
    feedback.invalid = true;
    try feedback.checkSize(size);
    _ = try resizeTargets(targets, base, size);
    try feedback.reset(size);
    feedback.invalid = false;
    return true;
}

test "feedback survives unchanged size but resets after a failed intermediate resize" {
    const Feedback = struct {
        invalid: bool = false,
        fail: bool = true,
        history: [2]u32 = .{ 11, 12 },
        fn checkSize(_: *@This(), size: shader.Resolution) !void {
            if (size.width > 4096) return error.FeedbackBudgetExceeded;
        }
        fn reset(self: *@This(), _: shader.Resolution) !void {
            self.history[0] = 0;
            if (self.fail) return error.FramebufferIncomplete;
            self.history[1] = 0;
        }
    };
    const initial = shader.Resolution{ .width = 640, .height = 480 };
    var g = Feedback{};
    const graph: ?*Feedback = &g;
    const Target = struct {
        fn resize(_: *@This(), _: shader.Resolution) !bool {
            unreachable;
        }
    };
    const targets: []Target = &.{};
    try std.testing.expect(!try resizeOutput(graph, targets, initial, initial));
    try std.testing.expectEqual([2]u32{ 11, 12 }, g.history);
    try std.testing.expectError(error.FramebufferIncomplete, resizeOutput(graph, targets, initial, .{ .width = 800, .height = 600 }));
    try std.testing.expect(g.invalid);
    try std.testing.expectEqual([2]u32{ 0, 12 }, g.history);
    g.fail = false;
    try std.testing.expect(try resizeOutput(graph, targets, initial, initial));
    try std.testing.expect(!g.invalid);
    try std.testing.expectEqual([2]u32{ 0, 0 }, g.history);
    g.history = .{ 23, 24 };
    try std.testing.expectError(error.FeedbackBudgetExceeded, resizeOutput(graph, targets, initial, .{ .width = 8192, .height = 8192 }));
    try std.testing.expect(g.invalid);
    try std.testing.expect(try resizeOutput(graph, targets, initial, initial));
    try std.testing.expect(!g.invalid);
    try std.testing.expectEqual([2]u32{ 0, 0 }, g.history);
}

// A failed resize can leave earlier targets ahead of the base pass. Each
// target already skips matching sizes, so check the base only after repair.
fn resizeTargets(targets: anytype, base: shader.Resolution, resolution: shader.Resolution) !bool {
    for (targets) |*target| _ = try target.resize(resolution);
    return !std.meta.eql(base, resolution);
}

test "retrying the base size repairs a partially resized target pair" {
    const Target = struct {
        resolution: shader.Resolution,
        fail: bool = false,

        fn resize(self: *@This(), size: shader.Resolution) !void {
            if (std.meta.eql(self.resolution, size)) return;
            if (self.fail) return error.FramebufferIncomplete;
            self.resolution = size;
        }
    };
    const original = shader.Resolution{ .width = 800, .height = 600 };
    const next = shader.Resolution{ .width = 1024, .height = 768 };
    var targets = [_]Target{
        .{ .resolution = original },
        .{ .resolution = original, .fail = true },
    };
    try std.testing.expectError(error.FramebufferIncomplete, resizeTargets(&targets, original, next));
    try std.testing.expectEqual(next, targets[0].resolution);
    try std.testing.expect(!try resizeTargets(&targets, original, original));
    for (targets) |target| try std.testing.expectEqual(original, target.resolution);
    targets[1].fail = false;
    try std.testing.expect(try resizeTargets(&targets, original, next));
    for (targets) |target| try std.testing.expectEqual(next, target.resolution);
}

pub fn renderDimension(native: u32, factor: f64) u32 {
    if (native <= 1 or factor == 1.0) return native;
    const raw = @as(f64, @floatFromInt(native)) * factor;
    // A decimal factor can put an exact even boundary one ULP below it.
    const pairs: u32 = @intFromFloat(std.math.nextAfter(f64, raw, std.math.inf(f64)) / 2);
    return std.math.clamp(pairs * 2, 2, native);
}
