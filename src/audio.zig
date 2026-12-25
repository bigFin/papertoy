const std = @import("std");
const texture = @import("audio_texture.zig");
const pipewire_app = @import("pipewire_app.zig");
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
    bar_accent: f32 = 0,

    pub fn meter(self: Snapshot) [8]u8 {
        var bytes: [8]u8 = undefined;
        for (&bytes, [_]f32{ self.level, self.bass, self.mid, self.treble, self.beat, self.impact, self.energy, self.active }) |*byte, value| {
            byte.* = @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
        }
        return bytes;
    }
};

/// Preview-only clock. No recorder, device discovery, or capture threads.
pub const TestBeat = struct {
    const minute = 60 * std.time.ns_per_s;
    const bpm = 124;

    fn ageNs(ns: u64) u64 {
        return (ns % minute * bpm % minute) / bpm;
    }

    pub fn sample(ns: u64) Snapshot {
        const age: f32 = @as(f32, @floatFromInt(ageNs(ns))) / std.time.ns_per_s;
        const beat = @exp(-age * 32);
        const impact = @exp(-age * 19);
        const bass = 0.1 + 0.9 * @exp(-age * 9);
        const phase = age * (@as(f32, bpm) / 60);
        const mid = 0.28 + 0.18 * @sin(2 * std.math.pi * phase);
        const hat = 0.12 + 0.68 * @exp(-10 * @mod(phase * 2, 1));
        return .{
            .level = bass * 0.6 + mid * 0.3 + hat * 0.1,
            .bass = bass,
            .mid = mid,
            .treble = hat,
            .beat = beat,
            .impact = impact,
            .energy = 0.22 + bass * 0.52 + mid * 0.25,
            .brightness = hat * 0.75 + mid * 0.25,
            .drive = bass * 0.55 + mid * 0.45,
            .active = 1,
        };
    }

    pub fn frame(ns: u64, interval_ns: u64) Snapshot {
        var result = sample(ns);
        // The three decays peak exactly on each downbeat. Hold a missed
        // onset for one frame, never replay a backlog after a blocked pipe.
        if (ageNs(ns) < @min(interval_ns, 200 * std.time.ns_per_ms)) {
            result.beat = 1;
            result.impact = 1;
            result.bass = 1;
        }
        return result;
    }

    pub fn updateTexture(image: *TextureSnapshot, ns: u64, s: Snapshot) void {
        const frames: u64 = @intCast(@as(u128, ns) * 48000 / std.time.ns_per_s);
        // Synthesize only the FFT window, even after long stalls. Integer
        // frequencies make wrapping the sample clock at one second seamless.
        var window: texture.Analyzer = .{};
        for (0..1024) |i| {
            const t: usize = @intCast((frames % 48000 + 48000 - 1024 + i) % 48000);
            _ = window.push(0.63 * s.bass * tone(65, t) + 0.35 * s.mid * tone(440, t) + 0.12 * s.treble * tone(6094, t));
        }
        const generation = image.generation +% 1;
        image.* = window.analyze();
        image.capture_frames = frames;
        image.generation = generation;
    }
};

test "deterministic 124 BPM preview holds a missed kick for one software frame" {
    const ms = std.time.ns_per_ms;
    const first = TestBeat.sample(0);
    try std.testing.expectEqualDeep(first, TestBeat.sample(60 * std.time.ns_per_s));
    try std.testing.expectEqualDeep(first, TestBeat.sample(15 * std.time.ns_per_s)); // 31 beats
    try std.testing.expect(TestBeat.sample(483 * ms).beat < 0.001);
    try std.testing.expect(TestBeat.sample(484 * ms).beat > 0.99);
    try std.testing.expect(TestBeat.sample(600 * ms).beat < 0.05);
    const held = TestBeat.frame(600 * ms, 200 * ms);
    try std.testing.expect(held.beat == 1 and held.impact == 1 and held.bass == 1);
    try std.testing.expect(TestBeat.frame(800 * ms, 800 * ms).beat < 0.01);
    try std.testing.expectEqualDeep(held, TestBeat.frame(600 * ms, 200 * ms));
    try std.testing.expectEqual([_]u8{ 0, 26, 51, 77, 102, 128, 153, 255 }, (Snapshot{
        .level = -1,
        .bass = 0.1,
        .mid = 0.2,
        .treble = 0.3,
        .beat = 0.4,
        .impact = 0.5,
        .energy = 0.6,
        .active = 2,
    }).meter());
}

