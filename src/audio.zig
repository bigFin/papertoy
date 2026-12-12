const std = @import("std");
const texture = @import("audio_texture.zig");
pub const TextureSnapshot = texture.TextureSnapshot;

const Allocator = std.mem.Allocator;

pub const Snapshot = struct {
    level: f32 = 0,
    bass: f32 = 0,
    mid: f32 = 0,
    treble: f32 = 0,
    beat: f32 = 0,
    active: f32 = 0,
    impact: f32 = 0,
    energy: f32 = 0,
    drive: f32 = 0,
    brightness: f32 = 0,
};

/// Render-facing vec4 groups derived from an audio snapshot.
/// Keep this mapping centralized so base shaders and postprocess passes agree.
pub const UniformPayload = struct {
    bands: [4]f32,
    state: [4]f32,
    visualizer: [4]f32,

    pub fn fromSnapshot(snapshot: Snapshot) UniformPayload {
        return .{
            .bands = .{ snapshot.level, snapshot.bass, snapshot.mid, snapshot.treble },
            .state = .{ snapshot.beat, snapshot.active, 0, 0 },
            .visualizer = .{ snapshot.impact, snapshot.energy, snapshot.drive, snapshot.brightness },
        };
    }

    pub fn timeMultiplier(self: UniformPayload, strength: f32) f32 {
        const excitement = (self.impact() * 1.1) + (self.drive() * 0.55) + (self.energy() * 0.25);
        return 1.0 + (std.math.clamp(excitement, 0, 2.5) * strength);
    }

    pub fn visualFx(self: UniformPayload, strength: f32) [4]f32 {
        return .{
            clamp01Range(self.impact() * strength, 1.5),
            clamp01Range(self.drive() * strength * 0.85, 1.2),
            clamp01Range(self.brightness() * strength * 0.75, 1.2),
            clamp01Range(self.energy() * strength * 0.65, 1.0),
        };
    }

    pub fn withEffectStrength(self: UniformPayload, strength: f32) UniformPayload {
        var result = self;
        result.visualizer = .{
            self.impact() * strength,
            self.energy() * strength,
            self.drive(),
            self.brightness() * strength,
        };
        return result;
    }

    pub fn impact(self: UniformPayload) f32 {
        return self.visualizer[0];
    }

    pub fn energy(self: UniformPayload) f32 {
        return self.visualizer[1];
    }

    pub fn drive(self: UniformPayload) f32 {
        return self.visualizer[2];
    }

    pub fn brightness(self: UniformPayload) f32 {
        return self.visualizer[3];
    }
};

fn clamp01Range(value: f32, max_value: f32) f32 {
    return std.math.clamp(value, 0, max_value);
}

fn expectVec4Approx(expected: [4]f32, actual: [4]f32) !void {
    for (expected, actual) |expected_value, actual_value| {
        try std.testing.expectApproxEqAbs(expected_value, actual_value, 0.0001);
    }
}

test "time and visual response scale independently and stay calm in silence" {
    const music = UniformPayload.fromSnapshot(.{ .impact = 0.5, .drive = 0.5, .energy = 0.5, .brightness = 0.5 });
    const silence = UniformPayload.fromSnapshot(.{});
    for ([_]f32{ 0, 0.5, 1, 1.35, 2 }) |s| {
        try std.testing.expectApproxEqAbs(1 + 0.95 * s, music.timeMultiplier(s), 0.0001);
        try expectVec4Approx(.{ 0.5 * s, 0.425 * s, 0.375 * s, 0.325 * s }, music.visualFx(s));
        try std.testing.expectEqual(@as(f32, 1), silence.timeMultiplier(s));
        try expectVec4Approx(.{ 0, 0, 0, 0 }, silence.visualFx(s));
    }
}

pub const Config = struct {
    enabled: bool = false,
    texture_requested: bool = false,
    target: ?[]const u8 = null,
    capture_mode: CaptureMode = .sink,
};

pub const CaptureMode = enum {
    sink,
    source,
    both,

    fn matches(self: CaptureMode, class: []const u8) bool {
        return switch (self) {
            .both => false, // Only individual directions may resolve a node.
            .sink => std.mem.eql(u8, class, "Audio/Sink") or std.mem.eql(u8, class, "Audio/Sink/Virtual"),
            .source => std.mem.eql(u8, class, "Audio/Source") or std.mem.eql(u8, class, "Audio/Source/Virtual"),
        };
    }
};

// WirePlumber checks target direction for names, but not numeric serials.
// Never give the recorder a number, a pw-cat auto target, or empty input.
fn usableNodeName(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, "auto") or !std.mem.eql(u8, name, std.mem.trim(u8, name, " \t\r\n"))) return false;
    _ = std.fmt.parseFloat(f64, name) catch return true;
    return false;
}

test "recorder targets cannot request auto routing or bypass name-based direction checks" {
    for ([_][]const u8{ "", "auto", "0", "-1", "+12", "0x2a", "1.0", "1e2", " 123" }) |name|
        try std.testing.expect(!usableNodeName(name));
    try std.testing.expect(usableNodeName("alsa_output.card.analog-stereo"));
}

const target_refresh_interval_ns = 2 * std.time.ns_per_s;
const failure_retry_interval_ns = 10 * std.time.ns_per_s;

const SharedState = struct {
    mixer: Mixer = .{},
    mix_into: ?*SharedState = null,
    mutex: std.Thread.Mutex = .{},
    texture_requested: bool = false,
    image: TextureSnapshot = .{},
    snapshot: Snapshot = .{},
    terminated: bool = false,
    stalled: bool = false,
    stop_reader: std.Thread.ResetEvent = .{},
    target: ?[]u8 = null,
    target_changed: bool = false,

    // Caller holds mutex; return the previous name for off-thread disposal.
    fn takeTarget(self: *SharedState, cached: *?[]u8) void {
        if (!self.target_changed) return;
        std.mem.swap(?[]u8, cached, &self.target);
        self.target_changed = false;
    }

    fn publishImage(self: *SharedState, image: *const TextureSnapshot) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const generation = self.image.generation +% 1;
        self.image = image.*;
        self.image.generation = generation;
    }
};

const CaptureBackend = struct {
    child: Tool,
    thread: std.Thread,
};

