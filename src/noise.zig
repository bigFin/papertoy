// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");

pub const NoiseKind = enum {
    rgba_256,
    gray_256,
    rgba_64,

    pub fn side(self: NoiseKind) usize {
        return if (self == .rgba_64) 64 else 256;
    }
};

// One SplitMix64 step per pixel, row-major from the bottom left. All
// arithmetic wraps modulo 2^64. Bits 0..31 in least-significant byte first
// order give RGBA; gray uses only the low byte. Flip rows, not the stream.
pub fn generate(kind: NoiseKind, flip: bool, pixels: []u8) void {
    const n = kind.side();
    std.debug.assert(pixels.len == n * n * 4);
    var state: u64 = switch (kind) {
        .rgba_256 => 1,
        .gray_256 => 2,
        .rgba_64 => 3,
    };
    for (0..n) |y| {
        const row = if (flip) n - 1 - y else y;
        for (0..n) |x| {
            state +%= 0x9e3779b97f4a7c15;
            var z = state;
            z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
            z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
            z ^= z >> 31;
            const pixel = pixels[(row * n + x) * 4 ..][0..4];
            if (kind == .gray_256) {
                const g: u8 = @truncate(z);
                pixel.* = .{ g, g, g, 255 };
            } else std.mem.writeInt(u32, pixel, @truncate(z), .little);
        }
    }
}

test "noise RGBA8 golden SHA-256, grayscale and per-component distribution" {
    for ([_]NoiseKind{ .rgba_256, .gray_256, .rgba_64 }, [_][]const u8{
        "746e877039173682a49a8dd4957244d98463d14f289174040fc08009775d477c",
        "482b9ea2d9218241e12569fea1eb453fe70fc549a319d6086fc2daabb7ed294c",
        "b5974414d03afd7cc8767972633b9ceece5377517673a404137ac85a34624d0d",
    }) |kind, expected| {
        const count = kind.side() * kind.side();
        const bytes = try std.testing.allocator.alloc(u8, count * 4);
        defer std.testing.allocator.free(bytes);
        generate(kind, false, bytes);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        try std.testing.expectEqualStrings(expected, &std.fmt.bytesToHex(digest, .lower));
        var bins = std.mem.zeroes([4][16]usize);
        for (0..count) |i| {
            const p = bytes[i * 4 ..][0..4];
            if (kind == .gray_256) try std.testing.expect(p[0] == p[1] and p[1] == p[2] and p[3] == 255);
            for (p, 0..) |v, c| bins[c][v >> 4] += 1;
        }
        if (kind != .gray_256) {
            for (bins) |component| for (component) |hits| {
                try std.testing.expect(hits >= count / 16 * 3 / 4 and hits <= count / 16 * 5 / 4);
            };
        }
    }
}
