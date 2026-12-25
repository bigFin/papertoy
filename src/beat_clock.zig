const std = @import("std");
const builtin = @import("builtin");
const audio = @import("audio.zig");
const posix = std.posix;
const socket = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("sys/time.h");
    @cInclude("time.h");
});

pub const default_port = 41920;
pub const max_packet = 256;
const stale_ns = 2 * std.time.ns_per_s;
const fade_ns = 250 * std.time.ns_per_ms;

pub const Packet = struct {
    bpm: f64,
    beat: f64,
    quantum: f64,
    playing: bool,
    source_ts_ns: u64,
};

const Invalid = error{InvalidPacket};

pub fn parse(bytes: []const u8) Invalid!Packet {
    if (bytes.len == 0 or bytes.len > max_packet or !printable(bytes)) return error.InvalidPacket;
    const input = std.mem.trim(u8, bytes, " ");
    const packet = if (std.mem.startsWith(u8, input, "{")) try parseJson(input) else try parseText(input);
    if (!std.math.isFinite(packet.bpm) or packet.bpm < 20 or packet.bpm > 300 or
        !std.math.isFinite(packet.beat) or std.math.signbit(packet.beat) or
        !std.math.isFinite(packet.quantum) or packet.quantum < 1 or packet.quantum > 16) return error.InvalidPacket;
    return packet;
}

fn printable(bytes: []const u8) bool {
    const view = std.unicode.Utf8View.init(bytes) catch return false;
    var iter = view.iterator();
    while (iter.nextCodepoint()) |cp| {
        switch (cp) {
            0...31, 127...159, 0x2028, 0x2029 => return false,
            else => {},
        }
    }
    return true;
}

fn decimal(bytes: []const u8) Invalid!f64 {
    for (bytes) |c| switch (c) {
        '0'...'9', '.', '+', '-', 'e', 'E' => {},
        else => return error.InvalidPacket,
    };
    return std.fmt.parseFloat(f64, bytes) catch error.InvalidPacket;
}

fn timestamp(bytes: []const u8) Invalid!u64 {
    for (bytes) |c| if (!std.ascii.isDigit(c)) return error.InvalidPacket;
    return std.fmt.parseInt(u64, bytes, 10) catch error.InvalidPacket;
}

fn parseText(input: []const u8) Invalid!Packet {
    var tokens = std.mem.tokenizeScalar(u8, input, ' ');
    if (!std.mem.eql(u8, tokens.next() orelse return error.InvalidPacket, "PAPERBEAT/1")) return error.InvalidPacket;
    const bpm = try decimal(tokens.next() orelse return error.InvalidPacket);
    const beat = try decimal(tokens.next() orelse return error.InvalidPacket);
    const quantum = try decimal(tokens.next() orelse return error.InvalidPacket);
    const playing = tokens.next() orelse return error.InvalidPacket;
    if (playing.len != 1 or (playing[0] != '0' and playing[0] != '1')) return error.InvalidPacket;
    const ts = try timestamp(tokens.next() orelse return error.InvalidPacket);
    _ = tokens.next(); // Optional source name is diagnostic metadata only.
    if (tokens.next() != null) return error.InvalidPacket;
    return .{ .bpm = bpm, .beat = beat, .quantum = quantum, .playing = playing[0] == '1', .source_ts_ns = ts };
}

fn jsonNumber(scanner: *std.json.Scanner) Invalid![]const u8 {
    return switch (scanner.next() catch return error.InvalidPacket) {
        .number => |value| value,
        else => error.InvalidPacket,
    };
}

