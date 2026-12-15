//! Private parent/child pipe protocol. Wire contract: tests/managed-apply.py.
const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;
const shader = @import("shader.zig");
const Effect = @import("effects.zig").PostProcessEffect;

/// Render-only state. Neither capture policy nor channel bindings are mutable
/// through this record. Keep CLI precision until a wire record replaces it.
pub const RenderParams = struct {
    brightness: u8 = 100,
    time: shader.TimeModulation = .{},
    visual: shader.VisualModulation = .{},
    recipe: ?Effect = null,
    strength: f32 = 1,

    pub const size = 12;
    const styles = [_]shader.VisualStyle{ .blend, .pulse, .drift, .strobe, .heat };
    const recipes = [_]?Effect{ null, .glow_grade, .pulse_zoom, .heat_shift, .impact_flash, .shock_ring };

    pub fn gain(self: RenderParams) f32 {
        return percent(self.brightness);
    }

    fn percent(n: u16) f32 {
        return @as(f32, @floatFromInt(n)) / 100;
    }

    pub fn decode(bytes: []const u8, audio_enabled: bool) !RenderParams {
        if (bytes.len != size or bytes[0] != 1 or bytes[1] > 100 or bytes[2] > 3 or
            bytes[3] >= styles.len or bytes[4] >= recipes.len or bytes[5] > 100 or
            bytes[10] != 0 or bytes[11] != 0) return error.InvalidParams;
        if (!audio_enabled and (bytes[2] != 0 or bytes[4] != 0)) return error.InvalidParams;
        const time = std.mem.readInt(u16, bytes[6..8], .big);
        const visual = std.mem.readInt(u16, bytes[8..10], .big);
        if (time > 1000 or visual > 1000) return error.InvalidParams;
        return .{
            .brightness = bytes[1],
            .time = .{ .enabled = bytes[2] & 1 != 0, .strength = percent(time) },
            .visual = .{ .enabled = bytes[2] & 2 != 0, .strength = percent(visual), .style = styles[bytes[3]] },
            .recipe = recipes[bytes[4]],
            .strength = percent(bytes[5]),
        };
    }

    pub fn encode(self: RenderParams) [size]u8 {
        var bytes = [_]u8{0} ** size;
        bytes[0] = 1;
        bytes[1] = self.brightness;
        bytes[2] = @intFromBool(self.time.enabled);
        if (self.visual.enabled) bytes[2] |= 2;
        bytes[3] = @intCast(std.mem.indexOfScalar(shader.VisualStyle, &styles, self.visual.style).?);
        bytes[4] = @intCast(std.mem.indexOfScalar(?Effect, &recipes, self.recipe).?);
        bytes[5] = @intFromFloat(@round(self.strength * 100));
        std.mem.writeInt(u16, bytes[6..8], @intFromFloat(@round(self.time.strength * 100)), .big);
        std.mem.writeInt(u16, bytes[8..10], @intFromFloat(@round(self.visual.strength * 100)), .big);
        return bytes;
    }
};

test "render parameter wire order is independent of shader enums" {
    for ([_]?Effect{ null, .glow_grade, .pulse_zoom, .heat_shift, .impact_flash, .shock_ring }, 0..) |recipe, r| {
        for ([_]shader.VisualStyle{ .blend, .pulse, .drift, .strobe, .heat }, 0..) |style, s| {
            const record = [_]u8{ 1, 78, 3, @intCast(s), @intCast(r), 33, 0, 135, 3, 232, 0, 0 };
            const params = try RenderParams.decode(&record, true);
            try std.testing.expectEqual(recipe, params.recipe);
            try std.testing.expectEqual(style, params.visual.style);
            try std.testing.expect(params.time.enabled and params.visual.enabled);
            try std.testing.expectEqual(@as(f32, 1.35), params.time.strength);
            try std.testing.expectEqual(@as(f32, 10), params.visual.strength);
            try std.testing.expectEqual(record, params.encode());
        }
    }
}

test "reject malformed params and audio requests without capture" {
    const valid = [_]u8{ 1, 100, 0, 4, 0, 100, 3, 232, 3, 232, 0, 0 };
    _ = try RenderParams.decode(&valid, false);
    try std.testing.expectError(error.InvalidParams, RenderParams.decode(valid[0..11], true));
    for ([_]u8{ 2, 101, 4, 5, 6, 101, 4, 233, 4, 233, 1, 1 }, 0..) |bad, i| {
        var bytes = valid;
        bytes[i] = bad;
        try std.testing.expectError(error.InvalidParams, RenderParams.decode(&bytes, true));
    }
    for ([_]usize{ 2, 4 }) |i| {
        var bytes = valid;
        bytes[i] = 1;
        try std.testing.expectError(error.InvalidParams, RenderParams.decode(&bytes, false));
    }
}

pub const max_source = 1024 * 1024;
pub const Operation = enum(u8) { apply = 1, finalize = 2, rollback = 3, set_params = 4, apply_with_params = 5 };
pub const Status = enum(u8) {
    ready = 0x80,
    swapped,
    finalized,
    rolled_back,
    ready_params = 0x84,
    params_prepared = 0x85,
    compile_error = 0x90,
    link_error,
    busy,
    stale_or_no_trial,
    invalid_source,
    waiting_for_output,
    resource_limit, // 0x96 is OUTPUT_LOST in PT1 (id 0 only).
    invalid_params = 0x97,
    param_resource_limit = 0x98,
};

