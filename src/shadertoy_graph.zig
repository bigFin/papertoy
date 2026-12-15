// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const Allocator = std.mem.Allocator;
const gl = @import("zgl");
const api = gl.binding;
const channels = @import("channels.zig");
const config = @import("pipeline_config.zig");
const Target = @import("postprocess.zig").RenderTarget;
const shader = @import("shader.zig");
const Resolution = shader.Resolution;

const ChannelBindings = [4]?channels.BufferId;
const Buffer = struct {
    pass: *shader.Shader,
    targets: ?[2]Target = null,
    previous: u1 = 0,
    bindings: ChannelBindings,

    fn releaseTargets(self: *Buffer) void {
        if (self.targets) |*pair| {
            for (pair) |*target| target.deinit();
            self.targets = null;
        }
    }

    fn allocateTargets(self: *Buffer, size: Resolution, mipmaps: bool) !void {
        self.targets = try Target.initFeedbackPair(size);
        if (mipmaps) {
            for (self.targets.?) |target| try generateMipmaps(target);
        }
        self.previous = 0;
        self.pass.resolution = size;
    }
};

fn releaseFeedback(buffers: anytype) void {
    for (buffers) |*entry| if (entry.*) |*b| b.releaseTargets();
}

// The budget covers one complete generation. Never overlap old and new
// targets, even transiently, and leave no partial generation on failure.
fn rebuildFeedback(buffers: anytype, size: Resolution, mipmaps: [4]bool) !void {
    releaseFeedback(buffers);
    errdefer releaseFeedback(buffers);
    for (buffers, 0..) |*entry, i| if (entry.*) |*b| {
        try b.allocateTargets(size, mipmaps[i]);
    };
}

const budget = 512 * 1024 * 1024;

// Reserve both halves at full precision before trying the preferred format.
// Include every requested mip level, even for one-dimensional textures.
fn checkBudget(size: Resolution, limit: u32, count: usize, mipmapped: usize) !void {
    if (size.width == 0 or size.height == 0 or size.width > limit or size.height > limit) return error.FeedbackTextureTooLarge;
    var w = size.width;
    var h = size.height;
    var remaining: u64 = budget;
    var n = count;
    while (n > 0) {
        const pixels = @as(u64, w) * h;
        if (pixels > remaining / 16 / n) return error.FeedbackBudgetExceeded;
        remaining -= pixels * 16 * n;
        if (w == 1 and h == 1) break;
        w = @max(1, w / 2);
        h = @max(1, h / 2);
        n = mipmapped;
    }
}

const Sample = struct { index: u1, time: f32 };

fn sample(producer: usize, consumer: usize, previous: u1, now: f32, last: f32) Sample {
    return if (producer < consumer)
        .{ .index = previous ^ 1, .time = now }
    else
        .{ .index = previous, .time = last };
}

fn generateMipmaps(target: Target) !void {
    api.activeTexture(api.TEXTURE0);
    api.bindTexture(api.TEXTURE_2D, @intFromEnum(target.texture));
    defer api.bindTexture(api.TEXTURE_2D, 0);
    api.generateMipmap(api.TEXTURE_2D);
    if (api.getError() != api.NO_ERROR) return error.FeedbackMipmapFailed;
}