fn parseJson(input: []const u8) Invalid!Packet {
    // The scanner's single object and any decoded strings use only fixed
    // stack storage. No packet can allocate heap memory, even on errors.
    var scratch: [2 * max_packet]u8 = undefined;
    var storage = std.heap.FixedBufferAllocator.init(&scratch);
    const allocator = storage.allocator();
    var scanner = std.json.Scanner.initCompleteInput(allocator, input);
    defer scanner.deinit();
    if ((scanner.next() catch return error.InvalidPacket) != .object_begin) return error.InvalidPacket;
    const Key = enum { v, bpm, beat, quantum, playing, ts_ns, source };
    var seen = std.EnumSet(Key).initEmpty();
    var packet: Packet = undefined;
    while (true) {
        const key = switch (scanner.nextAllocMax(allocator, .alloc_if_needed, max_packet) catch return error.InvalidPacket) {
            .object_end => break,
            .string, .allocated_string => |name| std.meta.stringToEnum(Key, name) orelse return error.InvalidPacket,
            else => return error.InvalidPacket,
        };
        if (seen.contains(key)) return error.InvalidPacket;
        seen.insert(key);
        switch (key) {
            .v => if (!std.mem.eql(u8, try jsonNumber(&scanner), "1")) return error.InvalidPacket,
            .bpm => packet.bpm = try decimal(try jsonNumber(&scanner)),
            .beat => packet.beat = try decimal(try jsonNumber(&scanner)),
            .quantum => packet.quantum = try decimal(try jsonNumber(&scanner)),
            .playing => packet.playing = switch (scanner.next() catch return error.InvalidPacket) {
                .true => true,
                .false => false,
                else => return error.InvalidPacket,
            },
            .ts_ns => packet.source_ts_ns = try timestamp(try jsonNumber(&scanner)),
            .source => switch (scanner.nextAllocMax(allocator, .alloc_if_needed, max_packet) catch return error.InvalidPacket) {
                .string, .allocated_string => |name| if (!printable(name)) return error.InvalidPacket,
                else => return error.InvalidPacket,
            },
        }
    }
    if ((scanner.next() catch return error.InvalidPacket) != .end_of_document) return error.InvalidPacket;
    seen.insert(.source); // The only optional field.
    if (seen.count() != std.meta.fields(Key).len) return error.InvalidPacket;
    return packet;
}

pub const Oscillator = struct {
    anchor: ?Anchor = null,

    const Anchor = struct {
        beat: f64,
        bpm: f64,
        quantum: f64,
        playing: bool,
        rx_ns: u64,
        correction: f64 = 0,
        slew_seconds: f64 = 1,

        fn advance(self: Anchor, now_ns: u64) f64 {
            if (!self.playing) return 0;
            const elapsed = @as(f64, @floatFromInt(now_ns -| self.rx_ns)) / std.time.ns_per_s;
            return elapsed * (self.bpm / 60) + self.correction * @min(1, elapsed / self.slew_seconds);
        }
    };

    pub fn receiveWithStop(self: *Oscillator, packet: Packet, rx_ns: u64, saw_stop: bool) void {
        if (saw_stop) self.anchor = null;
        self.receive(packet, rx_ns);
    }

    pub fn receive(self: *Oscillator, packet: Packet, rx_ns: u64) void {
        var next: Anchor = .{ .beat = packet.beat, .bpm = packet.bpm, .quantum = packet.quantum, .playing = packet.playing, .rx_ns = rx_ns };
        if (self.anchor) |prior| {
            if (prior.playing and next.playing and rx_ns -| prior.rx_ns < stale_ns) {
                const predicted = prior.beat + prior.advance(rx_ns);
                const difference = packet.beat - predicted;
                if (@abs(difference) <= 0.5) {
                    next.beat = predicted;
                    next.correction = difference;
                    // Spread jitter over at least 250 ms and never subtract
                    // more than half the nominal rate, even at 20 BPM.
                    next.slew_seconds = @max(0.25, @abs(difference) / (next.bpm / 120));
                }
            }
        }
        self.anchor = next;
    }

    pub fn sample(self: Oscillator, now_ns: u64) Frame {
        const anchor = self.anchor orelse return .{};
        const age = now_ns -| anchor.rx_ns;
        if (age >= stale_ns + fade_ns) return .{};
        const weight = 1 - @as(f32, @floatFromInt(age -| stale_ns)) / fade_ns;
        var frame: Frame = .{
            .locked = age < stale_ns,
            .playing = anchor.playing,
            .weight = weight,
            .bpm = @floatCast(anchor.bpm),
        };
        if (!anchor.playing) return frame;

        const advance = anchor.advance(now_ns);
        // Reduce the anchor first so even a large finite beat position can
        // advance a fractional phase without losing it to f64 rounding.
        const phase: f32 = @floatCast(@mod(@mod(anchor.beat, 1) + advance, 1));
        const bar_phase: f32 = @floatCast(@mod(@mod(anchor.beat, anchor.quantum) + advance, anchor.quantum));
        const beat = @exp(-phase * 28);
        const impact = @exp(-phase * 16);
        const accent = if (bar_phase < 1) @exp(-bar_phase * 16) else 0;
        frame.snapshot = .{
            .beat = beat,
            .impact = impact,
            .bar_accent = accent,
            .drive = @max(0.4 * impact, accent),
            .energy = @max(0.5 * impact, 0.8 * accent),
            .active = 1,
        };
        return frame;
    }
};

pub const ClockStatus = struct {
    locked: bool = false,
    playing: bool = false,
    weight: f32 = 0,
    bpm: f32 = 0,
    pulse: f32 = 0,
};

pub const AudioUpdate = struct {
    snapshot: audio.Snapshot,
    clock: ClockStatus = .{},
};

