// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const gl = @import("zgl").binding;
const noise = @import("noise.zig");

pub const NoiseKind = noise.NoiseKind;
pub const Wrap = enum { repeat, clamp };
pub const Filter = enum { linear, nearest, mipmap };
pub const ChannelSource = union(enum) { none, noise: NoiseKind };
pub const ChannelSpec = struct {
    source: ChannelSource = .none,
    wrap: Wrap = .repeat,
    filter: Filter = .linear,
    vflip: bool = false,
};
pub const Channels = [4]ChannelSpec;
pub const empty: Channels = @splat(.{});

pub fn hasAny(self: Channels) bool {
    for (self) |spec| if (spec.source != .none) return true;
    return false;
}

pub fn parseChannelArg(text: []const u8) !struct { slot: u2, spec: ChannelSpec } {
    if (text.len < 2 or text[0] < '0' or text[0] > '3' or text[1] != '=') return error.InvalidChannelSlot;
    var parts = std.mem.splitScalar(u8, text[2..], ',');
    const source = parts.next().?;
    const kind: NoiseKind = if (std.mem.eql(u8, source, "noise-rgba-256"))
        .rgba_256
    else if (std.mem.eql(u8, source, "noise-gray-256"))
        .gray_256
    else if (std.mem.eql(u8, source, "noise-rgba-64"))
        .rgba_64
    else
        return error.UnknownChannelSource;
    var spec = ChannelSpec{ .source = .{ .noise = kind } };
    const Option = enum { wrap, filter, vflip };
    var seen = std.EnumSet(Option).initEmpty();
    while (parts.next()) |part| {
        const eq = std.mem.indexOfScalar(u8, part, '=') orelse return error.InvalidChannelOption;
        const key = std.meta.stringToEnum(Option, part[0..eq]) orelse return error.UnknownChannelOption;
        if (seen.contains(key)) return error.DuplicateChannelOption;
        seen.insert(key);
        const value = part[eq + 1 ..];
        switch (key) {
            .wrap => spec.wrap = std.meta.stringToEnum(Wrap, value) orelse return error.InvalidChannelWrap,
            .filter => spec.filter = std.meta.stringToEnum(Filter, value) orelse return error.InvalidChannelFilter,
            .vflip => spec.vflip = if (std.mem.eql(u8, value, "true")) true else if (std.mem.eql(u8, value, "false")) false else return error.InvalidChannelFlip,
        }
    }
    return .{ .slot = @intCast(text[0] - '0'), .spec = spec };
}

pub fn add(slots: *Channels, text: []const u8) !void {
    const arg = try parseChannelArg(text);
    if (slots[arg.slot].source != .none) return error.DuplicateChannelSlot;
    slots[arg.slot] = arg.spec;
}

