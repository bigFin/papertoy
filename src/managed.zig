//! Private parent/child pipe protocol. Wire contract: tests/managed-apply.py.
const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;
const audio = @import("audio.zig");
const beat_clock = @import("beat_clock.zig");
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
    pub const styles = [_]shader.VisualStyle{ .blend, .pulse, .drift, .strobe, .heat, .aurora, .liquid, .prism, .vortex };
    pub const recipes = [_]?Effect{ null, .glow_grade, .pulse_zoom, .heat_shift, .impact_flash, .shock_ring, .prism_bloom, .bass_ripple, .kaleido_pulse, .film_grain, .radial_blur, .vignette_pulse, .scanline_sync, .chroma_split, .zoom_twist, .velvet_pulse, .horizon_sway };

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

test "all 153 style and recipe pairs keep their 12-byte wire order" {
    for ([_]?Effect{ null, .glow_grade, .pulse_zoom, .heat_shift, .impact_flash, .shock_ring, .prism_bloom, .bass_ripple, .kaleido_pulse, .film_grain, .radial_blur, .vignette_pulse, .scanline_sync, .chroma_split, .zoom_twist, .velvet_pulse, .horizon_sway }, 0..) |recipe, r| {
        for ([_]shader.VisualStyle{ .blend, .pulse, .drift, .strobe, .heat, .aurora, .liquid, .prism, .vortex }, 0..) |style, s| {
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
    for ([_]u8{ 2, 101, 4, 9, 17, 101, 4, 233, 4, 233, 1, 1 }, 0..) |bad, i| {
        var bytes = valid;
        bytes[i] = bad;
        try std.testing.expectError(error.InvalidParams, RenderParams.decode(&bytes, true));
    }
    for (9..256) |bad_style| {
        var bytes = valid;
        bytes[3] = @intCast(bad_style);
        try std.testing.expectError(error.InvalidParams, RenderParams.decode(&bytes, true));
    }
    for (17..256) |bad_recipe| {
        var bytes = valid;
        bytes[4] = @intCast(bad_recipe);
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
pub const MeterOperation = enum(u8) { enable = 6, sample = 7, disable = 8 };
pub const BeatClockOperation = enum(u8) { status = 9 };
pub const Capability = struct {
    pub const params: u32 = 1 << 0;
    pub const meter: u32 = 1 << 1;
    pub const beat_clock: u32 = 1 << 2;
};
pub const Status = enum(u8) {
    ready = 0x80,
    swapped,
    finalized,
    rolled_back,
    ready_params = 0x84,
    params_prepared = 0x85,
    ready_params_meter = 0x86,
    meter_ack = 0x87,
    meter_data = 0x88,
    meter_unavailable = 0x89,
    ready_caps = 0x8a,
    beat_clock_status = 0x8b,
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

fn header(version: Version, opcode: u8, id: u64, len: u32) [16]u8 {
    var h: [16]u8 = undefined;
    h[0..4].* = .{ 'P', 'T', @intFromEnum(version), opcode };
    std.mem.writeInt(u64, h[4..12], id, .big);
    std.mem.writeInt(u32, h[12..16], len, .big);
    return h;
}

fn writePacket(bytes: []const u8) !void {
    if (try posix.write(posix.STDOUT_FILENO, bytes) != bytes.len) return error.ShortControlWrite;
}

pub fn reply(version: Version, id: u64, status: Status) !void {
    try writePacket(&header(version, @intFromEnum(status), id, 0));
}

pub const MeterReply = union(enum) {
    ack,
    unavailable,
    data: [8]u8,

    fn packet(version: Version, id: u64, payload: [8]u8) [24]u8 {
        return header(version, @intFromEnum(Status.meter_data), id, payload.len) ++ payload;
    }

    pub fn send(self: MeterReply, version: Version, id: u64) !void {
        switch (self) {
            .ack => try reply(version, id, .meter_ack),
            .unavailable => try reply(version, id, .meter_unavailable),
            .data => |payload| try writePacket(&packet(version, id, payload)),
        }
    }
};

pub const Meter = struct {
    enabled: bool = false,
    last_data_ns: ?u64 = null,
    const interval_ns = 100 * std.time.ns_per_ms;

    fn canSample(self: Meter, now_ns: u64) bool {
        return self.enabled and if (self.last_data_ns) |last| now_ns -| last >= interval_ns else true;
    }

    pub fn handle(self: *Meter, version: Version, req: MeterRequest, analyzer: *const audio.AudioAnalyzer) !void {
        const now_ns = if (req.op == .sample and self.enabled) try monotonicNs() else 0;
        const snapshot = if (req.op == .sample and self.canSample(now_ns)) analyzer.desktopMeterSnapshot() else null;
        const response = self.respond(req.op, now_ns, snapshot);
        try response.send(version, req.id);
        // Measure after the atomic write, not before possible preemption.
        if (response == .data) self.last_data_ns = try monotonicNs();
    }

    fn monotonicNs() !u64 {
        return (try std.time.Instant.now()).since(std.mem.zeroes(std.time.Instant));
    }

    fn respond(self: *Meter, op: MeterOperation, now_ns: u64, snapshot: ?audio.Snapshot) MeterReply {
        switch (op) {
            .enable => self.enabled = true,
            .disable => self.enabled = false,
            .sample => {
                if (!self.canSample(now_ns)) return .unavailable;
                const live = snapshot orelse return .unavailable;
                if (live.active <= 0) return .unavailable;
                return .{ .data = live.meter() };
            },
        }
        return .ack;
    }
};

pub const BeatClockReply = struct {
    pub fn packet(version: Version, id: u64, telemetry: beat_clock.Telemetry) [16 + beat_clock.Telemetry.wire_size]u8 {
        return header(version, @intFromEnum(Status.beat_clock_status), id, beat_clock.Telemetry.wire_size) ++ telemetry.encode();
    }

    pub fn send(version: Version, id: u64, telemetry: beat_clock.Telemetry) !void {
        try writePacket(&packet(version, id, telemetry));
    }

    pub fn handle(version: Version, req: BeatClockRequest, clock: ?*beat_clock.Receiver) !void {
        const telemetry = try beat_clock.telemetryFor(clock);
        try send(version, req.id, telemetry);
    }
};

pub const Request = struct { op: Operation, id: u64, source: []const u8 };
pub const MeterRequest = struct { op: MeterOperation, id: u64 };
pub const BeatClockRequest = struct { op: BeatClockOperation, id: u64 };
pub const Input = union(enum) { partial, eof, request: Request, meter: MeterRequest, beat_clock: BeatClockRequest };

pub const Reader = struct {
    version: Version = .glsl,
    params: bool = false,
    meter: bool = false,
    beat_clock: bool = false,
    header: [16]u8 = undefined,
    used: usize = 0,
    payload: []u8 = &.{},
    payload_used: usize = 0,

    pub fn negotiate(version: Version, params: bool, want_meter: bool, want_beat_clock: bool, capture_enabled: bool, mode: audio.CaptureMode) Reader {
        return .{
            .version = version,
            .params = params,
            .meter = params and want_meter and capture_enabled and mode == .sink,
            .beat_clock = want_beat_clock,
        };
    }

    pub fn capabilities(self: Reader) u32 {
        var mask: u32 = 0;
        if (self.params) mask |= Capability.params;
        if (self.meter) mask |= Capability.meter;
        if (self.beat_clock) mask |= Capability.beat_clock;
        return mask;
    }

    pub fn readyStatus(self: Reader) Status {
        if (self.beat_clock) return .ready_caps;
        return if (self.meter) .ready_params_meter else if (self.params) .ready_params else .ready;
    }

    pub fn readyPacket(self: Reader, buf: *[20]u8) []const u8 {
        if (self.beat_clock) {
            buf[0..16].* = header(self.version, @intFromEnum(Status.ready_caps), 0, 4);
            std.mem.writeInt(u32, buf[16..20], self.capabilities(), .little);
            return buf[0..20];
        }
        buf[0..16].* = header(self.version, @intFromEnum(self.readyStatus()), 0, 0);
        return buf[0..16];
    }

    pub fn sendReady(self: Reader) !void {
        var buf: [20]u8 = undefined;
        try writePacket(self.readyPacket(&buf));
    }

    pub fn reset(self: *Reader, allocator: Allocator) void {
        allocator.free(self.payload);
        self.* = .{ .version = self.version, .params = self.params, .meter = self.meter, .beat_clock = self.beat_clock };
    }

    fn length(self: *const Reader) !usize {
        if (!std.mem.eql(u8, self.header[0..2], "PT") or self.header[2] != @intFromEnum(self.version)) return error.InvalidControlHeader;
        const opcode = self.header[3];
        const len = std.mem.readInt(u32, self.header[12..16], .big);
        if (std.enums.fromInt(MeterOperation, opcode) != null) {
            if (!self.meter) return error.InvalidControlOperation;
            if (self.id() == 0) return error.InvalidTransactionId;
            if (len != 0) return error.InvalidControlLength;
            return 0;
        }
        if (std.enums.fromInt(BeatClockOperation, opcode) != null) {
            if (!self.beat_clock) return error.InvalidControlOperation;
            if (self.id() == 0) return error.InvalidTransactionId;
            if (len != 0) return error.InvalidControlLength;
            return 0;
        }
        const op = std.enums.fromInt(Operation, opcode) orelse return error.InvalidControlOperation;
        if (!self.params and (op == .set_params or op == .apply_with_params)) return error.InvalidControlOperation;
        if (self.id() == 0) return error.InvalidTransactionId;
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

    fn id(self: *const Reader) u64 {
        return std.mem.readInt(u64, self.header[4..12], .big);
    }

    /// Exactly one read per poll notification: neither a partial header nor a
    /// partially written shader can block a frame. Request borrows until reset.
    pub fn read(self: *Reader, allocator: Allocator) !Input {
        return self.readFrom(allocator, posix.STDIN_FILENO);
    }

    fn readFrom(self: *Reader, allocator: Allocator, fd: posix.fd_t) !Input {
        const dst = if (self.used < self.header.len) self.header[self.used..] else self.payload[self.payload_used..];
        const n = try posix.read(fd, dst);
        if (n == 0) return if (self.used == 0) .eof else error.TruncatedControlRecord;
        if (self.used < self.header.len) {
            self.used += n;
            if (self.used != self.header.len) return .partial;
            const len = try self.length();
            if (std.enums.fromInt(MeterOperation, self.header[3])) |op|
                return .{ .meter = .{ .op = op, .id = self.id() } };
            if (std.enums.fromInt(BeatClockOperation, self.header[3])) |op|
                return .{ .beat_clock = .{ .op = op, .id = self.id() } };
            self.payload = try allocator.alloc(u8, len);
        } else self.payload_used += n;
        if (self.payload_used < self.payload.len) return .partial;
        return .{ .request = .{ .op = @enumFromInt(self.header[3]), .id = self.id(), .source = self.payload } };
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

test "meter negotiation and exact PT1 and PT2 headers" {
    for ([_]Version{ .glsl, .bundle }) |version| {
        const v = @intFromEnum(version);
        for ([_]bool{ false, true }) |params| {
            for ([_]bool{ false, true }) |want_meter| {
                for ([_]bool{ false, true }) |capture| {
                    for ([_]audio.CaptureMode{ .sink, .source, .both }) |mode| {
                        const r = Reader.negotiate(version, params, want_meter, false, capture, mode);
                        const want: u8 = if (!params) 0x80 else if (want_meter and capture and mode == .sink) 0x86 else 0x84;
                        try std.testing.expectEqual([_]u8{ 'P', 'T', v, want, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, header(version, @intFromEnum(r.readyStatus()), 0, 0));
                    }
                }
            }
        }
        const id = 0xFEDCBA9876543210;
        try std.testing.expectEqual([_]u8{ 'P', 'T', v, 0x87, 0xFE, 0xDC, 0xBA, 0x98, 0x76, 0x54, 0x32, 0x10, 0, 0, 0, 0 }, header(version, @intFromEnum(Status.meter_ack), id, 0));
        try std.testing.expectEqual([_]u8{ 'P', 'T', v, 0x89, 0xFE, 0xDC, 0xBA, 0x98, 0x76, 0x54, 0x32, 0x10, 0, 0, 0, 0 }, header(version, @intFromEnum(Status.meter_unavailable), id, 0));
        var meter: Meter = .{};
        _ = meter.respond(.enable, 0, null);
        const result = meter.respond(.sample, 0, .{
            .level = 0.1,
            .bass = 0.2,
            .mid = 0.3,
            .treble = 0.4,
            .beat = 0.5,
            .impact = 0.6,
            .energy = 0.7,
            .active = 1,
        });
        try std.testing.expect(result == .data);
        try std.testing.expectEqual([_]u8{ 'P', 'T', v, 0x88, 0xFE, 0xDC, 0xBA, 0x98, 0x76, 0x54, 0x32, 0x10, 0, 0, 0, 8, 26, 51, 77, 102, 128, 153, 179, 255 }, MeterReply.packet(version, id, result.data));
    }
}

test "meter commands require negotiation, an id, and an empty payload" {
    for ([_]Version{ .glsl, .bundle }) |version| {
        for ([_]u8{ 6, 7, 8 }) |op| {
            var r = Reader.negotiate(version, true, false, false, true, .sink);
            r.header = header(version, op, 1, 0);
            try std.testing.expectError(error.InvalidControlOperation, r.length());
            r.meter = true;
            r.header = header(version, op, 0, 0);
            try std.testing.expectError(error.InvalidTransactionId, r.length());
            for ([_]u32{ 1, RenderParams.size, std.math.maxInt(u32) }) |len| {
                r.header = header(version, op, 1, len);
                try std.testing.expectError(error.InvalidControlLength, r.length());
            }
            r.header = header(version, op, 1, 0);
            try std.testing.expectEqual(0, try r.length());
        }
    }
}

test "meter is off by default, idempotent, active-only and limited to 10 Hz" {
    const live: audio.Snapshot = .{ .active = 1 };
    const ms = std.time.ns_per_ms;
    var meter: Meter = .{};
    try std.testing.expect(meter.respond(.sample, 0, live) == .unavailable);
    try std.testing.expect(meter.respond(.disable, 0, null) == .ack);
    try std.testing.expect(meter.respond(.enable, 0, null) == .ack);
    try std.testing.expect(meter.respond(.enable, 0, null) == .ack);
    try std.testing.expect(meter.respond(.sample, 0, null) == .unavailable);
    try std.testing.expect(meter.respond(.sample, 0, .{}) == .unavailable);
    try std.testing.expect(meter.respond(.sample, 0, live) == .data);
    meter.last_data_ns = 0;
    try std.testing.expect(meter.respond(.sample, 50 * ms, live) == .unavailable);
    try std.testing.expect(meter.respond(.disable, 50 * ms, null) == .ack);
    try std.testing.expect(meter.respond(.disable, 50 * ms, null) == .ack);
    try std.testing.expect(meter.respond(.sample, 99 * ms, live) == .unavailable);
    try std.testing.expect(meter.respond(.enable, 99 * ms, null) == .ack);
    try std.testing.expect(meter.respond(.sample, 100 * ms - 1, live) == .unavailable);
    try std.testing.expect(meter.respond(.sample, 100 * ms, live) == .data);
    meter.last_data_ns = 100 * ms;
    try std.testing.expect(meter.respond(.sample, 200 * ms, null) == .unavailable);
    try std.testing.expect(meter.respond(.sample, 201 * ms, live) == .data);
}

test "interleaved meter records never become trial requests and reset keeps negotiation" {
    const params = (RenderParams{}).encode();
    const frames = .{
        .{ 6, 999, "" },     .{ 4, 1, &params }, .{ 7, 1, "" }, .{ 2, 1, "" },
        .{ 1, 2, "source" }, .{ 8, 1000, "" },   .{ 3, 2, "" }, .{ 5, 3, &(params ++ "source".*) },
        .{ 7, 999, "" },     .{ 2, 3, "" },
    };
    for ([_]Version{ .glsl, .bundle }) |version| {
        const pipe = try posix.pipe();
        defer posix.close(pipe[0]);
        defer posix.close(pipe[1]);
        var r = Reader.negotiate(version, true, true, false, true, .sink);
        defer r.reset(std.testing.allocator);
        var wire: std.ArrayList(u8) = .empty;
        defer wire.deinit(std.testing.allocator);
        inline for (frames) |frame| {
            try wire.appendSlice(std.testing.allocator, &header(version, frame[0], frame[1], frame[2].len));
            try wire.appendSlice(std.testing.allocator, frame[2]);
        }
        try std.testing.expectEqual(5, try posix.write(pipe[1], wire.items[0..5]));
        try std.testing.expect((try r.readFrom(std.testing.allocator, pipe[0])) == .partial);
        try std.testing.expectEqual(wire.items.len - 5, try posix.write(pipe[1], wire.items[5..]));
        // The wire uses repeated IDs across namespaces, plus meter IDs
        // greater than every trial ID. Only .request can reach ManagedSet.
        inline for (frames) |frame| {
            var input = try r.readFrom(std.testing.allocator, pipe[0]);
            if (frame[2].len > 0) {
                try std.testing.expect(input == .partial);
                input = try r.readFrom(std.testing.allocator, pipe[0]);
            }
            if (frame[0] >= 6) {
                try std.testing.expect(input == .meter);
                try std.testing.expectEqual(MeterRequest{ .op = @enumFromInt(frame[0]), .id = frame[1] }, input.meter);
            } else {
                try std.testing.expect(input == .request);
                try std.testing.expectEqual(@as(Operation, @enumFromInt(frame[0])), input.request.op);
                try std.testing.expectEqual(@as(u64, frame[1]), input.request.id);
                try std.testing.expectEqualSlices(u8, frame[2], input.request.source);
            }
            r.reset(std.testing.allocator);
            try std.testing.expectEqual(Status.ready_params_meter, r.readyStatus());
        }
    }
}

test "beat-clock status capability negotiation preserves legacy READY and gates opcode 0x09" {
    for ([_]Version{ .glsl, .bundle }) |version| {
        const v = @intFromEnum(version);
        // Without beat_clock opt-in, READY packets stay 100% byte-identical (16 bytes, empty body).
        for ([_]bool{ false, true }) |params| {
            for ([_]bool{ false, true }) |want_meter| {
                for ([_]bool{ false, true }) |capture| {
                    for ([_]audio.CaptureMode{ .sink, .source, .both }) |mode| {
                        var buf: [20]u8 = undefined;
                        const legacy = Reader.negotiate(version, params, want_meter, false, capture, mode);
                        const expected_status: u8 = if (!params) 0x80 else if (want_meter and capture and mode == .sink) 0x86 else 0x84;
                        try std.testing.expectEqualSlices(u8, &[_]u8{ 'P', 'T', v, expected_status, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, legacy.readyPacket(&buf));

                        // With beat_clock opt-in, READY uses 0x8a + 4-byte LE capability bitmask.
                        const modern = Reader.negotiate(version, params, want_meter, true, capture, mode);
                        var expected_caps: u32 = Capability.beat_clock;
                        if (params) expected_caps |= Capability.params;
                        if (params and want_meter and capture and mode == .sink) expected_caps |= Capability.meter;
                        var expected_packet: [20]u8 = undefined;
                        expected_packet[0..16].* = .{ 'P', 'T', v, 0x8a, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4 };
                        std.mem.writeInt(u32, expected_packet[16..20], expected_caps, .little);
                        try std.testing.expectEqualSlices(u8, &expected_packet, modern.readyPacket(&buf));
                    }
                }
            }
        }

        // Unnegotiated peer sending opcode 0x09 is rejected; negotiated peer enforces nonzero ID and zero length.
        var r = Reader.negotiate(version, true, false, false, true, .sink);
        r.header = header(version, @intFromEnum(BeatClockOperation.status), 1, 0);
        try std.testing.expectError(error.InvalidControlOperation, r.length());
        r.beat_clock = true;
        r.header = header(version, @intFromEnum(BeatClockOperation.status), 0, 0);
        try std.testing.expectError(error.InvalidTransactionId, r.length());
        for ([_]u32{ 1, 17, std.math.maxInt(u32) }) |len| {
            r.header = header(version, @intFromEnum(BeatClockOperation.status), 1, len);
            try std.testing.expectError(error.InvalidControlLength, r.length());
        }
        r.header = header(version, @intFromEnum(BeatClockOperation.status), 77, 0);
        try std.testing.expectEqual(@as(usize, 0), try r.length());

        // Verify exact 33-byte reply packet framing (16-byte header + 17-byte LE telemetry).
        const id: u64 = 0x0123456789ABCDEF;
        const telemetry: beat_clock.Telemetry = .{
            .flags = beat_clock.Telemetry.flag_enabled | beat_clock.Telemetry.flag_locked | beat_clock.Telemetry.flag_playing,
            .bpm_centi = 12450,
            .bar = 17,
            .beat = 3,
            .phase_milli = 625,
            .port = 41920,
        };
        const reply_bytes = BeatClockReply.packet(version, id, telemetry);
        try std.testing.expectEqual(@as(usize, 33), reply_bytes.len);
        try std.testing.expectEqualSlices(u8, &[_]u8{ 'P', 'T', v, 0x8b, 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF, 0, 0, 0, 17 }, reply_bytes[0..16]);
        try std.testing.expectEqual(telemetry, try beat_clock.Telemetry.decode(reply_bytes[16..33]));

        // Pipe read test: beat_clock status request interleaves cleanly and reset keeps negotiation.
        const pipe = try posix.pipe();
        defer posix.close(pipe[0]);
        defer posix.close(pipe[1]);
        var pipe_reader = Reader.negotiate(version, true, true, true, true, .sink);
        defer pipe_reader.reset(std.testing.allocator);
        const query = header(version, @intFromEnum(BeatClockOperation.status), id, 0);
        try std.testing.expectEqual(@as(usize, 16), try posix.write(pipe[1], &query));
        const parsed = try pipe_reader.readFrom(std.testing.allocator, pipe[0]);
        try std.testing.expect(parsed == .beat_clock);
        try std.testing.expectEqual(BeatClockRequest{ .op = .status, .id = id }, parsed.beat_clock);
        pipe_reader.reset(std.testing.allocator);
        try std.testing.expect(pipe_reader.beat_clock and pipe_reader.meter and pipe_reader.params);
        try std.testing.expectEqual(Status.ready_caps, pipe_reader.readyStatus());
    }
}