const Frame = struct {
    locked: bool = false,
    playing: bool = false,
    weight: f32 = 0,
    bpm: f32 = 0,
    snapshot: audio.Snapshot = .{},

    fn status(self: Frame) ClockStatus {
        if (self.weight <= 0) return .{};
        return .{
            .locked = self.locked,
            .playing = self.playing,
            .weight = self.weight,
            .bpm = self.bpm,
            .pulse = if (self.playing) @max(self.snapshot.beat, self.snapshot.bar_accent) else 0,
        };
    }

    fn merge(self: Frame, live: audio.Snapshot) audio.Snapshot {
        if (self.weight == 0) return live;
        const clock = self.snapshot;
        const weight = self.weight;
        var merged = live;
        // Override audio-detected timing while locked; crossfade to it only
        // after timeout. Neither the spectral bands nor FFT are overwritten.
        merged.beat = clock.beat * weight + live.beat * (1 - weight);
        merged.impact = clock.impact * weight + live.impact * (1 - weight);
        merged.bar_accent = clock.bar_accent * weight;
        merged.drive = @max(live.drive, clock.drive * weight);
        merged.energy = @max(live.energy, clock.energy * weight);
        merged.active = @max(live.active, clock.active * weight);
        return merged;
    }
};

pub const Receiver = struct {
    fd: posix.socket_t,
    clocks: Clocks,
    oscillator: Oscillator = .{},

    // Linux has nanosecond timestamps; BSD/Darwin also support kernel
    // receive timestamps via SO_TIMESTAMP (microsecond precision).
    const timestamp_ns = @hasDecl(socket, "SO_TIMESTAMPNS");
    const Timestamp = if (timestamp_ns) socket.struct_timespec else socket.struct_timeval;
    const timestamp_option = if (timestamp_ns) socket.SO_TIMESTAMPNS else socket.SO_TIMESTAMP;
    const timestamp_type = if (timestamp_ns) socket.SCM_TIMESTAMPNS else socket.SCM_TIMESTAMP;
    const timestamp_offset = socket.CMSG_LEN(0);
    const control_size = socket.CMSG_SPACE(@sizeOf(Timestamp));

    pub fn init(port: u16) !Receiver {
        const fd = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC, posix.IPPROTO.UDP);
        errdefer posix.close(fd);
        try posix.setsockopt(fd, socket.SOL_SOCKET, timestamp_option, std.mem.asBytes(&@as(c_int, 1)));
        const clocks = try Clocks.read();
        const loopback = std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port);
        try posix.bind(fd, &loopback.any, loopback.getOsSockLen());
        return .{ .fd = fd, .clocks = clocks };
    }

    pub fn deinit(self: Receiver) void {
        posix.close(self.fd);
    }

    const ReceivedPacket = struct { packet: Packet, timestamp: i128 };

    fn applyDrained(self: *Receiver, before: Clocks, after: Clocks, newest: ?ReceivedPacket, saw_stop: bool) void {
        defer self.clocks = after;
        // Kernel timestamps use realtime, while oscillator time must not
        // jump when the wall clock changes. A clock step or non-boottime
        // suspend discontinuity invalidates the prior anchor and pending batch.
        if (!self.clocks.agrees(before) or !before.agrees(after)) {
            self.oscillator.anchor = null;
            return;
        }
        if (newest) |received| {
            const age = after.realtime - received.timestamp;
            if (age < 0 or age >= stale_ns or age > after.monotonic) return;
            self.oscillator.receiveWithStop(received.packet, after.monotonic - @as(u64, @intCast(age)), saw_stop);
        }
    }

    fn drain(self: *Receiver) !void {
        const before = try Clocks.read();
        // Only the latest valid packet matters. Empty the receive queue so a
        // burst doesn't carry old transport positions into later frames.
        // Track any intervening stop so a coalesced stop->restart snaps cleanly.
        var bytes: [max_packet + 1]u8 = undefined;
        var newest: ?ReceivedPacket = null;
        var saw_stop = false;
        while (true) {
            var control: [control_size]u8 align(@alignOf(socket.struct_cmsghdr)) = undefined;
            var iov = [1]posix.iovec{.{ .base = &bytes, .len = bytes.len }};
            var msg: posix.msghdr = .{
                .name = null,
                .namelen = 0,
                .iov = &iov,
                .iovlen = iov.len,
                .control = &control,
                .controllen = control.len,
                .flags = 0,
            };
            const rc = std.c.recvmsg(self.fd, &msg, 0);
            switch (posix.errno(rc)) {
                .SUCCESS => {},
                .AGAIN => break,
                .INTR => continue,
                else => |err| return posix.unexpectedErrno(err),
            }
            if (rc > max_packet or msg.flags & (posix.MSG.TRUNC | posix.MSG.CTRUNC) != 0 or
                msg.controllen < timestamp_offset + @sizeOf(Timestamp)) continue;
            // Timestamping is the only ancillary-data option on this socket.
            const header: *const socket.struct_cmsghdr = @ptrCast(&control);
            if (header.cmsg_level != socket.SOL_SOCKET or header.cmsg_type != timestamp_type or
                header.cmsg_len != timestamp_offset + @sizeOf(Timestamp)) continue;
            const ts = std.mem.bytesToValue(Timestamp, control[timestamp_offset..][0..@sizeOf(Timestamp)]);
            const subsecond = if (timestamp_ns) @as(i128, ts.tv_nsec) else @as(i128, ts.tv_usec) * std.time.ns_per_us;
            if (ts.tv_sec < 0 or subsecond < 0 or subsecond >= std.time.ns_per_s) continue;
            const packet = parse(bytes[0..@intCast(rc)]) catch continue;
            if (!packet.playing) saw_stop = true;
            newest = .{ .packet = packet, .timestamp = @as(i128, ts.tv_sec) * std.time.ns_per_s + subsecond };
        }

        const after = try Clocks.read();
        self.applyDrained(before, after, newest, saw_stop);
    }
};