// Poll both the exec handshake and stdout: even a tool that closes stdout
// before hanging, or ignores SIGTERM, must not hold up shutdown.
const Tool = struct {
    pid: std.posix.pid_t,
    stdout: std.fs.File,
    reaped: bool = false,

    fn start(owner: *Supervisor, argv: []const []const u8, recorder: bool) !Tool {
        if (owner.stop.isSet()) return error.Stopped;
        var child = std.process.Child.init(argv, owner.allocator);
        child.stdin_behavior = .Ignore;
        child.stdout_behavior = .Pipe;
        child.stderr_behavior = if (recorder) .Inherit else .Ignore;
        try child.spawn();
        // Tool owns both the pipe and the responsibility to reap the child.
        var tool = Tool{ .pid = child.id, .stdout = child.stdout.? };
        errdefer tool.close();
        if (child.err_pipe) |fd| {
            errdefer std.posix.close(fd);
            var timer = try std.time.Timer.start();
            while (!try readable(fd)) {
                if (owner.stop.isSet()) return error.Stopped;
                if (timer.read() >= target_refresh_interval_ns) return error.Timeout;
            }
        }
        try child.waitForSpawn();
        return tool;
    }

    fn readable(fd: std.posix.fd_t) !bool {
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        return try std.posix.poll(&fds, 25) != 0;
    }

    fn reap(self: *Tool) ?u32 {
        const result = std.posix.waitpid(self.pid, std.posix.W.NOHANG);
        if (result.pid == 0) return null;
        self.reaped = true;
        return result.status;
    }

    fn close(self: *Tool) void {
        self.stdout.close();
        if (self.reaped) return;
        std.posix.kill(self.pid, std.posix.SIG.KILL) catch {};
        _ = std.posix.waitpid(self.pid, 0);
        self.reaped = true;
    }
};

test "closing successive long-running tools reaps each killed child" {
    var owner = Supervisor{ .allocator = std.testing.allocator };
    for (0..4) |_| {
        var tool = try Tool.start(&owner, &.{ "sleep", "5" }, false);
        tool.close();
        try std.testing.expectError(error.ProcessNotFound, std.posix.kill(tool.pid, 0));
    }
}

fn audioLog(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return;
    writeDiagnostic(std.posix.STDERR_FILENO, line);
}

