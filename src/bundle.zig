// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const ch = @import("channels.zig");
const config = @import("pipeline_config.zig");
const shader = @import("shader.zig");

pub const max_size = 80 * 1024 * 1024;
const max_manifest = 2 * 1024 * 1024;
const max_source = 1024 * 1024;
const max_payload = 64 * 1024 * 1024;
const invalid = error.InvalidBundle;

// std.json normally accepts quoted numbers and arrays of bytes as strings.
// Check wire types first, and bound array growth during (not after) parsing.
const Text = struct {
    value: []const u8,
    pub fn jsonParse(a: Allocator, s: anytype, o: json.ParseOptions) !Text {
        if (try s.peekNextTokenType() != .string) return error.UnexpectedToken;
        return .{ .value = try json.innerParse([]const u8, a, s, o) };
    }
};

const Number = struct {
    value: u64,
    pub fn jsonParse(_: Allocator, s: anytype, _: json.ParseOptions) !Number {
        const token = try s.next();
        if (token != .number or !std.ascii.isDigit(token.number[0])) return error.UnexpectedToken;
        return .{ .value = std.fmt.parseInt(u64, token.number, 10) catch return error.UnexpectedToken };
    }
};

fn List(comptime T: type, comptime limit: usize) type {
    return struct {
        items: []const T = &.{},
        pub fn jsonParse(a: Allocator, s: anytype, o: json.ParseOptions) json.ParseError(@TypeOf(s.*))!@This() {
            if (try s.next() != .array_begin) return error.UnexpectedToken;
            var items: std.ArrayList(T) = .empty;
            while (try s.peekNextTokenType() != .array_end) {
                if (items.items.len == limit) return error.UnexpectedToken;
                try items.append(a, try json.innerParse(T, a, s, o));
            }
            _ = try s.next();
            return .{ .items = items.items };
        }
    };
}

const Wrap = struct {
    value: ?ch.Wrap = null,
    pub fn jsonParse(a: Allocator, s: anytype, o: json.ParseOptions) !Wrap {
        const text = try Text.jsonParse(a, s, o);
        return .{ .value = std.meta.stringToEnum(ch.Wrap, text.value) orelse return error.UnexpectedToken };
    }
};

const Channel = struct {
    slot: Number,
    source: Text,
    filter: Text = .{ .value = "linear" },
    wrap: Wrap = .{},
    vflip: bool = false,
};
const Asset = struct { id: Text, width: Number, height: Number, format: Text, offset: Number, length: Number };
const Manifest = struct {
    version: Number,
    common: ?Text = null,
    image: struct { source: Text, channels: List(Channel, 4) },
    buffers: List(struct { id: Text, source: Text, channels: List(Channel, 4) }, 4) = .{},
    assets: List(Asset, 8) = .{},
};

fn checkSource(text: []const u8, remaining: *usize) !void {
    if (text.len == 0 or text.len > remaining.* or std.mem.indexOfScalar(u8, text, 0) != null) return invalid;
    remaining.* -= text.len;
}

fn checkAssets(assets: []const Asset, size: usize) !void {
    var total: u64 = 0;
    for (assets, 0..) |v, i| {
        const id = v.id.value;
        if (id.len == 0 or id.len > 64 or !std.mem.eql(u8, v.format.value, "rgba8")) return invalid;
        for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return invalid;
        const w = v.width.value;
        const h = v.height.value;
        if (w == 0 or h == 0 or w > 4096 or h > 4096) return invalid;
        const len = v.length.value;
        const start = v.offset.value;
        // The axis checks bound the product to 2^26. Subtract before adding.
        if (len != w * h * 4 or start > size or len > size - start or len > max_payload - total) return invalid;
        total += len;
        for (assets[0..i]) |prev| {
            if (std.mem.eql(u8, prev.id.value, id)) return invalid;
            if (start < prev.offset.value + prev.length.value and prev.offset.value < start + len) return invalid;
        }
    }
    if (total != size) return invalid;
}