const Clocks = struct {
    realtime: i128,
    monotonic: u64,

    fn read() !Clocks {
        const start = try monotonicNs();
        const wall = try posix.clock_gettime(.REALTIME);
        const end = try monotonicNs();
        return .{
            .realtime = @as(i128, wall.sec) * std.time.ns_per_s + wall.nsec,
            .monotonic = start + (end - start) / 2,
        };
    }

    fn agrees(a: Clocks, b: Clocks) bool {
        return @abs((a.realtime - a.monotonic) - (b.realtime - b.monotonic)) <= 5 * std.time.ns_per_ms;
    }
};

const clock_id: posix.CLOCK = if (builtin.os.tag == .linux and @hasField(posix.CLOCK, "BOOTTIME")) .BOOTTIME else .MONOTONIC;

fn monotonicNs() !u64 {
    const ts = try posix.clock_gettime(clock_id);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub fn updateAudioWithClock(receiver: ?*Receiver, analyzer: *audio.AudioAnalyzer) !AudioUpdate {
    analyzer.update();
    const live = analyzer.snapshot();
    const clock = receiver orelse return .{ .snapshot = live };
    try clock.drain();
    const frame = clock.oscillator.sample(try monotonicNs());
    return .{ .snapshot = frame.merge(live), .clock = frame.status() };
}

pub fn updateAudio(receiver: ?*Receiver, analyzer: *audio.AudioAnalyzer) !audio.Snapshot {
    return (try updateAudioWithClock(receiver, analyzer)).snapshot;
}

const testing = std.testing;
const ms = std.time.ns_per_ms;
const downbeat: Packet = .{ .bpm = 120, .beat = 64, .quantum = 4, .playing = true, .source_ts_ns = 0 };

test "PAPERBEAT/1 text and JSON agree on fields and accept optional UTF-8 names" {
    const expected: Packet = .{ .bpm = 124, .beat = 64.5, .quantum = 4, .playing = true, .source_ts_ns = 18492038412000 };
    for ([_][]const u8{
        "PAPERBEAT/1 124.000 64.500 4.000 1 18492038412000",
        "PAPERBEAT/1 124 64.5 4 1 18492038412000 artère",
        \\{"v":1,"bpm":124.0,"beat":64.5,"quantum":4.0,"playing":true,"ts_ns":18492038412000,"source":"art\u00e8re"}
        ,
        \\{"ts_ns":18492038412000,"playing":true,"beat":64.5,"quantum":4,"bpm":1.24e2,"v":1}
        ,
    }) |bytes| try testing.expectEqual(expected, try parse(bytes));
    const stopped = try parse("PAPERBEAT/1 20 0 16 0 18446744073709551615");
    try testing.expect(!stopped.playing and stopped.source_ts_ns == std.math.maxInt(u64));
    try testing.expect(!(try parse("{\"v\":1,\"bpm\":300,\"beat\":0,\"quantum\":1,\"playing\":false,\"ts_ns\":0}")).playing);
    const prefix = "PAPERBEAT/1 300 0 1 1 0 ";
    try testing.expectEqual(@as(f64, 300), (try parse(prefix ++ "a" ** (max_packet - prefix.len))).bpm);
}

test "PAPERBEAT/1 rejects malformed text, non-finite fields, bad UTF-8, controls and oversize" {
    for ([_][]const u8{
        "",                                              " ",                             "PAPERBEAT/2 120 0 4 1 0",                    "PAPERBEAT/1 120 0 4 1",            "PAPERBEAT/1 120 0 4 1 0 a b",
        "PAPERBEAT/1 NaN 0 4 1 0",                       "PAPERBEAT/1 120 Inf 4 1 0",     "PAPERBEAT/1 120 0 -inf 1 0",                 "PAPERBEAT/1 120 1e500 4 1 0",      "PAPERBEAT/1 19.99 0 4 1 0",
        "PAPERBEAT/1 300.01 0 4 1 0",                    "PAPERBEAT/1 120 -1e-500 4 1 0", "PAPERBEAT/1 120 0 0.99 1 0",                 "PAPERBEAT/1 120 0 16.01 1 0",      "PAPERBEAT/1 120 0 4 2 0",
        "PAPERBEAT/1 120 0 4 true 0",                    "PAPERBEAT/1 120 0 4 1 -1",      "PAPERBEAT/1 120 0 4 1 18446744073709551616", "PAPERBEAT/1 120 0 4 1 1_0",        "PAPERBEAT/1 120 0 4 1 0\n",
        "PAPERBEAT/1\t120 0 4 1 0",                      "PAPERBEAT/1 120 0 4 1 0 x\x00", "PAPERBEAT/1 120 0 4 1 0 \xff",               "PAPERBEAT/1 120 0 4 1 0 \u{0085}", "PAPERBEAT/1 120 0 4 1 0 \u{2028}",
        "PAPERBEAT/1 120 0 4 1 0 " ++ "s" ** max_packet,
    }) |bad| try testing.expectError(error.InvalidPacket, parse(bad));
}

test "PAPERBEAT/1 rejects invalid JSON structure, version, types, bounds and escaped controls" {
    for ([_][]const u8{
        "{}", "{", "[]", "{\"v\":1}",
        \\{"v":2,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":1,"ts_ns":0}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":"0"}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0.5}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0,"source":"a\u0000"}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0,"source":"a\u0080"}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0,"source":{}}
        ,
        \\{"v":1,"bpm":120,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0} {}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0,}
        ,
        \\{"v":1,"bpm":1e999,"beat":0,"quantum":4,"playing":true,"ts_ns":0}
        ,
        \\{"v":1,"bpm":NaN,"beat":0,"quantum":4,"playing":true,"ts_ns":0}
        ,
        \\{"v":1,"bpm":120,"beat":-1,"quantum":4,"playing":true,"ts_ns":0}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":20,"playing":true,"ts_ns":0}
        ,
    }) |bad| try testing.expectError(error.InvalidPacket, parse(bad));
}

