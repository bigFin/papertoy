// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const gl = @import("zgl").binding;
const noise = @import("noise.zig");
const png = @import("image_texture.zig");
const TextureSnapshot = @import("audio_texture.zig").TextureSnapshot;

pub const NoiseKind = noise.NoiseKind;
pub const Wrap = enum { repeat, clamp };
pub const Filter = enum { linear, nearest, mipmap };
pub const BufferId = enum(u2) { A, B, C, D };
pub const ChannelSource = union(enum) {
    none,
    buffer: BufferId,
    audio,
    noise: NoiseKind,
    image: struct {
        path: []const u8,
        decoded: ?png.Image = null,
        flip_on_upload: bool = false,
        shared_with: ?usize = null,
    },
};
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

pub fn hasAudio(self: Channels) bool {
    for (self) |spec| if (spec.source == .audio) return true;
    return false;
}

pub fn parseChannelArg(text: []const u8) !struct { slot: u2, spec: ChannelSpec } {
    if (text.len < 2 or text[0] < '0' or text[0] > '3' or text[1] != '=') return error.InvalidChannelSlot;
    const explicit = std.mem.startsWith(u8, text[2..], "file=");
    const body = if (explicit) text[2 + "file=".len ..] else text[2..];
    // With file= only a comma introducing an option starts the option list.
    var end: usize = 0;
    while (std.mem.indexOfScalarPos(u8, body, end, ',')) |comma| {
        end = comma;
        const tail = body[comma + 1 ..];
        if (!explicit or std.mem.startsWith(u8, tail, "filter=") or std.mem.startsWith(u8, tail, "wrap=") or std.mem.startsWith(u8, tail, "vflip=")) break;
        end += 1;
    } else end = body.len;
    const source = body[0..end];
    if (source.len == 0 or std.mem.indexOfScalar(u8, source, 0) != null) return error.UnknownChannelSource;
    const kind: ChannelSource = if (!explicit and std.mem.startsWith(u8, source, "buffer:"))
        .{ .buffer = std.meta.stringToEnum(BufferId, source[7..]) orelse return error.InvalidBufferId }
    else if (explicit or std.ascii.endsWithIgnoreCase(source, ".png"))
        .{ .image = .{ .path = source } }
    else if (std.mem.eql(u8, source, "audio"))
        .audio
    else if (std.mem.eql(u8, source, "noise-rgba-256"))
        .{ .noise = .rgba_256 }
    else if (std.mem.eql(u8, source, "noise-gray-256"))
        .{ .noise = .gray_256 }
    else if (std.mem.eql(u8, source, "noise-rgba-64"))
        .{ .noise = .rgba_64 }
    else
        return error.UnknownChannelSource;
    var spec = ChannelSpec{ .source = kind, .wrap = if (kind == .audio or kind == .buffer) .clamp else .repeat };
    const Option = enum { wrap, filter, vflip };
    var seen = std.EnumSet(Option).initEmpty();
    var parts = std.mem.splitScalar(u8, body[end..], ',');
    _ = parts.next();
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
    if (kind == .buffer and spec.vflip) return error.BufferFlipUnsupported;
    return .{ .slot = @intCast(text[0] - '0'), .spec = spec };
}

pub fn add(slots: *Channels, text: []const u8) !void {
    const arg = try parseChannelArg(text);
    if (slots[arg.slot].source != .none) return error.DuplicateChannelSlot;
    slots[arg.slot] = arg.spec;
}

const AudioTexture = struct {
    id: u32 = 0,
    mipmap: bool = false,
};

pub fn shareImage(spec: *ChannelSpec, previous: []const ChannelSpec) void {
    const image = &spec.source.image;
    for (previous, 0..) |prev, j| {
        if (prev.source != .image or prev.vflip != spec.vflip or !std.mem.eql(u8, prev.source.image.path, image.path)) continue;
        image.shared_with = j;
        image.decoded = prev.source.image.decoded;
        return;
    }
}

// One owner across all outputs, including outputs connected after startup.
// Paths are borrowed from the CLI arguments or the pipeline file config.
pub const Prepared = struct {
    slots: Channels,
    pub const image_budget = png.budget;

    pub fn init(allocator: std.mem.Allocator, slots: Channels, failed_slot: *usize) !Prepared {
        var remaining: usize = image_budget;
        return initWithinBudget(allocator, slots, failed_slot, &remaining);
    }

    pub fn initWithinBudget(allocator: std.mem.Allocator, slots: Channels, failed_slot: *usize, remaining: *usize) !Prepared {
        var self = Prepared{ .slots = empty };
        errdefer self.deinit(allocator);
        var available = remaining.*;
        for (slots, &self.slots, 0..) |source, *spec, i| {
            spec.* = source;
            if (spec.source != .image) continue;
            const image = &spec.source.image;
            image.* = .{ .path = source.source.image.path };
            shareImage(spec, self.slots[0..i]);
            if (image.shared_with == null) {
                failed_slot.* = i;
                image.decoded = try png.load(allocator, image.path, spec.vflip, available);
                available -= image.decoded.?.pixels.len;
            }
        }
        remaining.* = available;
        return self;
    }

    pub fn deinit(self: *Prepared, allocator: std.mem.Allocator) void {
        for (self.slots) |spec| {
            if (spec.source != .image or spec.source.image.shared_with != null) continue;
            if (spec.source.image.decoded) |image| image.deinit(allocator);
        }
        self.slots = empty;
    }
};