fn resolve(list: []const Channel, buffers: *const config.Buffers, assets: []const Asset, data: []const u8) !ch.Channels {
    var slots = ch.empty;
    for (list) |entry| {
        if (entry.slot.value > 3) return invalid;
        const slot: usize = @intCast(entry.slot.value);
        if (slots[slot].source != .none) return invalid;
        const name = entry.source.value;
        var spec = ch.ChannelSpec{ .vflip = entry.vflip };
        if (std.mem.startsWith(u8, name, "asset:")) {
            for (assets) |asset| {
                if (!std.mem.eql(u8, asset.id.value, name[6..])) continue;
                const start: usize = @intCast(asset.offset.value);
                spec.source = .{ .image = .{ .path = asset.id.value, .decoded = .{
                    .width = @intCast(asset.width.value),
                    .height = @intCast(asset.height.value),
                    .pixels = data[start..][0..@intCast(asset.length.value)],
                }, .flip_on_upload = entry.vflip } };
                break;
            } else return invalid;
        } else if (std.mem.startsWith(u8, name, "buffer:")) {
            const id = std.meta.stringToEnum(ch.BufferId, name[7..]) orelse return invalid;
            if (buffers[@intFromEnum(id)] == null or entry.vflip) return invalid;
            spec.source = .{ .buffer = id };
        } else if (std.mem.eql(u8, name, "audio")) {
            spec.source = .audio;
        } else if (std.mem.eql(u8, name, "noise-rgba-256")) {
            spec.source = .{ .noise = .rgba_256 };
        } else if (std.mem.eql(u8, name, "noise-gray-256")) {
            spec.source = .{ .noise = .gray_256 };
        } else if (std.mem.eql(u8, name, "noise-rgba-64")) {
            spec.source = .{ .noise = .rgba_64 };
        } else return invalid;
        spec.filter = std.meta.stringToEnum(ch.Filter, entry.filter.value) orelse return invalid;
        spec.wrap = entry.wrap.value orelse if (spec.source == .buffer or spec.source == .audio) .clamp else .repeat;
        slots[slot] = spec;
    }
    // Manifest order need not match texture creation order.
    for (&slots, 0..) |*spec, i| if (spec.source == .image) ch.shareImage(spec, slots[0..i]);
    return slots;
}

/// Borrows the immutable wire bytes until deinit. Never owns files or GL objects.
pub const Bundle = struct {
    parsed: json.Parsed(Manifest),
    buffers: config.Buffers = @splat(null),
    slots: ch.Channels = ch.empty,
    common: ?[]const u8 = null,
    image: []const u8,
    audio: bool = false,

    pub fn deinit(self: *Bundle) void {
        self.parsed.deinit();
    }

    pub fn definitions(self: *const Bundle) ?*const config.Buffers {
        return if (self.parsed.value.buffers.items.len == 0) null else &self.buffers;
    }

    pub fn pipeline(self: *const Bundle, size: shader.Resolution, rate: u32) config.PipelineConfig {
        var result = config.PipelineConfig.legacy(self.image, size, rate, .{}, .{});
        result.passes[0].channels = self.slots;
        result.common_source = self.common;
        result.buffers = self.definitions();
        return result;
    }
};

pub fn readFile(a: Allocator, path: []const u8) ![]u8 {
    const file = std.fs.File{ .handle = try std.posix.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true }, 0) };
    defer file.close();
    const stat = try file.stat();
    if (stat.kind != .file or stat.size > max_size or stat.size < 12) return invalid;
    const bytes = try a.alloc(u8, @intCast(stat.size));
    errdefer a.free(bytes);
    var extra: [1]u8 = undefined;
    if (try file.readAll(bytes) != bytes.len or try file.read(&extra) != 0) return invalid;
    return bytes;
}