test "interpolates crisp beat envelopes at 60, 120, and 240 fps and marks only downbeats" {
    var clock: Oscillator = .{};
    clock.receive(downbeat, 0);
    for ([_]u64{ 60, 120, 240 }) |fps| {
        for (0..fps) |i| {
            const ns = i * std.time.ns_per_s / fps;
            const phase: f32 = @floatCast(@mod(@as(f64, @floatFromInt(ns)) / std.time.ns_per_s * 2, 1));
            const sample = clock.sample(ns).snapshot;
            try testing.expectApproxEqAbs(@exp(-phase * 28), sample.beat, 0.00001);
            try testing.expectApproxEqAbs(@exp(-phase * 16), sample.impact, 0.00001);
            try testing.expectEqual(@as(f32, 1), sample.active);
        }
    }
    try testing.expectEqual(@as(f32, 1), clock.sample(0).snapshot.bar_accent);
    try testing.expectEqual(@as(f32, 0), clock.sample(500 * ms).snapshot.bar_accent);
    var triple = downbeat;
    triple.beat = 66;
    triple.quantum = 3;
    clock.receive(triple, 500 * ms);
    try testing.expectEqual(@as(f32, 1), clock.sample(500 * ms).snapshot.bar_accent);
    try testing.expectEqual(@as(f32, 0), clock.sample(1000 * ms).snapshot.bar_accent);
    triple.beat = 1e308;
    clock.receive(triple, 1000 * ms);
    try testing.expect(clock.sample(1010 * ms).snapshot.beat < 0.6);
}