fn writeDiagnostic(fd: std.posix.fd_t, line: []const u8) void {
    const linux = std.os.linux;
    var stat: linux.Stat = undefined;
    if (linux.fstat(fd, &stat) != 0) return;
    const mode = stat.mode;
    if (std.posix.S.ISREG(mode)) {
        // Preserve the inherited file offset for redirected logs.
        _ = linux.write(fd, line.ptr, line.len);
        return;
    }
    if (std.posix.S.ISSOCK(mode)) {
        _ = linux.sendto(fd, line.ptr, line.len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
        return;
    }
    // Reopen rather than dup: O_NONBLOCK must not affect other stderr writers.
    // A readiness check alone races with another writer filling the pipe.
    var path_buf: [32]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buf, "/proc/self/fd/{d}", .{fd}) catch return;
    const out = std.posix.openZ(path, .{ .ACCMODE = .WRONLY, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0) catch return;
    defer std.posix.close(out);
    _ = linux.write(out, line.ptr, line.len);
}

test "audio diagnostics drop lines on a saturated blocking pipe and resume after draining" {
    const pipe = try std.posix.pipe();
    defer std.posix.close(pipe[0]);
    defer std.posix.close(pipe[1]);
    var buf: [4096]u8 = @splat(0);
    var fds = [_]std.posix.pollfd{.{ .fd = pipe[1], .events = std.posix.POLL.OUT, .revents = 0 }};
    var filled: usize = 0;
    while (try std.posix.poll(&fds, 0) != 0) filled += try std.posix.write(pipe[1], &buf);
    var timer = try std.time.Timer.start();
    writeDiagnostic(pipe[1], "dropped\n");
    try std.testing.expect(timer.read() < 100 * std.time.ns_per_ms);
    while (filled != 0) filled -= try std.posix.read(pipe[0], &buf);
    writeDiagnostic(pipe[1], "ready\n");
    fds[0] = .{ .fd = pipe[0], .events = std.posix.POLL.IN, .revents = 0 };
    try std.testing.expectEqual(1, try std.posix.poll(&fds, 0));
    try std.testing.expectEqualStrings("ready\n", buf[0..try std.posix.read(pipe[0], &buf)]);
}

const AnalyzerState = struct {
    low_lp: f32 = 0,
    mid_lp: f32 = 0,
    level_smooth: f32 = 0,
    bass_smooth: f32 = 0,
    mid_smooth: f32 = 0,
    treble_smooth: f32 = 0,
    beat: f32 = 0,
    level_baseline: f32 = 0,
    active_hold: f32 = 0,
    energy_smooth: f32 = 0,
    drive_smooth: f32 = 0,
    impact_smooth: f32 = 0,
    brightness_smooth: f32 = 0,

    // Specialize for null or *texture.Analyzer outside the sample loop.
    fn update(self: *AnalyzerState, shared: *SharedState, samples: []const f32, fft: anytype) void {
        if (samples.len == 0) return;

        var level_energy: f32 = 0;
        var bass_energy: f32 = 0;
        var mid_energy: f32 = 0;
        var treble_energy: f32 = 0;
        var frame_count: usize = 0;

        for (samples) |mono| {
            if (@TypeOf(fft) != @TypeOf(null) and fft.push(mono)) {
                const image = fft.analyze();
                shared.publishImage(&image);
            }

            self.low_lp += 0.025 * (mono - self.low_lp);
            self.mid_lp += 0.18 * (mono - self.mid_lp);

            const bass = self.low_lp;
            const mid = self.mid_lp - self.low_lp;
            const treble = mono - self.mid_lp;

            level_energy += mono * mono;
            bass_energy += bass * bass;
            mid_energy += mid * mid;
            treble_energy += treble * treble;
            frame_count += 1;
        }

        if (frame_count == 0) return;
        const sample_count: f32 = @floatFromInt(frame_count);

        const level = normalizeRms(level_energy / sample_count, 4.0);
        const bass = normalizeRms(bass_energy / sample_count, 6.0);
        const mid = normalizeRms(mid_energy / sample_count, 6.0);
        const treble = normalizeRms(treble_energy / sample_count, 8.0);

        self.level_smooth = smooth(self.level_smooth, level, 0.35, 0.08);
        self.bass_smooth = smooth(self.bass_smooth, bass, 0.35, 0.10);
        self.mid_smooth = smooth(self.mid_smooth, mid, 0.35, 0.10);
        self.treble_smooth = smooth(self.treble_smooth, treble, 0.35, 0.10);

        self.level_baseline = (self.level_baseline * 0.985) + (self.level_smooth * 0.015);

        const onset = @max(0.0, self.level_smooth - (self.level_baseline * 1.35));
        self.beat = @max(self.beat * 0.84, clamp01(onset * 6.0));

        const impact = clamp01((self.bass_smooth * 0.75) + (self.beat * 1.15));
        const energy = clamp01((self.level_smooth * 0.55) + (self.mid_smooth * 0.20) + (self.bass_smooth * 0.25));
        const drive_target = clamp01((self.level_smooth * 0.35) + (self.bass_smooth * 0.35) + (self.mid_smooth * 0.30));
        const brightness = clamp01((self.treble_smooth * 0.75) + (self.mid_smooth * 0.25));

        self.impact_smooth = smooth(self.impact_smooth, impact, 0.45, 0.16);
        self.energy_smooth = smooth(self.energy_smooth, energy, 0.20, 0.05);
        self.drive_smooth = smooth(self.drive_smooth, drive_target, 0.08, 0.02);
        self.brightness_smooth = smooth(self.brightness_smooth, brightness, 0.18, 0.06);

        if (self.level_smooth > 0.025 or self.beat > 0.05) {
            self.active_hold = 1.0;
        } else {
            self.active_hold = @max(0.0, self.active_hold - 0.05);
        }

        shared.mutex.lock();
        defer shared.mutex.unlock();
        shared.snapshot = .{
            .level = self.level_smooth,
            .bass = self.bass_smooth,
            .mid = self.mid_smooth,
            .treble = self.treble_smooth,
            .beat = self.beat,
            .active = if (self.active_hold > 0) 1 else 0,
            .impact = self.impact_smooth,
            .energy = self.energy_smooth,
            .drive = self.drive_smooth,
            .brightness = self.brightness_smooth,
        };
    }

    fn sampleToFloat(lo: u8, hi: u8) f32 {
        const sample = @as(i16, @bitCast(@as(u16, lo) | (@as(u16, hi) << 8)));
        return @as(f32, @floatFromInt(sample)) / 32768.0;
    }

    fn normalizeRms(mean_square: f32, gain: f32) f32 {
        return clamp01(std.math.sqrt(mean_square) * gain);
    }

    fn smooth(current: f32, target: f32, attack: f32, release: f32) f32 {
        const factor = if (target > current) attack else release;
        return current + ((target - current) * factor);
    }

    fn clamp01(value: f32) f32 {
        return std.math.clamp(value, 0, 1);
    }
};

fn downmix(bytes: []const u8, samples: []f32) []f32 {
    const frames = samples[0 .. bytes.len / 4];
    for (frames, 0..) |*sample, i| {
        const b = bytes[i * 4 ..];
        sample.* = 0.5 * (AnalyzerState.sampleToFloat(b[0], b[1]) + AnalyzerState.sampleToFloat(b[2], b[3]));
    }
    return frames;
}

// Pair frames in order despite different pipe read sizes. Bound skew to one
// block (~21 ms); never wait on a missing peer. When both locks are needed,
// take the mixer before SharedState, including for texture demand changes.
const Mixer = struct {
    mutex: std.Thread.Mutex = .{},
    live: [2]bool = .{ false, false },
    pos: [2]u64 = .{ 0, 0 },
    out_pos: u64 = 0,
    ahead: u1 = 0,
    pending: [1024]f32 = undefined,
    len: usize = 0,
    analyzer: AnalyzerState = .{},
    fft: texture.Analyzer = .{},

    fn publish(self: *Mixer, shared: *SharedState, samples: []const f32) void {
        self.out_pos += samples.len;
        if (shared.texture_requested) {
            self.analyzer.update(shared, samples, &self.fft);
        } else self.analyzer.update(shared, samples, null);
    }

    // Synchronize on the first complete PCM frame, not process launch:
    // PipeWire can take several blocks to establish the new links.
    fn joinTimeline(self: *Mixer, side: u1) void {
        self.live[side] = true;
        self.pos[side] = self.out_pos;
    }

    // Only a block with usable frames refreshes the reader's stall timer.
    // A dropped graph cycle can otherwise leave a recorder permanently late.
    fn push(self: *Mixer, shared: *SharedState, side: u1, samples: []f32) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        // Rejoin at the current output frame after a stall. Otherwise count
        // even late input, but never emit a frame we already played solo.
        if (!self.live[side]) self.joinTimeline(side);
        const late = self.out_pos -| self.pos[side];
        self.pos[side] += samples.len;
        if (late >= samples.len) return false;
        var rest = samples[@intCast(late)..];
        if (!self.live[~side]) {
            self.publish(shared, rest);
            return true;
        }
        if (self.ahead != side) {
            const n = @min(self.len, rest.len);
            for (rest[0..n], self.pending[0..n]) |*s, peer|
                s.* = std.math.clamp(s.* + peer, -1, 1);
            self.publish(shared, rest[0..n]);
            self.consume(n);
            rest = rest[n..];
        }
        if (rest.len == 0) return true;
        self.ahead = side;
        const excess = (self.len + rest.len) -| self.pending.len;
        if (excess != 0) {
            const buffered = @min(self.len, excess);
            self.publish(shared, self.pending[0..buffered]);
            self.consume(buffered);
            self.publish(shared, rest[0 .. excess - buffered]);
            rest = rest[excess - buffered ..];
        }
        @memcpy(self.pending[self.len..][0..rest.len], rest);
        self.len += rest.len;
        return true;
    }

    fn consume(self: *Mixer, n: usize) void {
        self.len -= n;
        std.mem.copyForwards(f32, self.pending[0..self.len], self.pending[n..][0..self.len]);
    }

    fn disconnect(self: *Mixer, shared: *SharedState, side: u1) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.live[side]) return;
        self.live[side] = false;
        defer self.len = 0;
        if (self.live[~side]) {
            if (self.ahead != side) self.publish(shared, self.pending[0..self.len]);
            return;
        }
        self.out_pos = 0;
        self.analyzer = .{};
        self.fft = .{};
        shared.mutex.lock();
        defer shared.mutex.unlock();
        shared.snapshot = .{};
        if (shared.texture_requested) shared.image.clear();
    }
};

fn snapshotFromAnalyzer(analyzer: *AnalyzerState, bytes: []const u8) Snapshot {
    var shared: SharedState = .{};
    var samples: [4096]f32 = undefined;
    analyzer.update(&shared, downmix(bytes, &samples), null);
    shared.mutex.lock();
    defer shared.mutex.unlock();
    return shared.snapshot;
}

fn writeStereoSample(bytes: []u8, frame_index: usize, left: i16, right: i16) void {
    const offset = frame_index * 4;
    writeSample(bytes[offset..][0..2], left);
    writeSample(bytes[offset + 2 ..][0..2], right);
}

