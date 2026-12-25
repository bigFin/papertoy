// SPDX-License-Identifier: GPL-3.0-only
//! PT1/PT2 transaction ownership shared across live display backends.
const std = @import("std");
const Allocator = std.mem.Allocator;
const managed = @import("managed.zig");
const RenderParams = managed.RenderParams;
const channels = @import("channels.zig");
const bundle = @import("bundle.zig");
const beat_clock = @import("beat_clock.zig");
const AudioAnalyzer = @import("audio.zig").AudioAnalyzer;
const Shader = @import("shader.zig").Shader;
const PipelineRunner = @import("pipeline.zig").PipelineRunner;
const PipelineConfig = @import("pipeline_config.zig").PipelineConfig;
const PostProcessConfig = @import("pipeline_config.zig").PostProcessConfig;

pub const ManagedSet = struct {
    allocator: Allocator,
    targets: Targets = .empty,
    ready: bool = false,
    last_id: u64 = 0,
    params_enabled: bool = false,
    params: RenderParams = .{},
    audio_enabled: bool = false,
    slots: channels.Channels = channels.empty,
    trial: ?struct {
        id: u64,
        params: RenderParams,
        // Null means a parameter reservation, never a shader exchange.
        payload: ?[]u8 = null,
        source_offset: usize = 0,
        graph: ?bundle.Bundle = null,
    } = null,
    confirmed: ?[]u8 = null,
    source_offset: usize = 0,
    graph: ?bundle.Bundle = null,

    pub fn deinit(self: *ManagedSet) void {
        self.targets.deinit(self.allocator);
        if (self.trial) |*t| {
            if (t.graph) |*b| b.deinit();
            if (t.payload) |bytes| self.allocator.free(bytes);
        }
        if (self.graph) |*b| b.deinit();
        if (self.confirmed) |s| self.allocator.free(s);
    }

    pub fn configure(self: *const ManagedSet, settings: anytype, shader_source: []const u8, recipe: *[1]PostProcessConfig, is_managed: bool) void {
        if (self.graph) |*b| {
            settings.source = b.image;
            settings.channels = b.slots;
            settings.common_source = b.common;
            settings.buffers = b.definitions();
        } else settings.source = if (self.confirmed) |bytes| bytes[self.source_offset..] else shader_source;
        if (is_managed) {
            settings.gain = self.params.gain();
            settings.time_modulation = self.params.time;
            settings.visual_modulation = self.params.visual;
            recipe[0] = .{ .effect = self.params.recipe, .strength = self.params.strength };
            settings.passes = if (self.params.recipe != null) recipe else &.{};
        }
    }

    pub fn paramsPending(self: *const ManagedSet) bool {
        return self.trial != null and self.trial.?.payload == null;
    }

    fn reserveParams(self: *ManagedSet, papers: anytype, id: u64, params: RenderParams, fence: anytype) !managed.Status {
        for (papers) |p| {
            // A suspended graph needs a successful resize or replacement first.
            const size = p.pipeline.base_pass.resolution;
            if (p.resizeSuspended() or !std.meta.eql(size, p.renderSize()))
                return .param_resource_limit;
        }
        defer if (self.trial == null) self.targets.clearRetainingCapacity();
        fence.snapshotTargets(self.allocator, &self.targets) catch return .param_resource_limit;
        for (papers, 0..) |p, i| {
            try p.makeCurrent();
            p.pipeline.reserveParams(self.allocator, params) catch {
                for (papers[0..i]) |prepared| {
                    try prepared.makeCurrent();
                    prepared.pipeline.cancelParams(self.allocator);
                }
                return .param_resource_limit;
            };
        }
        self.trial = .{ .id = id, .params = params };
        return .params_prepared;
    }

    fn control(self: *ManagedSet, reader: *managed.Reader, req: managed.Request, papers: anytype, analyzer: *AudioAnalyzer, fence: anytype) !managed.Status {
        if (req.op != .finalize and req.op != .rollback) {
            if (req.id <= self.last_id) return .stale_or_no_trial;
            self.last_id = req.id;
            if (self.trial != null) return .busy;
            const offset: usize = if (req.op == .apply) 0 else RenderParams.size;
            const params = if (offset == 0) self.params else RenderParams.decode(req.source[0..offset], self.audio_enabled) catch return .invalid_params;
            if (req.op == .set_params) return self.reserveParams(papers, req.id, params, fence);
            const source = req.source[offset..];
            var graph: ?bundle.Bundle = if (self.graph != null)
                bundle.parse(self.allocator, source) catch |err| return if (err == error.OutOfMemory) .resource_limit else .invalid_source
            else
                null;
            defer if (graph) |*b| b.deinit();
            if (graph == null and std.mem.indexOfScalar(u8, source, 0) != null) return .invalid_source;
            std.debug.assert(papers.len > 0 and self.targets.items.len == 0);
            defer if (self.trial == null) self.targets.clearRetainingCapacity();
            fence.snapshotTargets(self.allocator, &self.targets) catch |err| {
                if (graph != null) return .resource_limit;
                return err;
            };
            // A shader-only PT1 exchange would reuse the suspended target.
            // Prepare a full replacement with the committed params instead.
            var combined = req.op == .apply_with_params;
            if (self.params_enabled and graph == null) {
                for (papers) |p| if (p.resizeSuspended()) {
                    combined = true;
                    break;
                };
            }
            // A frame cap or occlusion can defer a configure past APPLY.
            // Resolve every destination before allocating any runner. Do not
            // resize the confirmed graph: if preparation fails its next draw
            // detects the size mismatch and handles the resize normally.
            if (graph != null or combined) {
                for (papers) |p| _ = try p.applyConfiguration();
            }
            for (papers) |p| {
                prepare(p, self.slots, source, if (graph) |*b| b else null, params, combined) catch |err| {
                    const status: managed.Status = switch (@as(anyerror, err)) {
                        error.ParamResourceLimit => .param_resource_limit,
                        error.PresentationResourceLimit => .resource_limit,
                        error.ShaderFailedToCompile => .compile_error,
                        error.ProgramFailedToLink => if (graph != null) .compile_error else .link_error,
                        error.FeedbackBudgetExceeded, error.FeedbackTextureTooLarge, error.TargetAllocationFailed, error.FramebufferIncomplete, error.FeedbackMipmapFailed, error.ChannelUploadFailed, error.OutOfMemory => if (graph != null) .resource_limit else return err,
                        else => return err,
                    };
                    // No candidate has been drawn. Only delete in its own context.
                    for (papers) |prepared| try discardSpare(prepared);
                    return status;
                };
            }
            // Move the backing allocation together with its borrowed slices.
            self.trial = .{ .id = req.id, .payload = reader.payload, .source_offset = offset, .graph = graph, .params = params };
            reader.payload = &.{};
            if (graph) |*b| analyzer.requestTexture(b.audio or self.graph.?.audio);
            graph = null;
            for (papers) |p| p.exchange();
            for (papers) |p| {
                if (@hasDecl(@TypeOf(p.*), "drawApplied")) {
                    try p.drawApplied(analyzer.snapshot(), &analyzer.image);
                } else if (p.spare_runner != null) {
                    try p.makeCurrent();
                    try p.drawConfigured(analyzer.snapshot(), &analyzer.image);
                } else try p.drawFrame(analyzer.snapshot(), &analyzer.image);
            }
            return .swapped;
        }
        const trial = self.trial orelse return .stale_or_no_trial;
        if (req.id != trial.id) return .stale_or_no_trial;
        if (trial.payload == null) {
            for (papers) |p| {
                try p.makeCurrent();
                if (req.op == .rollback) {
                    p.pipeline.cancelParams(self.allocator);
                } else {
                    p.pipeline.installParams(self.allocator, trial.params);
                    try p.drawConfigured(analyzer.snapshot(), &analyzer.image);
                }
            }
            return if (req.op == .rollback) .rolled_back else .finalized;
        }
        if (req.op == .finalize) return .finalized;
        for (papers) |p| p.exchange();
        for (papers) |p| {
            p.drawFrame(analyzer.snapshot(), &analyzer.image) catch |err| {
                // A full exchange restores ownership even if the parked
                // runner no longer fits. A configure or replacement can resume it.
                if ((p.spare_runner != null or @hasDecl(@TypeOf(p.*), "drawApplied")) and err == error.ResizeSuspended) continue;
                return err;
            };
        }
        return .rolled_back;
    }

    // Only after the decision fence. No more fallible rendering is allowed
    // between adopting source bytes and replying to the controller.
    fn finish(self: *ManagedSet, papers: anytype, finalized: bool, analyzer: *AudioAnalyzer) !void {
        const trial = &self.trial.?;
        if (trial.payload) |payload| {
            for (papers) |p| try discardSpare(p);
            if (finalized) {
                if (self.graph) |*b| b.deinit();
                self.graph = trial.graph;
                if (self.confirmed) |s| self.allocator.free(s);
                self.confirmed = payload;
                self.source_offset = trial.source_offset;
            } else {
                if (trial.graph) |*b| b.deinit();
                self.allocator.free(payload);
            }
            if (self.graph) |*b| analyzer.requestTexture(b.audio);
        }
        if (finalized) self.params = trial.params;
        self.trial = null;
        self.targets.clearRetainingCapacity();
    }

    pub fn readControl(self: *ManagedSet, reader: *managed.Reader, meter: *managed.Meter, version: managed.Version, papers: anytype, analyzer: *AudioAnalyzer, clock: ?*beat_clock.Receiver, accept: bool, fence: anytype) !enum { keep, eof, lost } {
        switch (try reader.read(self.allocator)) {
            .eof => return .eof,
            .partial => {},
            .meter => |req| {
                defer reader.reset(self.allocator);
                if (!self.ready or !accept) return error.ManagedOutputNotReady;
                try meter.handle(version, req, analyzer);
            },
            .beat_clock => |req| {
                defer reader.reset(self.allocator);
                if (!self.ready or !accept) return error.ManagedOutputNotReady;
                try managed.BeatClockReply.handle(version, req, clock);
            },
            .request => |req| {
                defer reader.reset(self.allocator);
                // HUP can wake the poll even when reading is disabled.
                if (!self.ready or !accept) return error.ManagedOutputNotReady;
                const status = self.control(reader, req, papers, analyzer, fence) catch |err| {
                    if (try fence.lost()) return .lost;
                    return err;
                };
                switch (status) {
                    .swapped, .params_prepared, .rolled_back, .finalized => {
                        if (try fence.lost()) return .lost;
                        if (status == .rolled_back or status == .finalized) try self.finish(papers, status == .finalized, analyzer);
                    },
                    else => {},
                }
                try managed.reply(version, req.id, status);
            },
        }
        return .keep;
    }
};

