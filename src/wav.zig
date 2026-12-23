//! Bounded-memory, seekable RIFF/WAVE PCM reader. Offsets count interleaved
//! sample frames (one sample per channel), not individual channel samples.
const std = @import("std");

const Encoding = enum { pcm16, float32 };
const Format = struct { encoding: Encoding, channels: u16, rate: u32, align_bytes: u16 };

pub const Wav = struct {
    file: std.fs.File,
    format: Format,
    data_offset: u64,
    samples: u64,

    pub fn open(path: []const u8) !Wav {
        // Fail immediately on a FIFO, even if it has no writer.
        const file: std.fs.File = .{ .handle = try std.posix.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true }, 0) };
        errdefer file.close();
        return parse(file);
    }

    pub fn close(self: Wav) void {
        self.file.close();
    }

    pub fn sampleRate(self: Wav) u32 {
        return self.format.rate;
    }

    pub fn videoFrameCount(self: Wav, fps: u32) u64 {
        return (self.samples * fps + self.format.rate - 1) / self.format.rate;
    }

    /// Decode and downmix real samples, padding with zero after EOF.
    pub fn readMono(self: Wav, start: u64, output: []f32) !void {
        var bytes: [8192]u8 = undefined;
        const stride = self.format.align_bytes;
        const count = @min(output.len, self.samples -| start);
        var done: usize = 0;
        while (done < count) {
            const n = @min(count - done, bytes.len / stride);
            const raw = bytes[0 .. n * stride];
            try readExact(self.file, self.data_offset + (start + done) * stride, raw);
            for (output[done..][0..n], 0..) |*sample, i| {
                const frame = raw[i * stride ..][0..stride];
                const left = decode(self.format.encoding, frame);
                sample.* = if (self.format.channels == 1) left else (left + decode(self.format.encoding, frame[stride / 2 ..])) * 0.5;
            }
            done += n;
        }
        @memset(output[done..], 0);
    }
};

fn readExact(file: std.fs.File, offset: u64, bytes: []u8) !void {
    if (try file.preadAll(bytes, offset) != bytes.len) return error.TruncatedWav;
}

fn parse(file: std.fs.File) !Wav {
    const stat = try file.stat();
    if (stat.kind != .file) return error.WavNotRegularFile;
    var header: [12]u8 = undefined;
    try readExact(file, 0, &header);
    if (!std.mem.eql(u8, header[0..4], "RIFF") or !std.mem.eql(u8, header[8..12], "WAVE")) return error.InvalidWav;
    const end = @as(u64, std.mem.readInt(u32, header[4..8], .little)) + 8;
    if (end < header.len or end > stat.size) return error.TruncatedWav;
    var offset: u64 = header.len;
    var format: ?Format = null;
    var data_offset: ?u64 = null;
    var data_size: u64 = 0;
    while (offset < end) {
        var chunk: [8]u8 = undefined;
        if (end - offset < chunk.len) return error.TruncatedWav;
        try readExact(file, offset, &chunk);
        const size = @as(u64, std.mem.readInt(u32, chunk[4..8], .little));
        const body = offset + chunk.len;
        offset = body + size + (size % 2);
        if (offset > end) return error.TruncatedWav;
        if (std.mem.eql(u8, chunk[0..4], "fmt ")) {
            if (format != null or size < 16) return error.InvalidWav;
            var fmt: [40]u8 = undefined;
            const bytes = fmt[0..@min(size, fmt.len)];
            try readExact(file, body, bytes);
            format = try parseFormat(bytes, size);
        } else if (std.mem.eql(u8, chunk[0..4], "data")) {
            if (data_offset != null) return error.InvalidWav;
            data_offset = body;
            data_size = size;
        }
    }
    const fmt = format orelse return error.InvalidWav;
    if (data_size == 0 or data_size % fmt.align_bytes != 0) return error.InvalidWav;
    return .{ .file = file, .format = fmt, .data_offset = data_offset orelse return error.InvalidWav, .samples = data_size / fmt.align_bytes };
}