fn writeSample(bytes: []u8, sample: i16) void {
    const value: u16 = @bitCast(sample);
    bytes[0] = @truncate(value);
    bytes[1] = @truncate(value >> 8);
}

test "AnalyzerState keeps silence inactive" {
    var analyzer: AnalyzerState = .{};
    var silence = [_]u8{0} ** 4096;

    var snapshot: Snapshot = .{};
    for (0..8) |_| {
        snapshot = snapshotFromAnalyzer(&analyzer, &silence);
    }

    try std.testing.expectEqual(@as(f32, 0), snapshot.active);
    try std.testing.expectEqual(@as(f32, 0), snapshot.level);
    try std.testing.expectEqual(@as(f32, 0), snapshot.bass);
    try std.testing.expectEqual(@as(f32, 0), snapshot.mid);
    try std.testing.expectEqual(@as(f32, 0), snapshot.treble);
    try std.testing.expectEqual(@as(f32, 0), snapshot.impact);
}

test "AnalyzerState reports active energy for loud samples" {
    var analyzer: AnalyzerState = .{};
    var samples: [4096]u8 = undefined;
    for (0..(samples.len / 4)) |frame| {
        const sample: i16 = if (frame % 2 == 0) 18000 else -18000;
        writeStereoSample(&samples, frame, sample, sample);
    }

    var snapshot: Snapshot = .{};
    for (0..8) |_| {
        snapshot = snapshotFromAnalyzer(&analyzer, &samples);
    }

    try std.testing.expectEqual(@as(f32, 1), snapshot.active);
    try std.testing.expect(snapshot.level > 0.1);
    try std.testing.expect(snapshot.mid > 0.1 or snapshot.treble > 0.1);
    try std.testing.expect(snapshot.impact > 0.1);
    try std.testing.expect(snapshot.energy > 0.1);
}

test "AnalyzerState ignores incomplete trailing frames" {
    var analyzer: AnalyzerState = .{};
    var samples: [4101]u8 = undefined;
    @memset(&samples, 0);
    for (0..((samples.len - 1) / 4)) |frame| {
        writeStereoSample(&samples, frame, 12000, 12000);
    }
    samples[samples.len - 1] = 0xff;

    const snapshot = snapshotFromAnalyzer(&analyzer, &samples);

    try std.testing.expectEqual(@as(f32, 1), snapshot.active);
    try std.testing.expect(snapshot.level > 0.1);
}

test "UniformPayload packs snapshot values for render uniforms" {
    const snapshot: Snapshot = .{
        .level = 0.1,
        .bass = 0.2,
        .mid = 0.3,
        .treble = 0.4,
        .beat = 0.5,
        .active = 1.0,
        .impact = 0.6,
        .energy = 0.7,
        .drive = 0.8,
        .brightness = 0.9,
    };

    const payload = UniformPayload.fromSnapshot(snapshot);

    try std.testing.expectEqual([4]f32{ 0.1, 0.2, 0.3, 0.4 }, payload.bands);
    try std.testing.expectEqual([4]f32{ 0.5, 1.0, 0, 0 }, payload.state);
    try std.testing.expectEqual([4]f32{ 0.6, 0.7, 0.8, 0.9 }, payload.visualizer);
}

test "UniformPayload derives visual and postprocess effect channels" {
    const payload = UniformPayload.fromSnapshot(.{
        .impact = 1.0,
        .energy = 0.5,
        .drive = 0.75,
        .brightness = 0.25,
    });

    try expectVec4Approx(.{ 1.5, 1.2, 0.375, 0.65 }, payload.visualFx(2.0));
    try expectVec4Approx(.{ 1.5, 0.75, 0.75, 0.375 }, payload.withEffectStrength(1.5).visualizer);
}

/// Render-thread cache. The supervisor has a stable address even when this
/// value moves on return from init. Disabled audio needs no allocation.
pub const AudioAnalyzer = struct {
    supervisor: ?*Supervisor = null,
    source: ?*Supervisor = null,
    capture_mode: CaptureMode = .sink,
    active_target: ?[]u8 = null,
    source_target: ?[]u8 = null,
    latest: Snapshot = .{},
    image: TextureSnapshot = .{},

    pub fn init(allocator: Allocator, config: Config) AudioAnalyzer {
        var self = AudioAnalyzer{ .capture_mode = config.capture_mode };
        if (!config.enabled or (config.capture_mode == .both and config.target != null)) return self;
        self.supervisor = start(allocator, config, null) orelse return self;
        if (config.capture_mode == .both)
            self.source = start(allocator, config, &self.supervisor.?.shared);
        return self;
    }

    fn start(allocator: Allocator, config: Config, mix_into: ?*SharedState) ?*Supervisor {
        const owner = allocator.create(Supervisor) catch return null;
        owner.* = .{
            .allocator = allocator,
            .requested_target = config.target,
            .shared = .{ .texture_requested = config.texture_requested, .mix_into = mix_into },
            .capture_mode = if (mix_into != null) .source else if (config.capture_mode == .both) .sink else config.capture_mode,
        };
        owner.thread = std.Thread.spawn(.{}, Supervisor.run, .{owner}) catch |err| {
            allocator.destroy(owner);
            audioLog("warning: cannot start audio supervisor: {}", .{err});
            return null;
        };
        return owner;
    }

    pub fn deinit(self: *AudioAnalyzer) void {
        const owner = self.supervisor orelse return;
        owner.stop.set();
        // The secondary reader borrows the primary's mixer until joined.
        if (self.source) |source| {
            source.stop.set();
            source.thread.join();
            if (self.source_target) |name| source.allocator.free(name);
            if (source.shared.target) |name| source.allocator.free(name);
            source.allocator.destroy(source);
        }
        owner.thread.join();
        if (self.active_target) |name| owner.allocator.free(name);
        if (owner.shared.target) |name| owner.allocator.free(name);
        owner.allocator.destroy(owner);
        self.* = .{};
    }

    // Both capture readers publish through the primary mixer. Changing demand
    // must never start a supervisor or otherwise grant capture permission.
    pub fn requestTexture(self: *AudioAnalyzer, requested: bool) void {
        const owner = self.supervisor orelse return;
        const shared = &owner.shared;
        // Only the render thread changes demand. Publish to both readers
        // atomically with the reset, after any in-flight FFT has completed.
        if (shared.texture_requested == requested) return;
        shared.mixer.mutex.lock();
        defer shared.mixer.mutex.unlock();
        shared.mutex.lock();
        defer shared.mutex.unlock();
        shared.texture_requested = requested;
        if (!requested) {
            shared.mixer.fft = .{};
            shared.image.clear();
            self.image = shared.image;
        }
    }

    pub fn update(self: *AudioAnalyzer) void {
        const owner = self.supervisor orelse return;
        if (self.source) |source| {
            if (source.shared.mutex.tryLock()) {
                source.shared.takeTarget(&self.source_target);
                source.shared.mutex.unlock();
            }
        }
        const shared = &owner.shared;
        if (!shared.mutex.tryLock()) return;
        defer shared.mutex.unlock();
        self.latest = shared.snapshot;
        if (shared.texture_requested and self.image.generation != shared.image.generation)
            self.image = shared.image;
        shared.takeTarget(&self.active_target);
    }

    pub fn snapshot(self: *const AudioAnalyzer) Snapshot {
        return self.latest;
    }

    pub fn activeTarget(self: *const AudioAnalyzer) ?[]const u8 {
        return self.active_target;
    }

    pub fn captureModeLabel(self: *const AudioAnalyzer) []const u8 {
        return modeLabel(self.capture_mode);
    }
};