pub fn parse(a: Allocator, bytes: []const u8) !Bundle {
    if (bytes.len > max_size or bytes.len < 12 or !std.mem.eql(u8, bytes[0..8], "PTBND001")) return invalid;
    const n = std.mem.readInt(u32, bytes[8..12], .big);
    if (n == 0 or n > max_manifest or n > bytes.len - 12) return invalid;
    const data = bytes[12 + n ..];
    if (data.len > max_payload) return invalid;
    const parsed = json.parseFromSlice(Manifest, a, bytes[12..][0..n], .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return invalid,
    };
    errdefer parsed.deinit();
    const m = parsed.value;
    if (m.version.value != 1) return invalid;
    try checkAssets(m.assets.items, data.len);
    var result = Bundle{ .parsed = parsed, .image = m.image.source.value };
    var remaining: usize = max_source;
    if (m.common) |text| if (text.value.len != 0) {
        try checkSource(text.value, &remaining);
        result.common = text.value;
    };
    try checkSource(result.image, &remaining);
    for (m.buffers.items) |b| {
        try checkSource(b.source.value, &remaining);
        const id = std.meta.stringToEnum(ch.BufferId, b.id.value) orelse return invalid;
        const dest = &result.buffers[@intFromEnum(id)];
        if (dest.* != null) return invalid;
        dest.* = .{ .path = b.id.value, .source = b.source.value };
    }
    result.slots = try resolve(m.image.channels.items, &result.buffers, m.assets.items, data);
    result.audio = ch.hasAudio(result.slots);
    for (m.buffers.items) |b| {
        const dest = &result.buffers[b.id.value[0] - 'A'].?;
        dest.channels = try resolve(b.channels.items, &result.buffers, m.assets.items, data);
        result.audio = result.audio or ch.hasAudio(dest.channels);
    }
    return result;
}

const simple = "{\"version\":1,\"image\":{\"source\":\"x\",\"channels\":[]}";
const asset_a = "{\"id\":\"a\",\"width\":1,\"height\":1,\"format\":\"rgba8\",\"offset\":0,\"length\":4}";
const buffer_a = "{\"id\":\"A\",\"source\":\"a\",\"channels\":[]}";

fn fixture(manifest: []const u8, data: []const u8) ![]u8 {
    const bytes = try std.mem.concat(std.testing.allocator, u8, &.{ "PTBND001....", manifest, data });
    std.mem.writeInt(u32, bytes[8..12], @intCast(manifest.len), .big);
    return bytes;
}

fn reject(manifest: []const u8, data: []const u8) !void {
    const bytes = try fixture(manifest, data);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectError(invalid, parse(std.testing.allocator, bytes));
}