test "small phase errors slew without a discontinuity but a seek or restart snaps" {
    var clock: Oscillator = .{};
    clock.receive(downbeat, 0);
    var packet = downbeat;
    packet.beat = 65.2;
    const tick = 500 * ms;
    try testing.expectEqual(@as(f32, 1), clock.sample(tick).snapshot.beat);
    clock.receive(packet, tick);
    try testing.expectEqual(@as(f32, 1), clock.sample(tick).snapshot.beat);
    try testing.expectApproxEqAbs(@exp(@as(f32, -0.35 * 28)), clock.sample(tick + 125 * ms).snapshot.beat, 0.000001);
    try testing.expectApproxEqAbs(@exp(@as(f32, -0.7 * 28)), clock.sample(tick + 250 * ms).snapshot.beat, 0.000001);
    packet.beat = 16;
    clock.receive(packet, tick + 300 * ms);
    try testing.expectEqual(@as(f32, 1), clock.sample(tick + 300 * ms).snapshot.bar_accent);
    packet.playing = false;
    clock.receive(packet, tick + 350 * ms);
    try testing.expectEqual(audio.Snapshot{}, clock.sample(tick + 375 * ms).snapshot);
    packet.playing = true;
    clock.receive(packet, tick + 400 * ms);
    try testing.expectEqual(@as(f32, 1), clock.sample(tick + 400 * ms).snapshot.bar_accent);

    clock = .{};
    packet.bpm = 20;
    packet.beat = 10;
    clock.receive(packet, 0);
    packet.beat = 9.75;
    clock.receive(packet, 500 * ms);
    try testing.expect(clock.anchor.?.advance(600 * ms) > 0);
}

test "clock fades after two seconds and hybrid preserves spectral content with phase-locked timing" {
    var clock: Oscillator = .{};
    const live: audio.Snapshot = .{ .level = 0.2, .bass = 0.3, .mid = 0.4, .treble = 0.5, .brightness = 0.6, .beat = 0.8, .impact = 0.7, .drive = 0.4, .energy = 0.65, .active = 1 };
    try testing.expectEqual(live, clock.sample(0).merge(live));
    clock.receive(downbeat, 0);
    const combined = clock.sample(0).merge(live);
    const payload = audio.UniformPayload.fromSnapshot(combined);
    try testing.expectEqual([4]f32{ live.level, live.bass, live.mid, live.treble }, payload.bands);
    try testing.expectEqual([4]f32{ 1, 1, 1, 0 }, payload.state);
    try testing.expectEqual([4]f32{ 1, 0.8, 1, live.brightness }, payload.visualizer);
    const between = clock.sample(100 * ms).merge(live);
    try testing.expect(between.beat < 0.01 and between.impact < 0.05 and between.drive == live.drive);
    try testing.expect(clock.sample(stale_ns - 1).locked);
    try testing.expect(!clock.sample(stale_ns).locked);
    try testing.expectEqual(@as(f32, 1), clock.sample(stale_ns).merge(.{}).active);
    try testing.expectEqual(@as(f32, 0.5), clock.sample(stale_ns + fade_ns / 2).merge(.{}).active);
    try testing.expectApproxEqAbs(@as(f32, 0.4 + 0.5 * @exp(-7.0)), clock.sample(stale_ns + fade_ns / 2).merge(live).beat, 0.000001);
    try testing.expectEqual(audio.Snapshot{}, clock.sample(stale_ns + fade_ns).merge(.{}));
    try testing.expectEqual(live, clock.sample(stale_ns + fade_ns).merge(live));
    clock.receive(downbeat, stale_ns + 10);
    try testing.expect(clock.sample(stale_ns + 10).locked);
    try testing.expectEqual(@as(f32, 1), clock.sample(stale_ns + 10).snapshot.bar_accent);
}