fn modeLabel(mode: CaptureMode) []const u8 {
    return switch (mode) {
        .sink => "sink-monitor",
        .source => "microphone/source",
        .both => "sink-monitor + microphone/source",
    };
}

const Supervisor = struct {
    allocator: Allocator,
    requested_target: ?[]const u8 = null,
    capture_mode: CaptureMode = .sink,
    active_target: ?[]u8 = null,
    serial_pin_name: ?[]u8 = null,
    backend: ?CaptureBackend = null,
    shared: SharedState = .{},
    stop: std.Thread.ResetEvent = .{},
    thread: std.Thread = undefined,
    inspect_override: ?[]const []const u8 = null,

    fn run(self: *Supervisor) void {
        defer if (self.serial_pin_name) |name| self.allocator.free(name);
        defer self.clearBackend();
        while (!self.stop.isSet()) {
            const delay = self.refresh();
            self.stop.timedWait(delay) catch continue;
        }
    }

    fn refresh(self: *Supervisor) u64 {
        const target = (if (self.requested_target) |manual_target|
            self.resolvePinnedTarget(manual_target)
        else
            self.resolveDefaultTarget()) catch |err| {
            self.clearBackend();
            if (self.stop.isSet()) return 0;
            audioLog("warning: failed to resolve {s} audio target ({s}): {s}; retrying", .{ self.requested_target orelse "default", modeLabel(self.capture_mode), resolveTargetErrorMessage(err) });
            return failure_retry_interval_ns;
        };
        const target_changed = self.active_target == null or !std.mem.eql(u8, self.active_target.?, target);
        if (!target_changed and !self.backendTerminated()) {
            self.allocator.free(target);
            return target_refresh_interval_ns;
        }

        self.clearBackend();

        audioLog("info: audio-reactive target: {s} ({s}, {s})", .{ target, modeLabel(self.capture_mode), if (self.requested_target != null) "manual" else "auto" });
        self.startPipeWire(target) catch |err| {
            defer self.allocator.free(target);
            self.clearBackend();
            if (self.stop.isSet()) return 0;
            audioLog("warning: failed to start audio-reactive capture via pw-record for target '{s}': {s}; retrying", .{
                target,
                pipeWireStartErrorMessage(err),
            });
            return failure_retry_interval_ns;
        };
        self.active_target = target;
        return target_refresh_interval_ns;
    }

    fn startPipeWire(self: *Supervisor, target: []const u8) !void {
        const argv = [_][]const u8{
            "pw-record",
            "--target",
            target,
            "-P",
            "node.dont-fallback=true node.dont-move=true node.dont-reconnect=true",
            "-P",
            switch (self.capture_mode) {
                .sink => "stream.capture.sink=true",
                .source => "stream.capture.sink=false",
                .both => unreachable,
            },
            "--raw",
            "--rate",
            "48000",
            "--channels",
            "2",
            "--format",
            "s16",
            "-",
        };

        var child = try Tool.start(self, &argv, true);
        errdefer child.close();
        const name = try self.allocator.dupe(u8, target);
        self.shared.stop_reader.reset();
        self.publishTarget(name);
        const thread = try std.Thread.spawn(.{}, captureMain, .{ &self.shared, child.stdout });
        self.backend = .{ .child = child, .thread = thread };
    }

    fn publishTarget(self: *Supervisor, target: ?[]u8) void {
        self.shared.mutex.lock();
        const old = self.shared.target;
        self.shared.target = target;
        self.shared.target_changed = true;
        self.shared.terminated = false;
        self.shared.stalled = false;
        self.shared.mutex.unlock();
        if (old) |name| self.allocator.free(name);
    }

    fn clearBackend(self: *Supervisor) void {
        if (self.backend) |*backend| {
            self.shared.stop_reader.set();
            backend.thread.join();
            backend.child.close();
            self.backend = null;
        }
        self.publishTarget(null);
        if (self.active_target) |target| self.allocator.free(target);
        self.active_target = null;
    }

    fn backendTerminated(self: *Supervisor) bool {
        self.shared.mutex.lock();
        defer self.shared.mutex.unlock();
        return self.shared.terminated or self.shared.stalled;
    }

    fn query(self: *Supervisor, argv: []const []const u8, limit: usize, failure: anyerror) ![]u8 {
        var tool = try Tool.start(self, argv, false);
        defer tool.close();
        var output: std.ArrayList(u8) = .empty;
        errdefer output.deinit(self.allocator);
        var timer = try std.time.Timer.start();
        var eof = false;
        while (!self.stop.isSet()) {
            if (timer.read() >= target_refresh_interval_ns) return error.Timeout;
            if (eof) {
                if (tool.reap()) |status| {
                    if (status != 0) return failure;
                    return output.toOwnedSlice(self.allocator);
                }
                self.stop.timedWait(std.time.ns_per_ms) catch continue;
                return error.Stopped;
            }
            const stdout = tool.stdout;
            if (!try Tool.readable(stdout.handle)) continue;
            var buffer: [16384]u8 = undefined;
            const n = try stdout.read(&buffer);
            if (n > limit - output.items.len) return error.StdoutStreamTooLong;
            try output.appendSlice(self.allocator, buffer[0..n]);
            eof = n == 0;
        }
        return error.Stopped;
    }

    fn resolvePinnedTarget(self: *Supervisor, pin: []const u8) ![]u8 {
        // wpctl inspect accepts numeric *global IDs*, not node names or serials.
        // Query Node objects only; compare the pin as data, never as a pattern.
        const output = try self.query(&.{ "pw-dump", "Node" }, 16 * 1024 * 1024, error.PipeWireQueryFailed);
        defer self.allocator.free(output);
        return self.parsePinnedTarget(pin, output);
    }

    fn parsePinnedTarget(self: *Supervisor, pin: []const u8, output: []const u8) ![]u8 {
        const Props = struct { @"node.name": []const u8 = "", @"media.class": []const u8 = "", @"object.serial": ?u64 = null, @"object.path": []const u8 = "" };
        const Node = struct { type: []const u8, info: struct { props: Props } };
        const nodes = try std.json.parseFromSlice([]Node, self.allocator, output, .{ .ignore_unknown_fields = true });
        defer nodes.deinit();
        const serial = std.fmt.parseUnsigned(u64, pin, 10) catch null;
        var found: ?[]const u8 = null;
        for (nodes.value) |node| {
            const p = node.info.props;
            if (!std.mem.eql(u8, node.type, "PipeWire:Interface:Node")) continue;
            const matches_pin = if (serial != null) serial == p.@"object.serial" else std.mem.eql(u8, pin, p.@"node.name");
            if (!matches_pin) continue;
            if (found != null or !self.capture_mode.matches(p.@"media.class") or !usableNodeName(p.@"node.name")) return error.InvalidAudioTarget;
            found = p.@"node.name";
        }
        const name = found orelse return error.PinnedAudioTargetNotFound;
        // WirePlumber also matches object.path. The resolved name, even from a
        // unique serial, must identify a single node when passed to pw-record.
        var matching_names: usize = 0;
        for (nodes.value) |node| {
            const p = node.info.props;
            if (std.mem.eql(u8, p.@"node.name", name) or std.mem.eql(u8, p.@"object.path", name)) matching_names += 1;
        }
        if (matching_names != 1) return error.InvalidAudioTarget;
        if (serial != null) {
            // A restarted server may issue the old serial to a different device.
            if (self.serial_pin_name) |old| {
                if (!std.mem.eql(u8, old, name)) return error.InvalidAudioTarget;
            } else self.serial_pin_name = try self.allocator.dupe(u8, name);
        }
        return self.allocator.dupe(u8, name);
    }

    fn resolveDefaultTarget(self: *Supervisor) ![]u8 {
        const default_object = switch (self.capture_mode) {
            .sink => "@DEFAULT_AUDIO_SINK@",
            .source => "@DEFAULT_AUDIO_SOURCE@",
            .both => unreachable,
        };
        const argv: []const []const u8 = &.{ "wpctl", "inspect", default_object };
        const output = try self.query(self.inspect_override orelse argv, 64 * 1024, error.WpctlFailed);
        defer self.allocator.free(output);
        return self.parseDefaultTarget(output);
    }

    fn parseDefaultTarget(self: *Supervisor, output: []const u8) ![]u8 {
        var name: ?[]const u8 = null;
        var class: ?[]const u8 = null;
        var lines = std.mem.splitScalar(u8, output, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            inline for (.{ "* node.name = \"", "* media.class = \"" }, .{ &name, &class }) |prefix, out| {
                if (trimmed.len > prefix.len and std.mem.startsWith(u8, trimmed, prefix) and trimmed[trimmed.len - 1] == '"') out.* = trimmed[prefix.len .. trimmed.len - 1];
            }
        }
        if (name) |target| {
            if (!self.capture_mode.matches(class orelse "") or !usableNodeName(target)) return error.InvalidAudioTarget;
            return self.allocator.dupe(u8, target);
        }
        return switch (self.capture_mode) {
            .sink => error.DefaultAudioSinkNotFound,
            .source => error.DefaultAudioSourceNotFound,
            .both => unreachable,
        };
    }

    fn captureMain(shared: *SharedState, stdout: std.fs.File) void {
        const output = shared.mix_into orelse shared;
        const side: u1 = @intFromBool(shared.mix_into != null);
        defer {
            output.mixer.disconnect(output, side);
            shared.mutex.lock();
            shared.terminated = true;
            shared.mutex.unlock();
        }

        var samples: [1024]f32 = undefined;
        var idle = std.time.Timer.start() catch return;
        var stalled = false;
        var buffer: [4096]u8 = undefined;
        var framed_buffer: [4099]u8 = undefined;
        var carry: [3]u8 = undefined;
        var carry_len: usize = 0;

        while (!shared.stop_reader.isSet()) {
            const ready = Tool.readable(stdout.handle) catch return;
            if (!stalled and idle.read() >= 500 * std.time.ns_per_ms) {
                output.mixer.disconnect(output, side);
                // Accept a spontaneous resume, but replace a stuck recorder
                // on its next discovery pass, without touching its peer.
                shared.mutex.lock();
                shared.stalled = true;
                shared.mutex.unlock();
                stalled = true;
            }
            if (!ready) continue;
            const bytes_read = stdout.read(&buffer) catch |err| {
                audioLog("warning: audio capture stream closed: {}", .{err});
                return;
            };
            if (bytes_read == 0) return;

            const input = if (carry_len == 0) blk: {
                break :blk buffer[0..bytes_read];
            } else blk: {
                @memcpy(framed_buffer[0..carry_len], carry[0..carry_len]);
                @memcpy(framed_buffer[carry_len .. carry_len + bytes_read], buffer[0..bytes_read]);
                break :blk framed_buffer[0 .. carry_len + bytes_read];
            };
            carry_len = input.len % 4;
            if (carry_len != 0) {
                @memcpy(carry[0..carry_len], input[input.len - carry_len ..]);
            }
            const frames = input[0 .. input.len - carry_len];
            if (frames.len == 0) continue;
            if (stalled) {
                shared.mutex.lock();
                shared.stalled = false;
                shared.mutex.unlock();
                stalled = false;
            }
            if (output.mixer.push(output, side, downmix(frames, &samples))) idle.reset();
        }
    }
};