pub const Graph = struct {
    buffers: [4]?Buffer = @splat(null),
    image: ChannelBindings = @splat(null),
    mipmaps: [4]bool = @splat(false),
    count: usize = 0,
    limit: u32 = 0,
    previous_time: f32 = 0,
    invalid: bool = true,

    fn bindings(self: *Graph, slots: channels.Channels, definitions: *const config.Buffers) !ChannelBindings {
        var result: ChannelBindings = @splat(null);
        for (slots, 0..) |spec, i| {
            if (spec.source != .buffer) continue;
            const id = spec.source.buffer;
            if (definitions[@intFromEnum(id)] == null) return error.UndefinedBuffer;
            if (spec.filter == .mipmap) self.mipmaps[@intFromEnum(id)] = true;
            result[i] = id;
        }
        return result;
    }

    pub fn checkSize(self: *const Graph, size: Resolution) !void {
        const mipmapped = std.mem.count(bool, &self.mipmaps, &.{true});
        checkBudget(size, self.limit, self.count, mipmapped) catch |err| {
            std.log.err("{d} feedback buffers at {d}x{d}: {s} (512 MiB/output, GL_MAX_TEXTURE_SIZE={d}); lower --render-scale", .{ self.count, size.width, size.height, @errorName(err), self.limit });
            return err;
        };
    }

    pub fn create(allocator: Allocator, pipeline: *const config.PipelineConfig) !*Graph {
        const definitions = pipeline.buffers.?;
        const self = try allocator.create(Graph);
        self.* = .{};
        errdefer {
            self.deinit();
            self.freeStorage(allocator);
        }
        self.image = try self.bindings(pipeline.passes[0].channels, definitions);
        var inputs: [4]ChannelBindings = undefined;
        for (definitions, 0..) |*entry, i| if (entry.*) |*b| {
            inputs[i] = try self.bindings(b.channels, definitions);
            self.count += 1;
        };
        var limit: i32 = 0;
        api.getIntegerv(api.MAX_TEXTURE_SIZE, &limit);
        self.limit = @intCast(limit);
        const size = pipeline.resolution;
        try self.checkSize(size);

        for (definitions, 0..) |*entry, i| {
            const b = entry.* orelse continue;
            const pass = try shader.Shader.create(
                allocator,
                b.source orelse return error.InvalidPipelineValue,
                size,
                pipeline.frame_rate,
                1,
                .{},
                pipeline.passes[0].visual_modulation,
                b.channels,
                pipeline.common_source,
                .buffer,
            );
            self.buffers[i] = .{ .pass = pass, .bindings = inputs[i] };
        }
        try self.reset(size);
        self.invalid = false;
        return self;
    }

    pub fn deinit(self: *Graph) void {
        for (&self.buffers) |*entry| if (entry.*) |*b| {
            b.releaseTargets();
            b.pass.deinit();
        };
    }

    pub fn freeStorage(self: *Graph, allocator: Allocator) void {
        for (&self.buffers) |*entry| if (entry.*) |*b| {
            allocator.destroy(b.pass);
        };
        allocator.destroy(self);
    }

    // A retry at the old size must also start with transparent history.
    pub fn reset(self: *Graph, size: Resolution) !void {
        try rebuildFeedback(&self.buffers, size, self.mipmaps);
        self.previous_time = 0;
    }

    fn connect(self: *Graph, pass: *shader.Shader, inputs: ChannelBindings, consumer: usize, time: f32) void {
        for (inputs, 0..) |input, slot| if (input) |id| {
            const producer = @intFromEnum(id);
            const b = &self.buffers[producer].?;
            const read = sample(producer, consumer, b.previous, time, self.previous_time);
            const target = &b.targets.?[read.index];
            pass.bindBuffer(slot, target.texture, target.resolution, read.time);
        };
    }

    // Buffers share the image's frame clock, but pack their own visual uniforms.
    pub fn setVisualModulation(self: *Graph, visual: shader.VisualModulation) void {
        for (self.buffers) |entry| if (entry) |b| {
            b.pass.visual_modulation = visual;
        };
    }

    pub fn renderBuffers(self: *Graph, image: *shader.Shader, state: *const shader.FrameState) !void {
        if (self.invalid) return error.FeedbackResizeIncomplete;
        for (&self.buffers, 0..) |*entry, i| if (entry.*) |*b| {
            self.connect(b.pass, b.bindings, i, state.time);
            const output = &b.targets.?[b.previous ^ 1];
            output.bind();
            gl.viewport(0, 0, output.resolution.width, output.resolution.height);
            b.pass.renderFrame(state);
            if (self.mipmaps[i]) try generateMipmaps(output.*);
        };
        self.connect(image, self.image, 4, state.time);
    }

    pub fn commit(self: *Graph, time: f32) void {
        for (&self.buffers) |*entry| if (entry.*) |*b| {
            b.previous ^= 1;
        };
        self.previous_time = time;
    }
};

test "rotation at the feedback limit releases every old pair before allocation and cleans up failed retries" {
    const Ledger = struct {
        live: u64 = 0,
        peak: u64 = 0,
    };
    const Pair = struct {
        ledger: *Ledger,
        bytes: u64 = 0,
        fail: bool = false,

        fn releaseTargets(self: *@This()) void {
            self.ledger.live -= self.bytes;
            self.bytes = 0;
        }

        fn allocateTargets(self: *@This(), size: Resolution, _: bool) !void {
            self.bytes = @as(u64, size.width) * size.height * 16;
            self.ledger.live += self.bytes;
            self.ledger.peak = @max(self.ledger.peak, self.ledger.live);
            if (self.fail) return error.TargetAllocationFailed;
        }
    };
    var ledger = Ledger{};
    var pairs: [4]?Pair = @splat(.{ .ledger = &ledger });
    const wide = Resolution{ .width = 4096, .height = 2048 };
    const tall = Resolution{ .width = 2048, .height = 4096 };
    try rebuildFeedback(&pairs, wide, @splat(false));
    try rebuildFeedback(&pairs, tall, @splat(false));
    try std.testing.expectEqual(budget, ledger.live);
    pairs[2].?.fail = true;
    try std.testing.expectError(error.TargetAllocationFailed, rebuildFeedback(&pairs, wide, @splat(false)));
    try std.testing.expectEqual(0, ledger.live);
    pairs[2].?.fail = false;
    try rebuildFeedback(&pairs, tall, @splat(false));
    try std.testing.expectEqual(budget, ledger.live);
    try std.testing.expectEqual(budget, ledger.peak);
    releaseFeedback(&pairs);
    try std.testing.expectEqual(0, ledger.live);
}

test "feedback budget includes ping pong, mipmaps and rejects overflow" {
    const max = std.math.maxInt(u32);
    const full = Resolution{ .width = 4096, .height = 2048 };
    try checkBudget(full, 4096, 4, 0);
    try std.testing.expectError(error.FeedbackTextureTooLarge, checkBudget(full, 2048, 1, 0));
    try std.testing.expectError(error.FeedbackBudgetExceeded, checkBudget(full, 4096, 4, 1));
    try std.testing.expectError(error.FeedbackBudgetExceeded, checkBudget(.{ .width = max, .height = max }, max, 4, 4));
}

test "self and later producers are previous; earlier producers and Image inputs are current" {
    var previous: u1 = 0;
    for (1..5) |frame| {
        const now: f32 = @floatFromInt(frame);
        const old = Sample{ .index = previous, .time = now - 1 };
        const new = Sample{ .index = previous ^ 1, .time = now };
        try std.testing.expectEqual(old, sample(0, 0, previous, now, now - 1));
        try std.testing.expectEqual(old, sample(1, 0, previous, now, now - 1));
        try std.testing.expectEqual(new, sample(0, 1, previous, now, now - 1));
        for (0..4) |i| try std.testing.expectEqual(new, sample(i, 4, previous, now, now - 1));
        previous ^= 1;
    }
}