pub const Targets = std.ArrayListUnmanaged(usize);

fn prepare(self: anytype, cli_channels: channels.Channels, source: []const u8, graph: ?*const bundle.Bundle, params: RenderParams, combined: bool) !void {
    try self.makeCurrent();
    const old = self.pipeline.base_pass;
    const full_runner = graph != null or combined or
        (@hasDecl(@TypeOf(self.*), "preparePresentation") and !std.meta.eql(old.resolution, self.renderSize()));
    const size = if (full_runner) self.renderSize() else old.resolution;
    if (@hasDecl(@TypeOf(self.*), "preparePresentation")) try self.preparePresentation(size);
    if (full_runner) {
        var cfg = if (graph) |b| b.pipeline(size, old.frame_rate) else PipelineConfig.legacy(source, size, old.frame_rate, .{}, .{});
        if (graph == null) cfg.passes[0].channels = cli_channels;
        var candidate = try PipelineRunner.create(self.allocator, cfg, old.opacity, params.gain());
        errdefer candidate.destroy(self.allocator);
        candidate.reserveParams(self.allocator, params) catch |err| {
            if (combined) return error.ParamResourceLimit;
            return err;
        };
        candidate.installParams(self.allocator, params);
        self.spare_runner = candidate;
        return;
    }
    self.spare = try Shader.create(self.allocator, source, old.resolution, old.frame_rate, old.opacity, old.time_modulation, old.visual_modulation, cli_channels, null, .image);
}

fn discardSpare(self: anytype) !void {
    if (@hasDecl(@TypeOf(self.*), "discardPresentation")) try self.discardPresentation();
    if (self.spare_runner) |*runner| {
        try self.makeCurrent();
        runner.destroy(self.allocator);
        self.spare_runner = null;
        return;
    }
    const discard = self.spare orelse return;
    try self.makeCurrent();
    discard.deinit();
    self.allocator.destroy(discard);
    self.spare = null;
}