test "validated graph borrows raw pixels, shares orientations, and resolves forward references" {
    const bytes = try fixture(
        \\{"version":1,"common":"c","image":{"source":"i","channels":[
        \\{"slot":3,"source":"asset:a","filter":"mipmap"},{"slot":0,"source":"asset:a"},
        \\{"slot":1,"source":"asset:a","vflip":true},{"slot":2,"source":"buffer:A"}]},
        \\"buffers":[{"id":"A","source":"a","channels":[{"slot":0,"source":"buffer:D"}]},
        \\{"id":"B","source":"b","channels":[{"slot":0,"source":"noise-gray-256"}]},
        \\{"id":"C","source":"c","channels":[{"slot":1,"source":"audio"}]},
        \\{"id":"D","source":"d","channels":[]}],"assets":[
    ++ asset_a ++ "]}", "\x00abc");
    defer std.testing.allocator.free(bytes);
    var b = try parse(std.testing.allocator, bytes);
    defer b.deinit();
    try std.testing.expect(b.audio and b.slots[2].wrap == .clamp and b.slots[3].filter == .mipmap);
    try std.testing.expect(b.slots[3].source.image.shared_with == 0);
    try std.testing.expect(b.slots[1].source.image.shared_with == null);
    try std.testing.expect(b.slots[0].source.image.decoded.?.pixels.ptr == bytes[bytes.len - 4 ..].ptr);
}

test "strict manifest types, keys, references and source strings" {
    for ([_][]const u8{
        "",                                                                                                                             simple ++ ",\"unknown\":1}",                                        simple ++ ",\"version\":1}",
        "{\"version\":2,\"image\":{\"source\":\"i\",\"channels\":[]}}",                                                                 "{\"version\":\"1\",\"image\":{\"source\":\"i\",\"channels\":[]}}", "{\"version\":1,\"image\":{\"source\":[97],\"channels\":[]}}",
        "{\"version\":1,\"image\":{\"source\":\"\",\"channels\":[]}}",                                                                  simple ++ ",\"common\":\"\\u0000\"}",                               simple ++ ",\"buffers\":[" ++ buffer_a ++ "," ++ buffer_a ++ "]}",
        simple ++ ",\"buffers\":[{\"id\":\"A\",\"source\":\"b\",\"channels\":[{\"slot\":0,\"source\":\"buffer:A\",\"vflip\":true}]}]}",
    }) |m| try reject(m, "");
    for ([_][]const u8{
        "{\"slot\":0,\"source\":\"audio\"},{\"slot\":0,\"source\":\"audio\"}",
        "{\"slot\":0,\"source\":\"buffer:B\"}",
        "{\"slot\":1,\"source\":\"asset:a\"}",
        "{\"slot\":4,\"source\":\"audio\"}",
        "{\"slot\":1,\"source\":\"file=x.png\"}",
        "{\"slot\":0,\"source\":\"audio\",\"wrap\":null}",
        "{\"slot\":0,\"source\":\"audio\",\"vflip\":1}",
    }) |slots| {
        const m = try std.mem.concat(std.testing.allocator, u8, &.{ "{\"version\":1,\"image\":{\"source\":\"x\",\"channels\":[", slots, "]}}" });
        defer std.testing.allocator.free(m);
        try reject(m, "");
    }
}

test "asset ids, dimensions, lengths, overlap, range overflow and exact coverage" {
    const m = simple ++ ",\"assets\":[" ++ asset_a ++ ",{\"id\":\"b\",\"width\":1,\"height\":1,\"format\":\"rgba8\",\"offset\":4,\"length\":4}]}";
    for ([_][2][]const u8{
        .{ "\"b\"", "\"../foo\"" },       .{ "\"b\"", "\"a\"" },                              .{ "rgba8", "rgb8" },
        .{ "width\":1", "width\":4097" }, .{ "height\":1", "height\":0" },                    .{ "length\":4", "length\":5" },
        .{ "offset\":4", "offset\":3" },  .{ "offset\":4", "offset\":18446744073709551615" },
    }) |pair| {
        const bad = try std.mem.replaceOwned(u8, std.testing.allocator, m, pair[0], pair[1]);
        defer std.testing.allocator.free(bad);
        try reject(bad, "12345678");
    }
    try reject(m, "1234567");
    try reject(m, "123456789");
}

test "header, manifest, aggregate GLSL, payload and total caps" {
    const a = std.testing.allocator;
    const bytes = try a.alloc(u8, max_size + 1);
    defer a.free(bytes);
    @memcpy(bytes[0..12], "PTBND000....");
    std.mem.writeInt(u32, bytes[8..12], 1, .big);
    bytes[12] = ' ';
    try std.testing.expectError(invalid, parse(a, bytes[0..13]));
    bytes[7] = '1';
    try std.testing.expectError(invalid, parse(a, bytes));
    try std.testing.expectError(invalid, parse(a, bytes[0 .. 13 + max_payload + 1]));
    std.mem.writeInt(u32, bytes[8..12], max_manifest + 1, .big);
    try std.testing.expectError(invalid, parse(a, bytes[0 .. 13 + max_manifest]));
    @memset(bytes[0..max_source], 'x');
    const m = try std.mem.concat(a, u8, &.{ simple ++ ",\"common\":\"", bytes[0..max_source], "\"}" });
    defer a.free(m);
    try reject(m, "");
}