test "test beat produces an advancing 512-bin FFT and 512-sample waveform" {
    var image: TextureSnapshot = .{};
    TestBeat.updateTexture(&image, 0, TestBeat.sample(0));
    try std.testing.expect(image.available and image.generation == 1);
    try std.testing.expect(image.pixels[1] > 200 and image.pixels[130] > 200);
    try std.testing.expect(std.mem.min(u8, image.pixels[512..]) < 100);
    try std.testing.expect(std.mem.max(u8, image.pixels[512..]) > 155);
    const prior = image.pixels;
    const ns = 200 * std.time.ns_per_ms;
    TestBeat.updateTexture(&image, ns, TestBeat.sample(ns));
    try std.testing.expect(image.capture_frames == 9600 and image.generation == 2);
    try std.testing.expect(!std.mem.eql(u8, &prior, &image.pixels));
}

/// Render-facing vec4 groups derived from an audio snapshot.
/// Keep this mapping centralized so base shaders and postprocess passes agree.
pub const UniformPayload = struct {
    bands: [4]f32,
    state: [4]f32,
    visualizer: [4]f32,

    pub fn fromSnapshot(snapshot: Snapshot) UniformPayload {
        return .{
            .bands = .{ snapshot.level, snapshot.bass, snapshot.mid, snapshot.treble },
            .state = .{ snapshot.beat, snapshot.active, snapshot.bar_accent, 0 },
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
    track_snapshot_time: bool = false,
    target: ?[]const u8 = null,
    app: ?[]const u8 = null,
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
const capture_stall_ns = 500 * std.time.ns_per_ms;
const failure_retry_interval_ns = 10 * std.time.ns_per_s;

const SharedState = struct {
    mixer: Mixer = .{},
    mix_into: ?*SharedState = null,
    mutex: std.Thread.Mutex = .{},
    texture_requested: bool = false,
    image: TextureSnapshot = .{},
    snapshot: Snapshot = .{},
    track_snapshot_time: bool = false,
    snapshot_at: ?std.time.Instant = null,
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
        // An ignored SIGCHLD survives exec and makes Linux reap children
        // automatically. This process owns its legacy audio helper children.
        std.posix.sigaction(std.posix.SIG.CHLD, &.{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 }, null);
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
    const audible_rms = 0.0005; // Below roughly -66 dBFS, never turn up noise.

    sample_rate: u32 = 48000,
    fft: texture.Analyzer = .{},
    previous: texture.Spectrum = @splat(0),
    hop_power: f32 = 0,
    reference_rms: f32 = 0,
    flux_floor: f32 = 0,
    current: Snapshot = .{},

    // Specialize for null or *texture.Analyzer outside the sample loop.
    fn update(self: *AnalyzerState, shared: *SharedState, samples: []const f32, fft: anytype) void {
        if (samples.len == 0) return;
        var analyzed = false;
        for (samples) |mono| {
            self.hop_power += mono * mono;
            const at_hop = self.fft.push(mono);
            const rms = if (at_hop) @sqrt(self.hop_power / texture.hop_size) else 0;
            const audible = rms > audible_rms;
            const amplitudes = if (audible) self.fft.spectrum() else null;
            if (at_hop) {
                analyzed = true;
                self.hop_power = 0;
                if (amplitudes) |*bins| self.analyze(rms, bins) else self.silence();
            }
            if (@TypeOf(fft) != @TypeOf(null) and fft.push(mono)) {
                // After a full capture window, aligned hops see identical samples.
                const image = if (amplitudes != null and (fft.frames == self.fft.frames or fft.frames >= 1024))
                    fft.snapshot(&amplitudes.?)
                else
                    fft.analyze();
                shared.publishImage(&image);
            }
        }
        shared.mutex.lock();
        defer shared.mutex.unlock();
        shared.snapshot = self.current;
        if (analyzed and shared.track_snapshot_time) shared.snapshot_at = std.time.Instant.now() catch null;
    }

    fn silence(self: *AnalyzerState) void {
        self.current = .{};
        self.previous = @splat(0);
        self.flux_floor = 0;
        // Retain gain through rests; opening the gate must not pump the gain.
    }

    fn analyze(self: *AnalyzerState, rms: f32, bins: *const texture.Spectrum) void {
        // A 512-frame hop is 10.7 ms at 48 kHz. Gain rides the mix, not each kick.
        if (self.reference_rms == 0) self.reference_rms = rms;
        const reference = @max(self.reference_rms, 0.035);
        const gain = 0.48 / reference;
        self.reference_rms = smooth(self.reference_rms, rms, 0.035, 0.008);

        // Preserve the live crossover frequencies when analyzing native-rate WAVs.
        const low_peak = self.binAt48k(4);
        const low_end = self.binAt48k(9);
        const bass_end = self.binAt48k(5);
        const mid_end = self.binAt48k(64);
        const treble_end = self.binAt48k(341);
        var low_flux: f32 = 0;
        var full_flux: f32 = 0;
        for (bins[1..], self.previous[1..], 1..) |amplitude, *previous, bin| {
            const rise = @max(0, amplitude - previous.*);
            previous.* = amplitude;
            full_flux += rise * rise;
            if (bin <= low_end) low_flux += rise * rise * (if (bin <= low_peak) @as(f32, 1) else 0.35);
        }
        const flux = (1.8 * @sqrt(low_flux) + 0.55 * @sqrt(full_flux)) / reference;
        const onset = @max(0, flux - (0.09 + 2 * self.flux_floor));
        self.flux_floor = smooth(self.flux_floor, @min(flux, 0.25), 0.07, 0.04);

        const s = &self.current;
        s.active = 1;
        s.level = smooth(s.level, compress(rms * gain), 0.55, 0.12);
        // 46.875 Hz/bin. Adjacent bands share their crossover bins (5 and 64).
        s.bass = smooth(s.bass, band(bins[1..@min(512, bass_end + 1)], gain), 0.55, 0.18);
        s.mid = smooth(s.mid, band(bins[@min(512, bass_end)..@min(512, mid_end + 1)], gain), 0.55, 0.18);
        s.treble = smooth(s.treble, band(bins[@min(512, mid_end)..@min(512, treble_end + 1)], gain), 0.55, 0.18);
        s.beat = @max(s.beat * 0.78, compress(onset * 1.3));

        s.impact = smooth(s.impact, @min(1, s.bass * 0.33 + s.beat * 0.9), 0.8, 0.24);
        s.energy = smooth(s.energy, s.level * 0.65 + (s.bass + s.mid + s.treble) * (0.35 / 3.0), 0.23, 0.07);
        s.drive = smooth(s.drive, s.level * 0.35 + s.bass * 0.35 + s.mid * 0.30, 0.10, 0.03);
        s.brightness = smooth(s.brightness, s.treble * 0.75 + s.mid * 0.25, 0.22, 0.09);
    }

    fn binAt48k(self: *const AnalyzerState, bin: usize) usize {
        return std.math.clamp((bin * 48000 + self.sample_rate / 2) / self.sample_rate, 1, 512);
    }

    fn band(bins: []const f32, gain: f32) f32 {
        var power: f32 = 0;
        for (bins) |amplitude| power += amplitude * amplitude;
        // Compensate the one-sided Hann spectrum's power for an RMS estimate.
        return compress(@sqrt(power / 3) * gain);
    }

    fn compress(value: f32) f32 {
        return value / (0.65 + value);
    }

    fn sampleToFloat(lo: u8, hi: u8) f32 {
        const sample = @as(i16, @bitCast(@as(u16, lo) | (@as(u16, hi) << 8)));
        return @as(f32, @floatFromInt(sample)) / 32768.0;
    }

    fn smooth(current: f32, target: f32, attack: f32, release: f32) f32 {
        const factor = if (target > current) attack else release;
        return current + ((target - current) * factor);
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
        shared.snapshot_at = null;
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
    var snapshot: Snapshot = .{};
    for (0..8) |block| {
        for (0..(samples.len / 4)) |frame| {
            // A Nyquist-only alternating signal is outside all musical bands.
            const i = block * (samples.len / 4) + frame;
            const sample: i16 = @intFromFloat(14000 * tone(60, i) + 11000 * tone(1000, i));
            writeStereoSample(&samples, frame, sample, sample);
        }
        snapshot = snapshotFromAnalyzer(&analyzer, &samples);
    }

    try std.testing.expectEqual(@as(f32, 1), snapshot.active);
    try std.testing.expect(snapshot.level > 0.1);
    try std.testing.expect(snapshot.mid > 0.1 or snapshot.treble > 0.1);
    try std.testing.expect(snapshot.impact > 0.1);
    try std.testing.expect(snapshot.energy > 0.1);
}

fn tone(hz: f32, frame: usize) f32 {
    return @sin((2 * std.math.pi * hz / 48000) * @as(f32, @floatFromInt(frame)));
}

fn steadyTone(hz: f32, amplitude: f32, state: *AnalyzerState, shared: *SharedState) Snapshot {
    var block: [texture.hop_size]f32 = undefined;
    for (0..96) |hop| {
        for (&block, 0..) |*sample, i| sample.* = amplitude * tone(hz, hop * block.len + i);
        state.update(shared, &block, null);
    }
    return shared.snapshot;
}

test "musical FFT separates bass, mid and treble" {
    for ([_]f32{ 60, 1000, 8000 }, 0..) |hz, expected| {
        var state: AnalyzerState = .{};
        var shared: SharedState = .{};
        const s = steadyTone(hz, 0.25, &state, &shared);
        const bands = [_]f32{ s.bass, s.mid, s.treble };
        try std.testing.expect(bands[expected] > 0.3);
        for (bands, 0..) |band, i| if (i != expected) try std.testing.expect(band < bands[expected] / 5);
    }
}

test "3 kHz crossover drives mid, treble and brightness without a dead zone" {
    var state: AnalyzerState = .{};
    var shared: SharedState = .{};
    const s = steadyTone(3000, 0.25, &state, &shared);
    try std.testing.expect(s.mid > 0.3 and s.treble > 0.3 and s.brightness > 0.3);
    try std.testing.expectApproxEqAbs(s.mid, s.treble, 0.01);
    try std.testing.expect(s.bass < 0.02);
}

test "spectral flux picks a kick out of a sustained quiet or loud pad" {
    for ([_]f32{ 0.14, 0.65 }) |pad| {
        var state: AnalyzerState = .{};
        var shared: SharedState = .{};
        const steady = steadyTone(1000, pad, &state, &shared);
        try std.testing.expect(steady.beat < 0.05 and steady.impact < 0.06);
        var peak: Snapshot = .{};
        var block: [texture.hop_size]f32 = undefined;
        for (0..45) |hop| {
            for (&block, 0..) |*sample, i| {
                const frame = hop * block.len + i;
                const kick = 0.32 * tone(60, frame) * @exp(-@as(f32, @floatFromInt(frame)) / 700);
                sample.* = pad * tone(1000, 96 * block.len + frame) + kick;
            }
            state.update(&shared, &block, null);
            peak.beat = @max(peak.beat, shared.snapshot.beat);
            peak.impact = @max(peak.impact, shared.snapshot.impact);
        }
        try std.testing.expect(peak.beat > 0.45 and peak.impact > 0.35);
        try std.testing.expect(shared.snapshot.beat < 0.08 and shared.snapshot.impact < 0.08);
    }
}

test "AGC lifts quiet music, leaves headroom and gates silence exactly" {
    var state: AnalyzerState = .{};
    var shared: SharedState = .{};
    const quiet = steadyTone(1000, 0.0630957, &state, &shared); // -24 dBFS peak
    try std.testing.expect(quiet.energy > 0.25 and quiet.level > 0.35);
    state = .{};
    const loud = steadyTone(1000, 0.707946, &state, &shared); // -3 dBFS peak
    try std.testing.expectApproxEqAbs(quiet.energy, loud.energy, 0.04);
    var block: [texture.hop_size]f32 = undefined;
    for (&block, 0..) |*sample, i| sample.* = 0.95 * tone(1000, 96 * block.len + i);
    state.update(&shared, &block, null);
    try std.testing.expect(shared.snapshot.level > loud.level + 0.02 and shared.snapshot.level < 0.9);
    state.update(&shared, &(@as([texture.hop_size]f32, @splat(0))), null);
    try std.testing.expectEqualDeep(Snapshot{}, shared.snapshot);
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
    /// The same PCM/FFT state as live capture, driven synchronously without
    /// opening a capture device or starting any threads or child processes.
    pub const Offline = struct {
        analyzer: AnalyzerState,
        pending: usize = 0,
        peak: Snapshot = .{},

        pub fn init(sample_rate: u32) Offline {
            return .{ .analyzer = .{ .sample_rate = sample_rate } };
        }

        pub fn push(self: *Offline, samples: []const f32) void {
            for (samples) |mono| {
                _ = self.analyzer.fft.push(mono);
                self.analyzer.hop_power += mono * mono;
                self.pending += 1;
                if (self.pending == texture.hop_size) self.flushHop();
            }
        }

        /// Consume only samples not yet analyzed, keeping the rolling FFT
        /// history for the next hop. Called at PCM EOF and video boundaries.
        pub fn flushHop(self: *Offline) void {
            if (self.pending == 0) return;
            const rms = @sqrt(self.analyzer.hop_power / @as(f32, @floatFromInt(self.pending)));
            self.pending = 0;
            self.analyzer.hop_power = 0;
            if (rms > AnalyzerState.audible_rms) {
                // Place the newest PCM away from the Hann taper, where very
                // short arrivals could have level but no spectral onset. Pad
                // only the analysis copy; the real ring/texture clock never
                // sees these samples. Use the same offset for full hops.
                var window = self.analyzer.fft;
                for (0..texture.hop_size / 2) |_| _ = window.push(0);
                self.analyzer.analyze(rms, &window.spectrum());
            } else self.analyzer.silence();

            inline for (@typeInfo(Snapshot).@"struct".fields) |field| {
                @field(self.peak, field.name) = @max(@field(self.peak, field.name), @field(self.analyzer.current, field.name));
            }
        }

        pub fn finishFrame(self: *Offline) Snapshot {
            self.flushHop();
            const result = self.peak;
            self.peak = .{};
            return result;
        }

        pub fn audioTexture(self: *const Offline) TextureSnapshot {
            var image = self.analyzer.fft.analyze();
            image.generation = image.capture_frames;
            image.sample_rate = self.analyzer.sample_rate;
            return image;
        }
    };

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
        if (config.app) |name| {
            if (config.capture_mode != .sink or config.target != null or !pipewire_app.validName(name)) return self;
            if (pipewire_app.Capture.routingOverride()) |key| {
                audioLog("warning: " ++ pipewire_app.Capture.routing_warning, .{key});
                return self;
            }
        }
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
            .requested_app = config.app,
            .shared = .{
                .texture_requested = config.texture_requested,
                .mix_into = mix_into,
                .track_snapshot_time = config.track_snapshot_time and config.capture_mode == .sink,
            },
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

    /// Read the same analyzer snapshot as rendering, without waiting for a
    /// render-cache update or ever enabling, restarting or changing capture.
    pub fn desktopMeterSnapshot(self: *const AudioAnalyzer) ?Snapshot {
        if (self.capture_mode != .sink) return null;
        const owner = self.supervisor orelse return null;
        const shared = &owner.shared;
        if (!shared.mutex.tryLock()) return null;
        defer shared.mutex.unlock();
        const at = shared.snapshot_at orelse return null;
        const now = std.time.Instant.now() catch return null;
        if (now.since(at) >= capture_stall_ns) return null;
        return shared.snapshot;
    }

    pub fn activeTarget(self: *const AudioAnalyzer) ?[]const u8 {
        return self.active_target;
    }

    pub fn captureModeLabel(self: *const AudioAnalyzer) []const u8 {
        if (self.supervisor) |owner| {
            if (owner.requested_app != null) return owner.captureLabel();
        }
        return modeLabel(self.capture_mode);
    }
};

test "offline FFT holds 400-sample hits through all hops at 30, 60, 120 and 240 fps" {
    const hit_len = 400;
    for ([_]usize{ 30, 60, 120, 240 }) |fps| {
        var analyzer = AudioAnalyzer.Offline.init(48000);
        const per_frame = 48000 / fps;
        const hit_frames = (hit_len + per_frame - 1) / per_frame;
        var buffer: [1600]f32 = undefined;
        for (0..hit_frames + 1) |frame| {
            const pcm = buffer[0..per_frame];
            for (pcm, 0..) |*sample, offset| {
                const i = frame * per_frame + offset;
                sample.* = if (i < hit_len) 0.9 * tone(90, i) else 0;
            }
            // Splitting PCM reads differently must not change hop boundaries.
            analyzer.push(pcm[0..123]);
            analyzer.push(pcm[123..]);
            const snapshot = analyzer.finishFrame();
            try std.testing.expectEqual((frame + 1) * per_frame, analyzer.audioTexture().capture_frames);
            if (frame < hit_frames) {
                try std.testing.expect(snapshot.active > 0 and snapshot.level > 0 and snapshot.beat > 0);
            } else try std.testing.expectEqualDeep(Snapshot{}, snapshot);
            try std.testing.expectEqualDeep(Snapshot{}, analyzer.finishFrame());
        }
    }
}

test "offline FFT consumes a partial EOF hop once without advancing the texture clock" {
    var analyzer = AudioAnalyzer.Offline.init(48000);
    var pcm: [137]f32 = undefined;
    for (&pcm, 0..) |*sample, i| sample.* = 0.8 * tone(440, i);
    analyzer.push(&pcm);
    analyzer.flushHop();
    const before_padding = analyzer.audioTexture();
    try std.testing.expectEqual(pcm.len, before_padding.capture_frames);
    analyzer.flushHop();
    try std.testing.expectEqualDeep(before_padding, analyzer.audioTexture());
    analyzer.push(&(@as([800]f32, @splat(0))));
    const snapshot = analyzer.finishFrame();
    try std.testing.expect(snapshot.active > 0 and snapshot.level > 0 and snapshot.beat > 0);
    try std.testing.expectEqual(pcm.len + 800, analyzer.audioTexture().capture_frames);
    try std.testing.expectEqualDeep(Snapshot{}, analyzer.finishFrame());
}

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
    requested_app: ?[]const u8 = null,
    capture_mode: CaptureMode = .sink,
    active_target: ?[]u8 = null,
    serial_pin_name: ?[]u8 = null,
    backend: ?CaptureBackend = null,
    shared: SharedState = .{},
    stop: std.Thread.ResetEvent = .{},
    thread: std.Thread = undefined,
    inspect_override: ?[]const []const u8 = null,

    fn run(self: *Supervisor) void {
        if (self.requested_app) |app| {
            if (pipewire_app.Capture.run(app, self, appStop, appTarget, appPcm)) |blocked| {
                if (blocked) |key| audioLog("warning: " ++ pipewire_app.Capture.routing_warning, .{key});
            } else |err| {
                audioLog("warning: per-app capture unavailable: {s}", .{@errorName(err)});
            }
            return;
        }
        defer if (self.serial_pin_name) |name| self.allocator.free(name);
        defer self.clearBackend();
        while (!self.stop.isSet()) {
            const delay = self.refresh();
            self.stop.timedWait(delay) catch continue;
        }
    }

    fn appStop(user: *anyopaque) bool {
        const self: *Supervisor = @ptrCast(@alignCast(user));
        return self.stop.isSet();
    }

    fn appTarget(user: *anyopaque, serial: ?u64) void {
        const self: *Supervisor = @ptrCast(@alignCast(user));
        self.shared.mixer.disconnect(&self.shared, 0);
        self.publishTarget(if (serial) |value| std.fmt.allocPrint(self.allocator, "{d}", .{value}) catch null else null);
    }

    fn appPcm(user: *anyopaque, bytes: []const u8) void {
        const self: *Supervisor = @ptrCast(@alignCast(user));
        if (bytes.len == 0) {
            self.shared.mixer.disconnect(&self.shared, 0);
            return;
        }
        var samples: [1024]f32 = undefined;
        var offset: usize = 0;
        while (offset < bytes.len) {
            const end = @min(offset + 4096, bytes.len);
            _ = self.shared.mixer.push(&self.shared, 0, downmix(bytes[offset..end], &samples));
            offset = end;
        }
    }

    fn refresh(self: *Supervisor) u64 {
        const target = (if (self.requested_target) |manual_target|
            self.resolvePinnedTarget(manual_target)
        else
            self.resolveDefaultTarget()) catch |err| {
            self.clearBackend();
            if (self.stop.isSet()) return 0;
            audioLog("warning: failed to resolve {s} audio target ({s}): {s}; retrying", .{ self.requested_target orelse "default", self.captureLabel(), resolveTargetErrorMessage(err) });
            return failure_retry_interval_ns;
        };
        const target_changed = self.active_target == null or !std.mem.eql(u8, self.active_target.?, target);
        if (!target_changed and !self.backendTerminated()) {
            self.allocator.free(target);
            return target_refresh_interval_ns;
        }

        self.clearBackend();

        audioLog("info: audio-reactive target: {s} ({s}, {s})", .{ target, self.captureLabel(), if (self.requested_target != null) "manual" else "auto" });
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

    fn captureLabel(self: *const Supervisor) []const u8 {
        return if (self.requested_app != null) "app-playback" else modeLabel(self.capture_mode);
    }

    fn startPipeWire(self: *Supervisor, target: []const u8) !void {
        const prefix = [_][]const u8{ "pw-record", "--target", target, "-P" };
        const format = [_][]const u8{ "--raw", "--rate", "48000", "--channels", "2", "--format", "s16", "-" };
        var child = try Tool.start(self, &(prefix ++ .{
            "node.dont-fallback=true node.dont-move=true node.dont-reconnect=true",
            "-P",
            switch (self.capture_mode) {
                .sink => "stream.capture.sink=true",
                .source => "stream.capture.sink=false",
                .both => unreachable,
            },
        } ++ format), true);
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
            if (!stalled and idle.read() >= capture_stall_ns) {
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
    var owner = Supervisor{ .allocator = std.testing.allocator, .shared = .{ .texture_requested = true, .track_snapshot_time = true } };
    var audio = AudioAnalyzer{ .supervisor = &owner };
    try std.testing.expect(audio.desktopMeterSnapshot() == null);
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
            var live = audio.desktopMeterSnapshot();
            while (live == null and timer.read() < capture_stall_ns) {
                std.Thread.sleep(std.time.ns_per_ms);
                live = audio.desktopMeterSnapshot();
            }
            try std.testing.expect(live != null and live.?.active == 1);
            audio.capture_mode = .source;
            try std.testing.expect(audio.desktopMeterSnapshot() == null);
            audio.capture_mode = .both;
            try std.testing.expect(audio.desktopMeterSnapshot() == null);
            audio.capture_mode = .sink;
        } else {
            try std.testing.expectEqualDeep(TextureSnapshot{ .generation = generation }, audio.image);
            try std.testing.expectEqual(Snapshot{}, audio.latest);
            try std.testing.expect(audio.desktopMeterSnapshot() == null);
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