test "real nonblocking UDP receiver binds ephemeral IPv4 loopback and locks, expires, and relocks" {
    var receiver = try Receiver.init(0);
    defer receiver.deinit();
    var address: std.net.Address = undefined;
    var address_len: posix.socklen_t = @sizeOf(std.net.Address);
    try posix.getsockname(receiver.fd, &address.any, &address_len);
    const port = address.getPort();
    try testing.expect(port != 0);
    try testing.expectEqual(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port).in.sa.addr, address.in.sa.addr);
    try testing.expectError(error.AddressInUse, Receiver.init(port));
    const sender = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, posix.IPPROTO.UDP);
    defer posix.close(sender);
    try posix.connect(sender, &address.any, address_len);
    var analyzer: audio.AudioAnalyzer = .{};
    const text = "PAPERBEAT/1 120 64 4 1 987 artery";
    _ = try posix.send(sender, text ++ " " ** 280, 0);
    try waitForDatagram(receiver.fd);
    try testing.expectEqual(audio.Snapshot{}, try updateAudio(&receiver, &analyzer));
    _ = try posix.send(sender, text, 0);
    try waitForDatagram(receiver.fd);
    try testing.expect((try updateAudio(&receiver, &analyzer)).active == 1);
    const rx = receiver.oscillator.anchor.?.rx_ns;
    try testing.expectEqual(@as(f32, 1), receiver.oscillator.sample(rx + 500 * ms).snapshot.beat);
    try testing.expect(receiver.oscillator.sample(rx + 125 * ms).snapshot.beat < 0.001);
    _ = try posix.send(sender, "PAPERBEAT/1 nan 0 4 1 0", 0);
    try waitForDatagram(receiver.fd);
    try receiver.drain();
    try testing.expectEqual(rx, receiver.oscillator.anchor.?.rx_ns);
    try testing.expect(!receiver.oscillator.sample(rx + stale_ns).locked);
    std.Thread.sleep(stale_ns + fade_ns);
    try testing.expectEqual(audio.Snapshot{}, try updateAudio(&receiver, &analyzer));
    _ = try posix.send(sender, "{\"v\":1,\"bpm\":120,\"beat\":32,\"quantum\":4,\"playing\":true,\"ts_ns\":0}", 0);
    try waitForDatagram(receiver.fd);
    try testing.expect((try updateAudio(&receiver, &analyzer)).active == 1);
    const recovered = receiver.oscillator.anchor.?;
    try testing.expect(recovered.rx_ns >= rx and recovered.beat == 32);
}

fn waitForDatagram(fd: posix.socket_t) !void {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(usize, 1), try posix.poll(&fds, 1000));
    try testing.expect(fds[0].revents & posix.POLL.IN != 0);
}

test "UDP drains past 64 queued packets and cannot relock from a stalled receive queue" {
    var receiver = try Receiver.init(0);
    defer receiver.deinit();
    var address: std.net.Address = undefined;
    var address_len: posix.socklen_t = @sizeOf(std.net.Address);
    try posix.getsockname(receiver.fd, &address.any, &address_len);
    const sender = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, posix.IPPROTO.UDP);
    defer posix.close(sender);
    try posix.connect(sender, &address.any, address_len);

    const burst = 96;
    for (0..burst) |beat| {
        var buf: [64]u8 = undefined;
        const packet = try std.fmt.bufPrint(&buf, "PAPERBEAT/1 120 {d} 4 1 0", .{beat});
        _ = try posix.send(sender, packet, 0);
    }
    try waitForDatagram(receiver.fd);
    // Allow loopback delivery to finish before asserting which pending
    // packet was latest; readability alone proves only one queued packet.
    std.Thread.sleep(100 * ms);
    var analyzer: audio.AudioAnalyzer = .{};
    try testing.expectEqual(@as(f32, 1), (try updateAudio(&receiver, &analyzer)).active);
    const rx = receiver.oscillator.anchor.?.rx_ns;
    try testing.expectEqual(@as(f64, burst - 1), receiver.oscillator.anchor.?.beat);

    for (0..burst) |_| _ = try posix.send(sender, "PAPERBEAT/1 120 64 4 1 18446744073709551615", 0);
    try waitForDatagram(receiver.fd);
    std.Thread.sleep(stale_ns + fade_ns + 25 * ms);
    try testing.expectEqual(audio.Snapshot{}, try updateAudio(&receiver, &analyzer));
    try testing.expectEqual(rx, receiver.oscillator.anchor.?.rx_ns);
    try testing.expect(!receiver.oscillator.sample(try monotonicNs()).locked);
    var fds = [_]posix.pollfd{.{ .fd = receiver.fd, .events = posix.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(usize, 0), try posix.poll(&fds, 0));

    _ = try posix.send(sender, "PAPERBEAT/1 120 256 4 1 0", 0);
    try waitForDatagram(receiver.fd);
    try testing.expectEqual(@as(f32, 1), (try updateAudio(&receiver, &analyzer)).active);
    try testing.expectEqual(@as(f64, 256), receiver.oscillator.anchor.?.beat);
}

test "ClockStatus reports BPM, lock state, pulse, and smooth stale fade" {
    var clock: Oscillator = .{};
    try testing.expectEqual(ClockStatus{}, clock.sample(0).status());

    var packet = downbeat;
    packet.bpm = 128;
    clock.receive(packet, 0);
    const locked = clock.sample(0).status();
    try testing.expect(locked.locked and locked.playing);
    try testing.expectEqual(@as(f32, 1), locked.weight);
    try testing.expectEqual(@as(f32, 128), locked.bpm);
    try testing.expectEqual(@as(f32, 1), locked.pulse);

    const mid_fade = clock.sample(stale_ns + fade_ns / 2).status();
    try testing.expect(!mid_fade.locked);
    try testing.expectApproxEqAbs(@as(f32, 0.5), mid_fade.weight, 0.001);
    try testing.expectEqual(@as(f32, 128), mid_fade.bpm);

    try testing.expectEqual(ClockStatus{}, clock.sample(stale_ns + fade_ns).status());

    packet.playing = false;
    clock.receive(packet, stale_ns + fade_ns + 10 * ms);
    const paused = clock.sample(stale_ns + fade_ns + 20 * ms).status();
    try testing.expect(paused.locked and !paused.playing);
    try testing.expectEqual(@as(f32, 128), paused.bpm);
    try testing.expectEqual(@as(f32, 0), paused.pulse);
}