// All handles belong to the base shader's unshared context. CPU image
// storage stays with Prepared, never with the context.
pub const ChannelResources = struct {
    // The first four names are owned; the last four borrow graph targets.
    textures: [8]u32 = @splat(0),
    texture_slots: [4]u3 = .{ 0, 1, 2, 3 },
    samplers: [4]u32 = @splat(0),
    black: u32 = 0,
    // Index 0 is normal, 1 is flipped. Slots borrow the orientation's texture.
    audio: [2]AudioTexture = @splat(.{}),
    audio_slots: [4]?u1 = @splat(null),
    audio_generation: u64 = 0,

    fn assignAudio(self: *ChannelResources, i: usize, spec: ChannelSpec) *AudioTexture {
        const orientation = @intFromBool(spec.vflip);
        self.audio_slots[i] = orientation;
        const texture = &self.audio[orientation];
        texture.mipmap = texture.mipmap or spec.filter == .mipmap;
        return texture;
    }

    pub fn init(allocator: std.mem.Allocator, slots: Channels, resolution: *[4][4]f32) !?ChannelResources {
        if (!hasAny(slots)) return null;
        var self: ChannelResources = .{};
        errdefer self.deinit();
        gl.activeTexture(gl.TEXTURE0);
        gl.pixelStorei(gl.UNPACK_ALIGNMENT, 4);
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
                .buffer => self.texture_slots[i] = @intCast(4 + i),
                .audio => {
                    const texture = self.assignAudio(i, spec);
                    if (texture.id == 0) {
                        gl.genTextures(1, &texture.id);
                        gl.bindTexture(gl.TEXTURE_2D, texture.id);
                        // Each R8 row is 512 bytes, aligned for every GL unpack alignment.
                        gl.texImage2D(gl.TEXTURE_2D, 0, gl.R8, 512, 2, 0, gl.RED, gl.UNSIGNED_BYTE, &@as([1024]u8, @splat(0)));
                    }
                    resolution[i] = .{ 512, 2, 1, 0 };
                },
                .image => |ref| {
                    const image = ref.decoded orelse return error.ChannelUploadFailed;
                    const index = ref.shared_with orelse i;
                    self.texture_slots[i] = @intCast(index);
                    const id = &self.textures[index];
                    if (index == i) gl.genTextures(1, id);
                    gl.bindTexture(gl.TEXTURE_2D, id.*);
                    if (index == i) {
                        const flipped = if (ref.flip_on_upload) try image.flipRows(allocator) else null;
                        defer if (flipped) |pixels| allocator.free(pixels);
                        gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, @intCast(image.width), @intCast(image.height), 0, gl.RGBA, gl.UNSIGNED_BYTE, (flipped orelse image.pixels).ptr);
                    }
                    if (spec.filter == .mipmap) gl.generateMipmap(gl.TEXTURE_2D);
                    resolution[i] = .{ @floatFromInt(image.width), @floatFromInt(image.height), 1, 0 };
                },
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
        for (self.audio) |texture| {
            if (!texture.mipmap) continue;
            gl.bindTexture(gl.TEXTURE_2D, texture.id);
            gl.generateMipmap(gl.TEXTURE_2D);
        }
        if (gl.getError() != gl.NO_ERROR) return error.ChannelUploadFailed;
        return self;
    }

    pub fn updateAudio(self: *ChannelResources, image: *const TextureSnapshot, times: *[4][4]f32) void {
        if (image.generation == self.audio_generation or (self.audio[0].id == 0 and self.audio[1].id == 0)) return;
        gl.activeTexture(gl.TEXTURE0);
        for (self.audio, 0..) |texture, orientation| {
            if (texture.id == 0) continue;
            gl.bindTexture(gl.TEXTURE_2D, texture.id);
            var flipped: [1024]u8 = undefined;
            if (orientation == 1) {
                @memcpy(flipped[0..512], image.pixels[512..]);
                @memcpy(flipped[512..], image.pixels[0..512]);
            }
            gl.texSubImage2D(gl.TEXTURE_2D, 0, 0, 0, 512, 2, gl.RED, gl.UNSIGNED_BYTE, if (orientation == 1) &flipped else &image.pixels);
            if (texture.mipmap) gl.generateMipmap(gl.TEXTURE_2D);
        }
        const seconds = if (image.available) @as(f32, @floatFromInt(image.capture_frames)) / @as(f32, @floatFromInt(image.sample_rate)) else 0;
        for (self.audio_slots, times) |slot, *time| {
            if (slot != null) time.* = .{ seconds, 0, 0, 0 };
        }
        self.audio_generation = image.generation;
    }

    pub fn bind(self: *const ChannelResources) void {
        for (0..4) |i| {
            gl.activeTexture(gl.TEXTURE0 + @as(u32, @intCast(i)));
            const id = if (self.audio_slots[i]) |orientation| self.audio[orientation].id else self.textures[self.texture_slots[i]];
            gl.bindTexture(gl.TEXTURE_2D, if (id == 0) self.black else id);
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
        for (&self.audio) |*texture| {
            if (texture.id != 0) gl.deleteTextures(1, &texture.id);
        }
        gl.deleteTextures(1, &self.black);
        self.* = .{};
    }
};