// All handles belong to the base shader's unshared context. No CPU storage
// survives init, so abandoning the context needs no separate cleanup.
pub const ChannelResources = struct {
    textures: [4]u32 = @splat(0),
    samplers: [4]u32 = @splat(0),
    black: u32 = 0,

    pub fn init(allocator: std.mem.Allocator, slots: Channels, resolution: *[4][4]f32) !?ChannelResources {
        if (!hasAny(slots)) return null;
        var self: ChannelResources = .{};
        errdefer self.deinit();
        gl.activeTexture(gl.TEXTURE0);
        defer gl.bindTexture(gl.TEXTURE_2D, 0);
        gl.genTextures(1, &self.black);
        gl.bindTexture(gl.TEXTURE_2D, self.black);
        gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, &[4]u8{ 0, 0, 0, 255 });
        gl.genSamplers(4, &self.samplers);
        for (slots, 0..) |spec, i| {
            const sampler = self.samplers[i];
            const wrap: i32 = if (spec.wrap == .repeat) gl.REPEAT else gl.CLAMP_TO_EDGE;
            gl.samplerParameteri(sampler, gl.TEXTURE_WRAP_S, wrap);
            gl.samplerParameteri(sampler, gl.TEXTURE_WRAP_T, wrap);
            gl.samplerParameteri(sampler, gl.TEXTURE_MAG_FILTER, if (spec.filter == .nearest) gl.NEAREST else gl.LINEAR);
            gl.samplerParameteri(sampler, gl.TEXTURE_MIN_FILTER, switch (spec.filter) {
                .nearest => gl.NEAREST,
                .linear => gl.LINEAR,
                .mipmap => gl.LINEAR_MIPMAP_LINEAR,
            });
            switch (spec.source) {
                .none => continue,
                .noise => |kind| {
                    const n = kind.side();
                    const bytes = try allocator.alloc(u8, n * n * 4);
                    defer allocator.free(bytes);
                    noise.generate(kind, spec.vflip, bytes);
                    gl.genTextures(1, &self.textures[i]);
                    gl.bindTexture(gl.TEXTURE_2D, self.textures[i]);
                    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, @intCast(n), @intCast(n), 0, gl.RGBA, gl.UNSIGNED_BYTE, bytes.ptr);
                    if (spec.filter == .mipmap) gl.generateMipmap(gl.TEXTURE_2D);
                    resolution[i] = .{ @floatFromInt(n), @floatFromInt(n), 1, 0 };
                },
            }
        }
        if (gl.getError() != gl.NO_ERROR) return error.ChannelUploadFailed;
        return self;
    }

    pub fn bind(self: *const ChannelResources) void {
        for (0..4) |i| {
            gl.activeTexture(gl.TEXTURE0 + @as(u32, @intCast(i)));
            gl.bindTexture(gl.TEXTURE_2D, if (self.textures[i] == 0) self.black else self.textures[i]);
            gl.bindSampler(@intCast(i), self.samplers[i]);
        }
    }

    pub fn unbind() void {
        for (0..4) |i| {
            gl.bindSampler(@intCast(i), 0);
            gl.activeTexture(gl.TEXTURE0 + @as(u32, @intCast(i)));
            gl.bindTexture(gl.TEXTURE_2D, 0);
        }
        gl.activeTexture(gl.TEXTURE0);
    }

    pub fn deinit(self: *ChannelResources) void {
        gl.deleteSamplers(4, &self.samplers);
        gl.deleteTextures(4, &self.textures);
        gl.deleteTextures(1, &self.black);
        self.* = .{};
    }
};

test "channel defaults, independent slots and options" {
    var slots = empty;
    try std.testing.expect(!hasAny(slots));
    try add(&slots, "0=noise-rgba-256");
    try add(&slots, "3=noise-gray-256,vflip=true,wrap=clamp,filter=mipmap");
    try add(&slots, "1=noise-rgba-64,filter=nearest,vflip=false");
    try std.testing.expect(hasAny(slots));
    try std.testing.expectEqual(ChannelSpec{ .source = .{ .noise = .rgba_256 } }, slots[0]);
    try std.testing.expectEqual(ChannelSpec{ .source = .{ .noise = .gray_256 }, .wrap = .clamp, .filter = .mipmap, .vflip = true }, slots[3]);
    try std.testing.expectError(error.DuplicateChannelSlot, add(&slots, "0=noise-rgba-64"));
}

test "reject malformed channel arguments" {
    for ([_][]const u8{
        "",
        "=noise-rgba-64",
        "-1=noise-rgba-64",
        "4=noise-rgba-64",
        "a=noise-rgba-64",
        "01=noise-rgba-64",
        "0noise-rgba-64",
        "0=",
        "0=unknown",
        "0=noise-rgba-64,",
        "0=noise-rgba-64,,wrap=repeat",
        "0=noise-rgba-64,filter=linear,filter=nearest",
        "0=noise-rgba-64,foo=true",
        "0=noise-rgba-64,wrap=",
        "0=noise-rgba-64,filter=bad",
        "0=noise-rgba-64,vflip=1",
        "0=noise-rgba-64,wrap",
    }) |bad| {
        if (parseChannelArg(bad)) |_| return error.ExpectedInvalidChannel else |_| {}
    }
}