test "suspend-aware BOOTTIME expires stale anchors after >2.25s and invalidates on clock step" {
    if (builtin.os.tag == .linux and @hasField(posix.CLOCK, "BOOTTIME")) {
        try testing.expectEqual(posix.CLOCK.BOOTTIME, clock_id);
    }
    var receiver = Receiver{
        .fd = -1,
        .clocks = .{ .realtime = 1_000 * std.time.ns_per_s, .monotonic = 100 * std.time.ns_per_s },
    };
    const start_mono: u64 = 100 * std.time.ns_per_s;
    receiver.oscillator.receive(downbeat, start_mono);
    try testing.expect(receiver.oscillator.sample(start_mono + 500 * ms).locked);

    // After a >2.25s suspend where BOOTTIME advances with wall time, the anchor is expired.
    const post_suspend_mono = start_mono + stale_ns + fade_ns + 50 * ms;
    const expired = receiver.oscillator.sample(post_suspend_mono);
    try testing.expect(!expired.locked and expired.weight == 0);
    try testing.expectEqual(ClockStatus{}, expired.status());
    try testing.expectEqual(audio.Snapshot{}, expired.merge(.{}));

    // A clock discontinuity (>5ms realtime vs monotonic offset shift, e.g. wall step
    // or non-BOOTTIME suspend) invalidates the existing anchor and drops pending batch.
    receiver.oscillator.receive(downbeat, start_mono);
    try testing.expect(receiver.oscillator.anchor != null);
    const stepped = Clocks{
        .realtime = receiver.clocks.realtime + 5 * std.time.ns_per_s,
        .monotonic = receiver.clocks.monotonic + 10 * ms,
    };
    receiver.applyDrained(stepped, stepped, .{ .packet = downbeat, .timestamp = stepped.realtime }, false);
    try testing.expectEqual(@as(?Oscillator.Anchor, null), receiver.oscillator.anchor);
}

test "queued stop and restart within 0.5 beat snaps cleanly instead of slewing" {
    var receiver = try Receiver.init(0);
    defer receiver.deinit();
    var address: std.net.Address = undefined;
    var address_len: posix.socklen_t = @sizeOf(std.net.Address);
    try posix.getsockname(receiver.fd, &address.any, &address_len);
    const sender = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, posix.IPPROTO.UDP);
    defer posix.close(sender);
    try posix.connect(sender, &address.any, address_len);

    var analyzer: audio.AudioAnalyzer = .{};
    _ = try posix.send(sender, "PAPERBEAT/1 120 64.000 4 1 1000 artery", 0);
    try waitForDatagram(receiver.fd);
    _ = try updateAudio(&receiver, &analyzer);
    try testing.expectEqual(@as(f64, 64.0), receiver.oscillator.anchor.?.beat);
    try testing.expectEqual(@as(f64, 0.0), receiver.oscillator.anchor.?.correction);

    // Queue a stop followed immediately by a restart within 0.5 beat before draining.
    _ = try posix.send(sender, "PAPERBEAT/1 120 64.050 4 0 2000 artery", 0);
    _ = try posix.send(sender, "PAPERBEAT/1 120 64.250 4 1 3000 artery", 0);
    try waitForDatagram(receiver.fd);
    std.Thread.sleep(30 * ms);
    _ = try updateAudio(&receiver, &analyzer);
    const snapped = receiver.oscillator.anchor.?;
    try testing.expect(snapped.playing);
    try testing.expectEqual(@as(f64, 64.25), snapped.beat);
    try testing.expectEqual(@as(f64, 0.0), snapped.correction);

    // Without an intervening stop, a small <0.5 beat phase offset still slews normally.
    _ = try posix.send(sender, "PAPERBEAT/1 120 64.500 4 1 4000 artery", 0);
    try waitForDatagram(receiver.fd);
    std.Thread.sleep(30 * ms);
    _ = try updateAudio(&receiver, &analyzer);
    const slewed = receiver.oscillator.anchor.?;
    try testing.expect(slewed.playing);
    try testing.expect(slewed.correction != 0.0);
}
