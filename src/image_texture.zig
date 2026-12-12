// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const Allocator = std.mem.Allocator;
const max_axis = 4096;
const max_file = 32 * 1024 * 1024;
const max_pixels = 64 * 1024 * 1024;
pub const budget = 128 * 1024 * 1024;

pub const Image = struct {
    width: u32,
    height: u32,
    pixels: []const u8,

    pub fn flipRows(self: Image, allocator: Allocator) ![]u8 {
        const pixels = try allocator.alloc(u8, self.pixels.len);
        const stride = self.width * 4;
        for (0..self.height) |y| {
            @memcpy(pixels[y * stride ..][0..stride], self.pixels[(self.height - 1 - y) * stride ..][0..stride]);
        }
        return pixels;
    }

    pub fn deinit(self: Image, allocator: Allocator) void {
        allocator.free(self.pixels);
    }
};

pub fn load(allocator: Allocator, path: []const u8, flip: bool, remaining: usize) !Image {
    // A FIFO must not block startup while we check the opened descriptor.
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    const file = std.fs.File{ .handle = try std.posix.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true }, 0) };
    defer file.close();
    const stat = try file.stat();
    if (stat.kind != .file) return error.NotRegularFile;
    if (stat.size > max_file) return error.FileTooBig;
    const data = try allocator.alloc(u8, @intCast(stat.size));
    defer allocator.free(data);
    if (try file.readAll(data) != data.len) return error.InvalidPng;
    return decode(allocator, data, flip, remaining);
}

extern fn decode_png_rows(data: [*]const u8, len: usize, width: u32, height: u32, rows: [*][*]u8) c_int;

fn decode(allocator: Allocator, data: []const u8, flip: bool, remaining: usize) !Image {
    // Check IHDR before allocating; libpng validates the rest of the stream.
    if (data.len < 33 or !std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR") or
        std.hash.Crc32.hash(data[12..29]) != std.mem.readInt(u32, data[29..33], .big)) return error.InvalidPng;
    const w = std.mem.readInt(u32, data[16..20], .big);
    const h = std.mem.readInt(u32, data[20..24], .big);
    if (w == 0 or h == 0 or w > max_axis or h > max_axis) return error.InvalidPngDimensions;
    const stride = try std.math.mul(usize, w, 4);
    const size = try std.math.mul(usize, h, stride);
    if (size > max_pixels or size > remaining) return error.ImageBudgetExceeded;
    const pixels = try allocator.alloc(u8, size);
    errdefer allocator.free(pixels);
    // PNG row zero becomes GL row zero (uv.y=0), or the last row if flipped.
    var rows: [max_axis][*]u8 = undefined;
    for (rows[0..h], 0..) |*row, y| row.* = pixels.ptr + stride * (if (flip) h - 1 - y else y);
    if (decode_png_rows(data.ptr, data.len, w, h, &rows) == 0) return error.InvalidPng;
    return .{ .width = w, .height = h, .pixels = pixels };
}

fn fixture(comptime hex: []const u8) [hex.len / 2]u8 {
    var bytes: [hex.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, hex) catch unreachable;
    return bytes;
}

const quadrants = fixture("89504e470d0a1a0a0000000d494844520000000200000002080600000072b60d240000001449444154789c63f8cfc0f01f0c81341030fc070047ca08f88b4e43850000000049454e44ae426082");

test "RGBA quadrants in PNG and flipped order" {
    const top = "\xff\x00\x00\xff\x00\xff\x00\xff";
    const bottom = "\x00\x00\xff\xff\xff\xff\x00\xff";
    for ([_]bool{ false, true }) |flip| {
        const img = try decode(std.testing.allocator, &quadrants, flip, 16);
        defer img.deinit(std.testing.allocator);
        try std.testing.expectEqualSlices(u8, if (flip) bottom ++ top else top ++ bottom, img.pixels);
    }
}

test "RGB with linear gAMA, gray, 16-bit gray alpha, and packed palette with tRNS" {
    for ([_]struct { png: []const u8, rgba: []const u8 }{
        .{ .png = &fixture("89504e470d0a1a0a0000000d4948445200000001000000010802000000907753de0000000467414d41000186a031e8965f0000000c49444154789c63b088fa0700025e0191c6ae9f9a0000000049454e44ae426082"), .rgba = "\x38\x5a\xfe\xff" },
        .{ .png = &fixture("89504e470d0a1a0a0000000d49484452000000010000000108000000003a7e9b550000000a49444154789c63300300003800370ba8cab70000000049454e44ae426082"), .rgba = "\x36\x36\x36\xff" },
        .{ .png = &fixture("89504e470d0a1a0a0000000d4948445200000001000000011004000000e58cd0410000000d49444154789c6310fa6ff21f0004b102455141eb1f0000000049454e44ae426082"), .rgba = "\x12\x12\x12\x34" },
        .{ .png = &fixture("89504e470d0a1a0a0000000d4948445200000002000000010103000000ceecedc900000006504c54456162636465665f2b21830000000174524e53145a3c0c1b0000000a49444154789c63700000004200412937f4ef0000000049454e44ae426082"), .rgba = "abc\x14def\xff" },
    }) |case| {
        const img = try decode(std.testing.allocator, case.png, false, budget);
        defer img.deinit(std.testing.allocator);
        try std.testing.expectEqualSlices(u8, case.rgba, img.pixels);
    }
}

test "every truncation and single byte corruption fails cleanly" {
    for (0..quadrants.len) |i| {
        try std.testing.expectError(error.InvalidPng, decode(std.testing.allocator, quadrants[0..i], false, budget));
        var corrupt = quadrants;
        corrupt[i] ^= 1;
        try std.testing.expectError(error.InvalidPng, decode(std.testing.allocator, &corrupt, false, budget));
    }
}

test "dimensions and aggregate budget checked before allocation" {
    var none = std.heap.FixedBufferAllocator.init(&.{});
    for ([_]usize{ 16, 20 }) |offset| {
        for ([_]u32{ 0, 4097, 0xffffffff }) |n| {
            var png = quadrants;
            std.mem.writeInt(u32, png[offset..][0..4], n, .big);
            std.mem.writeInt(u32, png[29..33], std.hash.Crc32.hash(png[12..29]), .big);
            try std.testing.expectError(error.InvalidPngDimensions, decode(none.allocator(), &png, false, budget));
        }
    }
    try std.testing.expectError(error.ImageBudgetExceeded, decode(none.allocator(), &quadrants, false, 15));
}

test "reject missing, nonregular and oversized files" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(a, ".");
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "large.png" });
    defer a.free(path);
    try std.testing.expectError(error.FileNotFound, load(a, path, false, budget));
    try std.testing.expectError(error.NotRegularFile, load(a, dir, false, budget));
    const file = try tmp.dir.createFile("large.png", .{});
    defer file.close();
    try file.setEndPos(max_file + 1);
    try std.testing.expectError(error.FileTooBig, load(a, path, false, budget));
}