fn resolveTargetErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "audio target resolver (wpctl for defaults, pw-dump for pins) was not found in PATH",
        error.PinnedAudioTargetNotFound => "pinned audio node is missing",
        error.InvalidAudioTarget => "target is ambiguous, unsafe, or has the wrong device class",
        error.WpctlFailed => "wpctl inspect failed for the default audio node",
        error.DefaultAudioSinkNotFound => "wpctl did not report a default audio sink node.name",
        error.DefaultAudioSourceNotFound => "wpctl did not report a default audio source node.name",
        else => @errorName(err),
    };
}

fn pipeWireStartErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "pw-record was not found in PATH",
        error.AccessDenied => "pw-record could not access the requested PipeWire target",
        error.MissingChildStdout => "pw-record did not provide an audio stream",
        else => @errorName(err),
    };
}

test "audio backend error messages name missing commands" {
    try std.testing.expect(std.mem.indexOf(u8, resolveTargetErrorMessage(error.FileNotFound), "wpctl") != null);
    try std.testing.expectEqualStrings("pw-record was not found in PATH", pipeWireStartErrorMessage(error.FileNotFound));
    try std.testing.expectEqualStrings("CustomFailure", pipeWireStartErrorMessage(error.CustomFailure));
}

test "disabled audio never launches a supervisor" {
    var audio = AudioAnalyzer.init(std.testing.allocator, .{ .texture_requested = true });
    defer audio.deinit();
    audio.requestTexture(false);
    audio.requestTexture(true);
    audio.update();
    try std.testing.expect(audio.supervisor == null);
    try std.testing.expectEqual(Snapshot{}, audio.snapshot());
    try std.testing.expectEqualDeep(TextureSnapshot{}, audio.image);
}