fn parseFormat(fmt: []const u8, size: u64) !Format {
    var tag = std.mem.readInt(u16, fmt[0..2], .little);
    const channels = std.mem.readInt(u16, fmt[2..4], .little);
    const rate = std.mem.readInt(u32, fmt[4..8], .little);
    const byte_rate = std.mem.readInt(u32, fmt[8..12], .little);
    const stride = std.mem.readInt(u16, fmt[12..14], .little);
    const bits = std.mem.readInt(u16, fmt[14..16], .little);
    if (size != 16 and (size < 18 or 18 + @as(u64, std.mem.readInt(u16, fmt[16..18], .little)) > size)) return error.InvalidWav;
    if (tag == 0xfffe) {
        const guid_suffix = "\x00\x00\x00\x00\x10\x00\x80\x00\x00\xaa\x00\x38\x9b\x71";
        if (size < 40 or std.mem.readInt(u16, fmt[16..18], .little) < 22 or
            std.mem.readInt(u16, fmt[18..20], .little) != bits or !std.mem.eql(u8, fmt[26..40], guid_suffix)) return error.UnsupportedWavFormat;
        tag = std.mem.readInt(u16, fmt[24..26], .little);
    }
    const encoding: Encoding = if (tag == 1 and bits == 16) .pcm16 else if (tag == 3 and bits == 32) .float32 else return error.UnsupportedWavFormat;
    if (channels < 1 or channels > 2 or rate == 0 or rate > 768000) return error.UnsupportedWavFormat;
    if (stride != channels * (bits / 8) or byte_rate != rate * stride) return error.InvalidWav;
    return .{ .encoding = encoding, .channels = channels, .rate = rate, .align_bytes = stride };
}

fn decode(encoding: Encoding, bytes: []const u8) f32 {
    return switch (encoding) {
        .pcm16 => @as(f32, @floatFromInt(std.mem.readInt(i16, bytes[0..2], .little))) / 32768,
        .float32 => blk: {
            const sample: f32 = @bitCast(std.mem.readInt(u32, bytes[0..4], .little));
            break :blk if (std.math.isFinite(sample)) std.math.clamp(sample, -1, 1) else 0;
        },
    };
}

const stereo = "RIFF\x34\x00\x00\x00WAVEJUNK\x03\x00\x00\x00odd\x00" ++
    "fmt \x10\x00\x00\x00\x01\x00\x02\x00\x80\xbb\x00\x00\x00\xee\x02\x00\x04\x00\x10\x00" ++
    "data\x04\x00\x00\x00\x00\x80\x00\x40";

fn fixture(dir: std.fs.Dir, bytes: []const u8) !std.fs.File {
    const file = try dir.createFile("audio.wav", .{ .read = true });
    errdefer file.close();
    try file.writeAll(bytes);
    return file;
}

test "WAV parses PCM16 stereo with padded metadata and downmixes and pads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try fixture(tmp.dir, stereo);
    defer file.close();
    const wav = try parse(file);
    try std.testing.expectEqual(48000, wav.sampleRate());
    try std.testing.expectEqual(1, wav.samples);
    try std.testing.expectEqual(1, wav.videoFrameCount(60));
    var samples: [2]f32 = undefined;
    try wav.readMono(0, &samples);
    try std.testing.expectEqualSlices(f32, &.{ -0.25, 0 }, &samples);
    try wav.readMono(1, &samples);
    try std.testing.expectEqualSlices(f32, &.{ 0, 0 }, &samples);
}

test "WAV parses float32 extensible mono and sanitizes non-finite samples" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try fixture(tmp.dir, "RIFF\x48\x00\x00\x00WAVE" ++
        "fmt \x28\x00\x00\x00\xfe\xff\x01\x00\x44\xac\x00\x00\x10\xb1\x02\x00\x04\x00\x20\x00" ++
        "\x16\x00\x20\x00\x04\x00\x00\x00\x03\x00\x00\x00\x00\x00\x10\x00\x80\x00\x00\xaa\x00\x38\x9b\x71" ++
        "data\x0c\x00\x00\x00\x00\x00\x00\x3f\x00\x00\xc0\x7f\x00\x00\x00\xc0");
    defer file.close();
    const wav = try parse(file);
    try std.testing.expectEqual(44100, wav.sampleRate());
    var samples: [3]f32 = undefined;
    try wav.readMono(0, &samples);
    try std.testing.expectEqualSlices(f32, &.{ 0.5, 0, -1 }, &samples);
}

test "WAV rejects bad RIFF sizes, alignment and unsupported encoding" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const short = try fixture(tmp.dir, stereo[0 .. stereo.len - 1]);
    defer short.close();
    try std.testing.expectError(error.TruncatedWav, parse(short));
    var bytes = stereo[0..stereo.len].*;
    bytes[32] = 7; // format tag
    const unsupported = try fixture(tmp.dir, &bytes);
    defer unsupported.close();
    try std.testing.expectError(error.UnsupportedWavFormat, parse(unsupported));
    bytes[32] = 1;
    bytes[44] = 2; // block alignment
    const misaligned = try fixture(tmp.dir, &bytes);
    defer misaligned.close();
    try std.testing.expectError(error.InvalidWav, parse(misaligned));
}
