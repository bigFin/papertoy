//! Private parent/child pipe protocol. Wire contract: tests/managed-apply.py.
const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;

pub const max_source = 1024 * 1024;
pub const Operation = enum(u8) { apply = 1, finalize = 2, rollback = 3 };
pub const Status = enum(u8) {
    ready = 0x80,
    swapped,
    finalized,
    rolled_back,
    compile_error = 0x90,
    link_error,
    busy,
    stale_or_no_trial,
    invalid_source,
    waiting_for_output,
    resource_limit, // 0x96 is OUTPUT_LOST in PT1 (id 0 only).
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
    header: [16]u8 = undefined,
    used: usize = 0,
    payload: []u8 = &.{},
    payload_used: usize = 0,

    pub fn reset(self: *Reader, allocator: Allocator) void {
        allocator.free(self.payload);
        self.* = .{ .version = self.version };
    }

    fn length(self: *const Reader) !usize {
        if (!std.mem.eql(u8, self.header[0..2], "PT") or self.header[2] != @intFromEnum(self.version)) return error.InvalidControlHeader;
        const op = std.enums.fromInt(Operation, self.header[3]) orelse return error.InvalidControlOperation;
        if (std.mem.readInt(u64, self.header[4..12], .big) == 0) return error.InvalidTransactionId;
        const len = std.mem.readInt(u32, self.header[12..16], .big);
        const cap: usize = if (self.version == .bundle) @import("bundle.zig").max_size else max_source;
        if (len > cap or (op == .apply) != (len != 0)) return error.InvalidControlLength;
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
        std.mem.writeInt(u32, r.header[12..16], 1, .big);
        r.header[3] = 2;
        try std.testing.expectError(error.InvalidControlLength, r.length());
        r.header[2] ^= 3;
        try std.testing.expectError(error.InvalidControlHeader, r.length());
    }
}