test "texture demand clears FFT and both snapshots without restarting capture" {
    var owner = Supervisor{ .allocator = std.testing.allocator, .shared = .{ .texture_requested = true } };
    var audio = AudioAnalyzer{ .supervisor = &owner };
    const shared = &owner.shared;
    const mixer = &shared.mixer;
    var block = [_]f32{0.25} ** 768;
    try std.testing.expect(mixer.push(shared, 0, &block));
    audio.update();
    try std.testing.expect(audio.image.available);
    const generation = audio.image.generation;
    audio.requestTexture(true); // A trial still needs the confirmed texture.
    try std.testing.expectEqual(768, mixer.fft.frames);
    audio.requestTexture(false);
    const cleared = TextureSnapshot{ .generation = generation +% 1 };
    try std.testing.expectEqualDeep(texture.Analyzer{}, mixer.fft);
    try std.testing.expectEqualDeep(cleared, shared.image);
    try std.testing.expectEqualDeep(cleared, audio.image);
    try std.testing.expect(mixer.push(shared, 0, &block));
    try std.testing.expect(shared.snapshot.energy > 0 and mixer.fft.frames == 0);
    mixer.disconnect(shared, 0);
    audio.requestTexture(true);
    audio.update();
    try std.testing.expectEqualDeep(cleared, audio.image);
    try std.testing.expect(mixer.push(shared, 0, block[0..511]));
    audio.update();
    try std.testing.expectEqualDeep(cleared, audio.image);
    try std.testing.expect(mixer.push(shared, 0, block[511..512]));
    audio.update();
    try std.testing.expect(audio.image.available);
    try std.testing.expectEqual(512, audio.image.capture_frames);
    try std.testing.expectEqual(cleared.generation +% 1, audio.image.generation);
}

test "mixer preserves single inputs, pairs uneven reads, clips and clears on last loss" {
    for ([_]u1{ 0, 1 }) |first| {
        var shared: SharedState = .{ .texture_requested = true };
        const mixer = &shared.mixer;
        var solo = [_]f32{0.25} ** 512;
        try std.testing.expect(mixer.push(&shared, first, &solo));
        try std.testing.expectEqual(0.25, mixer.fft.ring[0]);
        try std.testing.expect(shared.snapshot.energy > 0 and shared.image.available);
        var a = [_]f32{ 0.75, -0.75, 0.125 };
        var b = [_]f32{ 0.75, -0.75, 0.25 };
        try std.testing.expect(mixer.push(&shared, ~first, &a));
        try std.testing.expect(mixer.push(&shared, first, b[0..1]));
        try std.testing.expect(mixer.push(&shared, first, b[1..]));
        try std.testing.expectEqualSlices(f32, &.{ 1, -1, 0.375 }, mixer.fft.ring[512..515]);
        try std.testing.expect(mixer.push(&shared, first, &solo));
        mixer.disconnect(&shared, ~first);
        try std.testing.expectEqual(1027, mixer.fft.frames);
        try std.testing.expect(shared.snapshot.energy > 0 and shared.image.available);
        mixer.disconnect(&shared, first);
        try std.testing.expectEqual(Snapshot{}, shared.snapshot);
        try std.testing.expectEqualDeep(TextureSnapshot{ .generation = 3 }, shared.image);
    }
}

test "alternating three-block bursts advance one timeline, dropping already published late frames" {
    var shared: SharedState = .{ .texture_requested = true };
    const mixer = &shared.mixer;
    mixer.joinTimeline(0);
    mixer.joinTimeline(1);
    for ([_]u1{ 0, 1, 0, 1 }, 1..) |leader, round| {
        for (0..3) |block| {
            var early = [_]f32{@as(f32, @floatFromInt(block + 1)) / 8} ** 1024;
            try std.testing.expect(mixer.push(&shared, leader, &early));
        }
        const end = round * 3072;
        try std.testing.expectEqual(end - 1024, mixer.fft.frames);
        try std.testing.expectEqual(0.25, mixer.fft.ring[0]);
        for (0..3) |block| {
            var delayed = [_]f32{if (block == 2) 0.5 else -0.5} ** 1024;
            try std.testing.expectEqual(block == 2, mixer.push(&shared, ~leader, &delayed));
            try std.testing.expectEqual(if (block == 2) end else end - 1024, mixer.fft.frames);
        }
        try std.testing.expectEqual(end, shared.image.capture_frames);
        for (mixer.fft.ring) |sample| try std.testing.expectEqual(0.875, sample);
    }
}

test "uneven reads straddle the late cutoff and recovered inputs rejoin at the output cursor" {
    var shared: SharedState = .{ .texture_requested = true };
    const mixer = &shared.mixer;
    mixer.joinTimeline(0);
    mixer.joinTimeline(1);
    var early = [_]f32{0.25} ** 1200;
    try std.testing.expect(mixer.push(&shared, 0, &early));
    try std.testing.expectEqual(176, mixer.out_pos);
    var delayed = [_]f32{-0.25} ** 200;
    try std.testing.expect(!mixer.push(&shared, 1, delayed[0..57]));
    try std.testing.expect(mixer.push(&shared, 1, delayed[57..]));
    try std.testing.expectEqual(200, mixer.out_pos);
    try std.testing.expectEqual(0.25, mixer.fft.ring[175]);
    try std.testing.expectEqual(0, mixer.fft.ring[176]);
    mixer.disconnect(&shared, 1);
    try std.testing.expect(mixer.push(&shared, 0, early[0..111]));
    try std.testing.expectEqual(1311, mixer.out_pos);
    // Spontaneous resume, then a full recorder replacement.
    for ([_]bool{ false, true }) |restart| {
        if (restart) mixer.joinTimeline(1);
        const before = mixer.out_pos;
        var resumed = [_]f32{0.5} ** 23;
        try std.testing.expect(mixer.push(&shared, 1, &resumed));
        var current = [_]f32{0.125} ** 23;
        try std.testing.expect(mixer.push(&shared, 0, current[0..7]));
        try std.testing.expect(mixer.push(&shared, 0, current[7..]));
        try std.testing.expectEqual(before + 23, mixer.fft.frames);
        try std.testing.expectEqual(0.625, mixer.fft.ring[before % 1024]);
        mixer.disconnect(&shared, 1);
        try std.testing.expect(mixer.push(&shared, 0, early[0..91]));
    }
}