pub const Version = enum(u8) { glsl = 1, bundle = 2 };

pub fn lostOutput(version: Version) !u8 {
    try reply(version, 0, if (version == .bundle) .waiting_for_output else .resource_limit);
    return 3;
}

pub fn validatePipes() !void {
    for ([_]posix.fd_t{ posix.STDIN_FILENO, posix.STDOUT_FILENO }) |fd| {
        if (!posix.S.ISFIFO((try posix.fstat(fd)).mode)) return error.ExpectedControlPipes;
    }
    // A parent that stops reading cannot freeze the Wayland loop. Each reply
    // fits within PIPE_BUF, so write it atomically or fail the session.
    const flags = try posix.fcntl(posix.STDOUT_FILENO, posix.F.GETFL, 0);
    _ = try posix.fcntl(posix.STDOUT_FILENO, posix.F.SETFL, flags | (@as(usize, 1) << @bitOffsetOf(posix.O, "NONBLOCK")));
}

pub fn reply(version: Version, id: u64, status: Status) !void {
    var h = [_]u8{0} ** 16;
    h[0..3].* = .{ 'P', 'T', @intFromEnum(version) };
    h[3] = @intFromEnum(status);
    std.mem.writeInt(u64, h[4..12], id, .big);
    if (try posix.write(posix.STDOUT_FILENO, &h) != h.len) return error.ShortControlWrite;
}

pub const Request = struct { op: Operation, id: u64, source: []const u8 };
pub const Input = union(enum) { partial, eof, request: Request };

pub const Reader = struct {
    version: Version = .glsl,
    params: bool = false,
    header: [16]u8 = undefined,
    used: usize = 0,
    payload: []u8 = &.{},
    payload_used: usize = 0,

    pub fn reset(self: *Reader, allocator: Allocator) void {
        allocator.free(self.payload);
        self.* = .{ .version = self.version, .params = self.params };
    }

    fn length(self: *const Reader) !usize {
        if (!std.mem.eql(u8, self.header[0..2], "PT") or self.header[2] != @intFromEnum(self.version)) return error.InvalidControlHeader;
        const op = std.enums.fromInt(Operation, self.header[3]) orelse return error.InvalidControlOperation;
        if (!self.params and (op == .set_params or op == .apply_with_params)) return error.InvalidControlOperation;
        if (std.mem.readInt(u64, self.header[4..12], .big) == 0) return error.InvalidTransactionId;
        const len = std.mem.readInt(u32, self.header[12..16], .big);
        const cap: usize = if (self.version == .bundle) @import("bundle.zig").max_size else max_source;
        const valid = switch (op) {
            .apply => len > 0 and len <= cap,
            .finalize, .rollback => len == 0,
            .set_params => len == RenderParams.size,
            .apply_with_params => len > RenderParams.size and len <= cap + RenderParams.size,
        };
        if (!valid) return error.InvalidControlLength;
        return len;
    }

    /// Exactly one read per poll notification: neither a partial header nor a
    /// partially written shader can block a frame. Request borrows until reset.
    pub fn read(self: *Reader, allocator: Allocator) !Input {
        const dst = if (self.used < self.header.len) self.header[self.used..] else self.payload[self.payload_used..];
        const n = try posix.read(posix.STDIN_FILENO, dst);
        if (n == 0) return if (self.used == 0) .eof else error.TruncatedControlRecord;
        if (self.used < self.header.len) {
            self.used += n;
            if (self.used != self.header.len) return .partial;
            self.payload = try allocator.alloc(u8, try self.length());
        } else self.payload_used += n;
        if (self.payload_used < self.payload.len) return .partial;
        return .{ .request = .{ .op = @enumFromInt(self.header[3]), .id = std.mem.readInt(u64, self.header[4..12], .big), .source = self.payload } };
    }
};

test "session version fixes header and APPLY cap" {
    for ([_]Version{ .glsl, .bundle }, [_]u32{ max_source, 80 * 1024 * 1024 }) |version, cap| {
        var r = Reader{ .version = version, .header = "PT\x01\x01\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00".* };
        r.header[2] = @intFromEnum(version);
        std.mem.writeInt(u32, r.header[12..16], cap, .big);
        try std.testing.expectEqual(cap, try r.length());
        std.mem.writeInt(u32, r.header[12..16], cap + 1, .big);
        try std.testing.expectError(error.InvalidControlLength, r.length());
        r.header[3] = 5;
        try std.testing.expectError(error.InvalidControlOperation, r.length());
        r.params = true;
        std.mem.writeInt(u32, r.header[12..16], cap + 12, .big);
        try std.testing.expectEqual(cap + 12, try r.length());
        std.mem.writeInt(u32, r.header[12..16], cap + 13, .big);
        try std.testing.expectError(error.InvalidControlLength, r.length());
        std.mem.writeInt(u32, r.header[12..16], 12, .big);
        try std.testing.expectError(error.InvalidControlLength, r.length());
        r.header[3] = 4;
        try std.testing.expectEqual(12, try r.length());
        std.mem.writeInt(u32, r.header[12..16], 1, .big);
        try std.testing.expectError(error.InvalidControlLength, r.length());
        r.header[3] = 2;
        try std.testing.expectError(error.InvalidControlLength, r.length());
        r.header[2] ^= 3;
        try std.testing.expectError(error.InvalidControlHeader, r.length());
    }
}