test "live buffer slots require uppercase ids and cannot flip" {
    const a = (try parseChannelArg("0=buffer:A")).spec;
    try std.testing.expectEqual(ChannelSpec{ .source = .{ .buffer = .A }, .wrap = .clamp }, a);
    const d = (try parseChannelArg("2=buffer:D,wrap=repeat,filter=mipmap")).spec;
    try std.testing.expect(d.source.buffer == .D and d.wrap == .repeat and d.filter == .mipmap);
    try std.testing.expectError(error.InvalidBufferId, parseChannelArg("0=buffer:a"));
    try std.testing.expectError(error.BufferFlipUnsupported, parseChannelArg("1=buffer:A,vflip=true"));
}

test "PNG slots distinguish sampler options and explicit filenames with commas" {
    var slots = empty;
    try add(&slots, "0=file=my,tex.png,filter=nearest");
    try add(&slots, "1=file=my,tex.png,wrap=clamp,filter=linear,vflip=true");
    try add(&slots, "2=a.PNG");
    try add(&slots, "3=file=audio");
    try std.testing.expectEqualStrings("audio", slots[3].source.image.path);
    try std.testing.expectEqualStrings("my,tex.png", slots[0].source.image.path);
    try std.testing.expectEqualStrings(slots[0].source.image.path, slots[1].source.image.path);
    try std.testing.expect(slots[0].filter == .nearest and slots[0].wrap == .repeat and !slots[0].vflip);
    try std.testing.expect(slots[1].filter == .linear and slots[1].wrap == .clamp and slots[1].vflip);
    try std.testing.expect(slots[2].filter == .linear and slots[2].wrap == .repeat and !slots[2].vflip);
}

test "PNG preparation shares by orientation and cleans up after a later slot fails" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(a, ".");
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "test.png" });
    defer a.free(path);
    const missing = try std.fs.path.join(a, &.{ dir, "missing.png" });
    defer a.free(missing);
    var buf: [128]u8 = undefined;
    const gray = try std.fmt.hexToBytes(&buf, "89504e470d0a1a0a0000000d49484452000000010000000108000000003a7e9b550000000a49444154789c63300300003800370ba8cab70000000049454e44ae426082");
    try tmp.dir.writeFile(.{ .sub_path = "test.png", .data = gray });
    var slots = empty;
    for (&slots) |*spec| spec.source = .{ .image = .{ .path = path } };
    slots[0].filter = .nearest;
    slots[1].wrap = .clamp;
    slots[1].vflip = true;
    slots[2].filter = .mipmap;
    slots[3].source.image.path = missing;
    var failed: usize = undefined;
    try std.testing.expectError(error.FileNotFound, Prepared.init(a, slots, &failed));
    try std.testing.expectEqual(3, failed);
    slots[3] = .{};
    var ready = try Prepared.init(a, slots, &failed);
    defer ready.deinit(a);
    const first = ready.slots[0].source.image.decoded.?.pixels;
    try std.testing.expect(first.ptr != ready.slots[1].source.image.decoded.?.pixels.ptr);
    try std.testing.expect(first.ptr == ready.slots[2].source.image.decoded.?.pixels.ptr);
    try std.testing.expectEqual(0, ready.slots[2].source.image.shared_with.?);
}

test "audio slots have independent samplers" {
    var slots = empty;
    try add(&slots, "0=audio");
    try std.testing.expectEqual(ChannelSpec{ .source = .audio, .wrap = .clamp }, slots[0]);
    try add(&slots, "2=audio,wrap=repeat,filter=nearest");
    try std.testing.expectEqual(ChannelSpec{ .source = .audio, .filter = .nearest }, slots[2]);
}

test "normal and flipped slots share only their own orientation's texture and mipmaps" {
    var slots = empty;
    try add(&slots, "0=audio");
    try add(&slots, "1=audio,vflip=true");
    try add(&slots, "2=audio,vflip=true,filter=mipmap");
    try add(&slots, "3=audio,filter=nearest");
    var resources: ChannelResources = .{};
    const normal = resources.assignAudio(0, slots[0]);
    const flipped = resources.assignAudio(1, slots[1]);
    try std.testing.expect(normal != flipped);
    try std.testing.expect(resources.assignAudio(2, slots[2]) == flipped);
    try std.testing.expect(resources.assignAudio(3, slots[3]) == normal);
    try std.testing.expect(!normal.mipmap and flipped.mipmap);
    try std.testing.expectEqualDeep([4]?u1{ 0, 1, 1, 0 }, resources.audio_slots);
}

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
        "0=file=",
        "0=file=,filter=linear",
        "0=tex.png,filter=bogus",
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
