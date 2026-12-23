// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");

pub const TextureSnapshot = struct {
    pixels: [1024]u8 = @splat(0),
    generation: u64 = 0,
    capture_frames: u64 = 0,
    sample_rate: u32 = 48000,
    available: bool = false,

    pub fn clear(self: *TextureSnapshot) void {
        self.* = .{ .generation = self.generation +% 1 };
    }
};

const Complex = std.math.Complex(f32);
pub const Spectrum = [512]f32;
pub const hop_size = 512;
const tables = blk: {
    @setEvalBranchQuota(50000);
    var window: [1024]f32 = undefined;
    var roots: [512]Complex = undefined;
    var reverse: [1024]usize = undefined;
    for (0..1024) |i| {
        const phase = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / 1024.0;
        window[i] = @floatCast(0.5 - 0.5 * @cos(phase));
        if (i < 512) roots[i] = Complex.init(@floatCast(@cos(phase)), @floatCast(-@sin(phase)));
        reverse[i] = @bitReverse(@as(u10, i));
    }
    break :blk .{ .window = window, .roots = roots, .reverse = reverse };
};

fn byte(value: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
}

/// Owned by the PCM reader. Only the completed snapshot crosses threads.
pub const Analyzer = struct {
    ring: [1024]f32 = @splat(0),
    frames: u64 = 0,

    pub fn expire(self: *Analyzer, idle_ns: u64) bool {
        if (self.frames == 0 or idle_ns < 500 * std.time.ns_per_ms) return false;
        self.* = .{};
        return true;
    }

    pub fn push(self: *Analyzer, mono: f32) bool {
        self.ring[self.frames % 1024] = mono;
        self.frames += 1;
        return self.frames % hop_size == 0;
    }

    /// Linear one-sided amplitudes, before the texture's decibel mapping.
    pub fn spectrum(self: *const Analyzer) Spectrum {
        var bins: [1024]Complex = undefined;
        const oldest: usize = @intCast(self.frames % 1024);
        // Even/odd means are DC +/- Nyquist. Remove both before the Hann
        // window can spread them into bins 1 and 511. Report DC separately;
        // Nyquist (bin 512) is outside the texture. Keep PCM untouched.
        var sums: [2]f64 = .{ 0, 0 };
        for (self.ring, 0..) |sample, i| sums[i % 2] += sample;
        const offsets = [2]f32{ @floatCast(sums[0] / 512), @floatCast(sums[1] / 512) };
        for (0..1024) |i| {
            const index = (oldest + i) % 1024;
            const sample = self.ring[index];
            bins[tables.reverse[i]] = Complex.init((sample - offsets[index % 2]) * tables.window[i], 0);
        }
        var half: usize = 1;
        while (half <= 512) : (half *= 2) {
            var base: usize = 0;
            while (base < 1024) : (base += 2 * half) {
                for (0..half) |j| {
                    const even = bins[base + j];
                    const odd = bins[base + j + half].mul(tables.roots[j * (512 / half)]);
                    bins[base + j] = even.add(odd);
                    bins[base + j + half] = even.sub(odd);
                }
            }
        }
        // Periodic Hann sum = 512. Double non-DC bins for one-sided amplitude.
        var amplitudes: Spectrum = undefined;
        amplitudes[0] = @abs((offsets[0] + offsets[1]) * 0.5);
        for (bins[1..512], amplitudes[1..]) |bin, *amplitude| {
            amplitude.* = @sqrt(bin.re * bin.re + bin.im * bin.im) / 256;
        }
        return amplitudes;
    }

    pub fn snapshot(self: *const Analyzer, amplitudes: *const Spectrum) TextureSnapshot {
        var result = TextureSnapshot{ .capture_frames = self.frames, .available = true };
        const oldest: usize = @intCast(self.frames % 1024);
        for (amplitudes, result.pixels[0..512]) |amplitude, *pixel| {
            pixel.* = byte((20 * @log10(@max(amplitude, 1e-5)) + 100) / 70);
        }
        for (result.pixels[512..], 512..) |*pixel, i| {
            pixel.* = byte(self.ring[(oldest + i) % 1024] * 0.5 + 0.5);
        }
        return result;
    }

    pub fn analyze(self: *const Analyzer) TextureSnapshot {
        return self.snapshot(&self.spectrum());
    }
};

test "PCM row follows the latest 512 samples across a ring wrap" {
    var a: Analyzer = .{};
    for (0..768) |_| _ = a.push(-1);
    // Each byte appears twice. The row straddles indices 768..1023 and 0..255.
    for (0..512) |i| _ = a.push(@as(f32, @floatFromInt(i / 2)) / 127.5 - 1);
    const s = a.analyze();
    for (s.pixels[512..], 0..) |value, i| try std.testing.expectEqual(i / 2, value);
}

test "DC at -40 dB is not doubled and leaves AC bins silent" {
    var a: Analyzer = .{};
    for (0..1024) |_| _ = a.push(0.01);
    const s = a.analyze();
    try std.testing.expectEqual(219, s.pixels[0]);
    for (s.pixels[1..512]) |value| try std.testing.expectEqual(0, value);
}

test "Nyquist is absent from the spectrum but present in PCM" {
    var a: Analyzer = .{};
    for (0..1024) |i| _ = a.push(if (i % 2 == 0) 0.5 else -0.5);
    const s = a.analyze();
    for (s.pixels[0..512]) |value| try std.testing.expectEqual(0, value);
    try std.testing.expectEqual(191, s.pixels[512]);
    try std.testing.expectEqual(64, s.pixels[513]);
}

test "bin 32 (1500 Hz at 48 kHz) and chronological PCM after wrap" {
    var a: Analyzer = .{};
    for (0..1536) |i| {
        // -40 dB keeps the main lobe and its neighbours below saturation.
        const phase = 2 * std.math.pi * @as(f32, @floatFromInt(i % 32)) / 32;
        try std.testing.expectEqual(i % 512 == 511, a.push(0.01 * @sin(phase)));
    }
    const s = a.analyze();
    try std.testing.expectEqual(1536, s.capture_frames);
    try std.testing.expectEqual(219, s.pixels[32]);
    for (s.pixels[0..512], 0..) |v, i| if (i != 32) try std.testing.expect(v < s.pixels[32]);
    try std.testing.expectEqual(128, s.pixels[512]);
    try std.testing.expectEqual(129, s.pixels[520]);
    try std.testing.expectEqual(126, s.pixels[536]);
}

test "live silence, stall, recovery and disconnect" {
    var a: Analyzer = .{};
    for (0..512) |_| _ = a.push(0);
    var s = a.analyze();
    try std.testing.expect(s.available);
    for (s.pixels[0..512]) |v| try std.testing.expectEqual(0, v);
    for (s.pixels[512..]) |v| try std.testing.expectEqual(128, v);
    try std.testing.expect(!a.expire(499 * std.time.ns_per_ms));
    try std.testing.expect(a.expire(500 * std.time.ns_per_ms));
    s.clear();
    try std.testing.expectEqualDeep(TextureSnapshot{ .generation = 1 }, s);
    try std.testing.expect(!a.expire(std.time.ns_per_s));
    for (0..512) |_| _ = a.push(1);
    s = a.analyze();
    try std.testing.expectEqual(512, s.capture_frames);
    try std.testing.expectEqual(255, s.pixels[0]);
    s.clear();
    try std.testing.expectEqualDeep(TextureSnapshot{ .generation = 1 }, s);
}