test "a delayed peer cannot block the healthy stream or leave stale uniforms without a texture" {
    var shared: SharedState = .{};
    var block = [_]f32{0.25} ** 1024;
    try std.testing.expect(shared.mixer.push(&shared, 0, &block));
    const energy = shared.snapshot.energy;
    try std.testing.expect(shared.mixer.push(&shared, 1, &block));
    try std.testing.expect(shared.mixer.push(&shared, 1, &block));
    try std.testing.expect(shared.snapshot.energy > energy);
    shared.mixer.disconnect(&shared, 0);
    try std.testing.expect(shared.snapshot.energy > energy);
    shared.mixer.disconnect(&shared, 1);
    try std.testing.expectEqual(Snapshot{}, shared.snapshot);
    try std.testing.expectEqualDeep(TextureSnapshot{}, shared.image);
}

test "reader publishes each hop, clears on stall, resumes and clears on EOF" {
    const pipe = try std.posix.pipe();
    defer std.posix.close(pipe[0]);
    var owner = Supervisor{ .allocator = std.testing.allocator, .shared = .{ .texture_requested = true } };
    var audio = AudioAnalyzer{ .supervisor = &owner };
    var closed = false;
    defer if (!closed) std.posix.close(pipe[1]);
    const reader = try std.Thread.spawn(.{}, Supervisor.captureMain, .{ &owner.shared, std.fs.File{ .handle = pipe[0] } });
    defer {
        owner.shared.stop_reader.set();
        reader.join();
    }
    const pcm = [_]u8{ 0, 64 } ** 2048;
    for ([_]u64{ 2, 3, 5, 6 }) |generation| {
        if (generation == 2 or generation == 5) {
            try std.testing.expectEqual(pcm.len, try std.posix.write(pipe[1], &pcm));
        } else if (generation == 6) {
            std.posix.close(pipe[1]);
            closed = true;
        }
        var timer = try std.time.Timer.start();
        while ((audio.image.generation < generation or (audio.image.available and audio.latest.energy == 0)) and timer.read() < 2 * std.time.ns_per_s) {
            std.Thread.sleep(std.time.ns_per_ms);
            audio.update();
        }
        try std.testing.expectEqual(generation, audio.image.generation);
        if (generation == 2 or generation == 5) {
            try std.testing.expect(audio.image.available);
            try std.testing.expectEqual(1024, audio.image.capture_frames);
            try std.testing.expectEqual(191, audio.image.pixels[512]);
            try std.testing.expect(audio.latest.energy > 0);
        } else {
            try std.testing.expectEqualDeep(TextureSnapshot{ .generation = generation }, audio.image);
            try std.testing.expectEqual(Snapshot{}, audio.latest);
        }
    }
}

test "blocked discovery never stalls a frame and deinit kills and reaps the tool" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const marker = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/pid", .{tmp.sub_path});
    defer std.testing.allocator.free(marker);
    const owner = try std.testing.allocator.create(Supervisor);
    owner.* = .{
        .allocator = std.testing.allocator,
        .inspect_override = &.{ "sh", "-c", "trap '' TERM; echo $$ > \"$1\"; exec sleep 5", "inspect", marker },
    };
    owner.thread = std.Thread.spawn(.{}, Supervisor.run, .{owner}) catch |err| {
        std.testing.allocator.destroy(owner);
        return err;
    };
    var audio = AudioAnalyzer{ .supervisor = owner };
    defer audio.deinit();
    var timer = try std.time.Timer.start();
    var buf: [32]u8 = undefined;
    const pid = while (timer.read() < std.time.ns_per_s) {
        std.Thread.sleep(std.time.ns_per_ms);
        const text = tmp.dir.readFile("pid", &buf) catch continue;
        if (std.mem.endsWith(u8, text, "\n")) break try std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, text, "\n"), 10);
    } else return error.DiscoveryNotStarted;

    timer.reset();
    audio.update();
    const snapshot = audio.snapshot();
    try std.testing.expect(timer.read() < 10 * std.time.ns_per_ms);
    try std.testing.expectEqual(Snapshot{}, snapshot);
    try std.posix.kill(pid, 0);
    timer.reset();
    audio.deinit();
    try std.testing.expect(timer.read() < 500 * std.time.ns_per_ms);
    try std.testing.expectError(error.ProcessNotFound, std.posix.kill(pid, 0));
}

test "default and pinned playback never substitute a source or a reassigned serial" {
    var owner = Supervisor{ .allocator = std.testing.allocator };
    defer if (owner.serial_pin_name) |name| owner.allocator.free(name);
    const sink =
        \\[{"type":"PipeWire:Interface:Node","info":{"props":{"node.name":"speakers","media.class":"Audio/Sink","object.serial":42}}}]
    ;
    const replacement =
        \\[{"type":"PipeWire:Interface:Node","info":{"props":{"node.name":"other","media.class":"Audio/Sink","object.serial":42}}}]
    ;
    const mic =
        \\[{"type":"PipeWire:Interface:Node","info":{"props":{"node.name":"mic","media.class":"Audio/Source","object.serial":43}}}]
    ;
    try std.testing.expectError(error.InvalidAudioTarget, owner.parseDefaultTarget("* node.name = \"mic\"\n* media.class = \"Audio/Source\""));
    try std.testing.expectError(error.InvalidAudioTarget, owner.parsePinnedTarget("mic", mic));
    try std.testing.expectError(error.PinnedAudioTargetNotFound, owner.parsePinnedTarget("absent", sink));
    const name = try owner.parsePinnedTarget("42", sink);
    defer owner.allocator.free(name);
    try std.testing.expectEqualStrings("speakers", name);
    try std.testing.expectError(error.InvalidAudioTarget, owner.parsePinnedTarget("42", replacement));
}
