// SPDX-License-Identifier: GPL-3.0-only
//! Sitka's native-endian SITKFEED v1 shared-memory writer.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

pub const default_width = 640;
pub const default_height = 360;
const magic: u64 = 0x5349544B46454544;
const version = 1;
const header_bytes = 4096;
const arena_name = "feed.shm";
const staging_name = ".feed.shm.tmp";
const lock_name = "feed.lock";

const Control = extern struct {
    magic: u64,
    version: u32,
    width: u32,
    height: u32,
    stride: u32,
    seq: u64 align(8),
    content_gen: u64 align(8),
    frame_index: u64 align(8),
    stamp_ns: u64 align(8),
    published_side: u32,
    producer_alive: u32,
    producer_pid: i32,
    flags: u32,
};

const offsets = .{
    .{ "magic", 0 },           .{ "version", 8 },         .{ "width", 12 },
    .{ "height", 16 },         .{ "stride", 20 },         .{ "seq", 24 },
    .{ "content_gen", 32 },    .{ "frame_index", 40 },    .{ "stamp_ns", 48 },
    .{ "published_side", 56 }, .{ "producer_alive", 60 }, .{ "producer_pid", 64 },
    .{ "flags", 68 },
};

comptime {
    for (offsets) |entry| {
        if (@offsetOf(Control, entry[0]) != entry[1]) @compileError("SITKFEED Control offset mismatch: " ++ entry[0]);
    }
    if (@sizeOf(Control) != 72) @compileError("SITKFEED Control size mismatch");
}

fn validOutputName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128 or name[0] == '.' or std.mem.indexOf(u8, name, "..") != null) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.' and c != ':') return false;
    }
    return true;
}

const dir_flags: posix.O = .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };

fn ensurePrivateDir(fd: posix.fd_t) !void {
    const info = try posix.fstat(fd);
    if (!posix.S.ISDIR(info.mode) or info.uid != posix.geteuid()) return error.UnsafeFeedDirectory;
    if (info.mode & 0o7777 != 0o700) try posix.fchmod(fd, 0o700);
}

fn openDirAt(parent: posix.fd_t, name: []const u8, private: bool) !posix.fd_t {
    var created = false;
    const fd = posix.openat(parent, name, dir_flags, 0) catch |err| blk: {
        if (err != error.FileNotFound) return err;
        if (posix.mkdirat(parent, name, 0o700)) |_| {
            created = true;
        } else |mkdir_err| if (mkdir_err != error.PathAlreadyExists) return mkdir_err;
        break :blk try posix.openat(parent, name, dir_flags, 0);
    };
    errdefer posix.close(fd);
    if (private or created) try ensurePrivateDir(fd);
    return fd;
}

fn openFeedDir(path: []const u8) !posix.fd_t {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidFeedDirectory;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    var leaf: []const u8 = "";
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.InvalidFeedDirectory;
        leaf = part;
    }
    if (leaf.len == 0 or std.mem.eql(u8, leaf, ".")) return error.InvalidFeedDirectory;

    // Walk with directory descriptors so no component can redirect through a
    // symlink. Do not chmod existing ancestors (e.g. /tmp or XDG_RUNTIME_DIR).
    var fd = try posix.open(if (std.fs.path.isAbsolute(path)) "/" else ".", dir_flags, 0);
    errdefer posix.close(fd);
    parts.reset();
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        const next = try openDirAt(fd, part, parts.peek() == null);
        posix.close(fd);
        fd = next;
    }
    return fd;
}

fn lockRequest() posix.Flock {
    return .{ .type = posix.F.WRLCK, .whence = posix.SEEK.SET, .start = 0, .len = 0, .pid = 0 };
}

fn lockWriter(fd: posix.fd_t) !void {
    var request = lockRequest();
    _ = try posix.fcntl(fd, posix.F.SETLK, @intFromPtr(&request));
}

fn checkLockFile(info: posix.Stat) !void {
    if (!posix.S.ISREG(info.mode) or info.uid != posix.geteuid() or info.nlink != 1) return error.UnsafeFeedLock;
}

fn openOwnerLock(dir: posix.fd_t) !posix.fd_t {
    var flags: posix.O = .{ .ACCMODE = .RDWR, .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true };
    if (posix.fstatatZ(dir, lock_name, posix.AT.SYMLINK_NOFOLLOW)) |info| {
        // Even opening a hard link and closing it after fstat would release
        // this process's POSIX locks on that inode, possibly on another output.
        try checkLockFile(info);
    } else |err| {
        if (err != error.FileNotFound) return err;
        flags.CREAT = true;
        flags.EXCL = true;
    }
    const fd = try posix.openatZ(dir, lock_name, flags, 0o600);
    errdefer posix.close(fd);
    const info = try posix.fstat(fd);
    try checkLockFile(info);
    lockWriter(fd) catch |err| return if (err == error.Locked) error.WouldBlock else err;
    if (info.mode & 0o7777 != 0o600) try posix.fchmod(fd, 0o600);
    return fd;
}

fn beginWrite(ctrl: *Control) u64 {
    const prev = @atomicRmw(u64, &ctrl.seq, .Add, 1, .acq_rel);
    // Publish the odd sequence before making any header or payload stores
    // visible. In particular, use an explicit store barrier on AArch64.
    switch (builtin.cpu.arch) {
        .aarch64, .aarch64_be => asm volatile ("dmb ishst" ::: .{ .memory = true }),
        else => asm volatile ("" ::: .{ .memory = true }),
    }
    return prev;
}

fn removeStaging(dir: posix.fd_t) !void {
    posix.unlinkatZ(dir, staging_name, 0) catch |err| if (err != error.FileNotFound) return err;
}

fn reserveSpace(fd: posix.fd_t, len: usize) !void {
    // Extending a file alone leaves holes; a full filesystem could SIGBUS on
    // the first mapped write instead of returning a local feed error.
    while (true) switch (posix.errno(std.c.fallocate(fd, 0, 0, @intCast(len)))) {
        .SUCCESS => return,
        .INTR => continue,
        .NOSPC, .DQUOT => return error.FeedDiskFull,
        else => return error.FeedAllocationFailed,
    };
}

pub const Writer = struct {
    dir: posix.fd_t,
    owner_fd: posix.fd_t,
    arena_fd: posix.fd_t,
    mapping: []align(std.heap.page_size_min) u8,
    payload_bytes: usize,
    installed: bool = false,
    content_changed: bool = false,

    pub fn init(path: []const u8, output: []const u8, width: u32, height: u32) !Writer {
        if (!validOutputName(output)) return error.InvalidOutputName;
        if (width < 16 or width > 1920 or height < 16 or height > 1080) return error.InvalidFeedDimensions;

        const base = try openFeedDir(path);
        defer posix.close(base);
        const dir = try openDirAt(base, output, true);
        errdefer posix.close(dir);
        // fcntl locks are per-process: closing a second fd on feed.lock would
        // release the first writer's lock. Guard the directory before opening
        // that file, including if a compositor announces a duplicate name.
        try posix.flock(dir, posix.LOCK.EX | posix.LOCK.NB);
        const owner_fd = try openOwnerLock(dir);
        errdefer posix.close(owner_fd);

        // Only the owner may reap a staging file abandoned by a crash. Never
        // remove the stable lock or truncate the previously published inode.
        try removeStaging(dir);
        const arena_fd = try posix.openatZ(dir, staging_name, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .EXCL = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        }, 0o600);
        errdefer posix.close(arena_fd);
        errdefer removeStaging(dir) catch {};
        try posix.fchmod(arena_fd, 0o600);
        const stride = width * 4;
        const payload_bytes = @as(usize, stride) * height;
        const arena_bytes = header_bytes + 2 * payload_bytes;
        try posix.ftruncate(arena_fd, @intCast(arena_bytes));
        try reserveSpace(arena_fd, arena_bytes);
        const mapping = try posix.mmap(null, arena_bytes, posix.PROT.READ | posix.PROT.WRITE, .{ .TYPE = .SHARED }, arena_fd, 0);
        errdefer posix.munmap(mapping);
        try lockWriter(arena_fd);

        const self: Writer = .{ .dir = dir, .owner_fd = owner_fd, .arena_fd = arena_fd, .mapping = mapping, .payload_bytes = payload_bytes };
        self.control().* = .{
            .magic = magic,
            .version = version,
            .width = width,
            .height = height,
            .stride = stride,
            .seq = 0,
            .content_gen = 1,
            .frame_index = 0,
            .stamp_ns = 0,
            .published_side = 0,
            .producer_alive = 1,
            .producer_pid = std.c.getpid(),
            .flags = 0,
        };
        return self;
    }

    fn control(self: *const Writer) *Control {
        return @ptrCast(self.mapping.ptr);
    }

    fn sideBytes(self: *const Writer, side: u32) []u8 {
        const offset = header_bytes + side * self.payload_bytes;
        return self.mapping[offset..][0..self.payload_bytes];
    }

    pub fn markContentChanged(self: *Writer) void {
        self.content_changed = true;
    }

    pub fn publish(self: *Writer, top_down_straight_rgba: []const u8) !void {
        std.debug.assert(top_down_straight_rgba.len == self.payload_bytes);
        const ctrl = self.control();
        const frame_index = try std.math.add(u64, @atomicLoad(u64, &ctrl.frame_index, .monotonic), 1);
        const prev_gen = @atomicLoad(u64, &ctrl.content_gen, .monotonic);
        const content_gen = if (self.content_changed and frame_index != 1)
            try std.math.add(u64, prev_gen, 1)
        else
            prev_gen;
        const side = if (frame_index == 1) 0 else @atomicLoad(u32, &ctrl.published_side, .monotonic) ^ 1;
        const ts = try posix.clock_gettime(posix.CLOCK.MONOTONIC);
        const stamp_ns = @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));

        // Mark odd before touching even the inactive side: a slow reader may
        // still be copying that side from two publications ago.
        const prev = beginWrite(ctrl);
        @memcpy(self.sideBytes(side), top_down_straight_rgba);
        @atomicStore(u64, &ctrl.content_gen, content_gen, .monotonic);
        @atomicStore(u64, &ctrl.frame_index, frame_index, .monotonic);
        @atomicStore(u64, &ctrl.stamp_ns, stamp_ns, .monotonic);
        @atomicStore(u32, &ctrl.published_side, side, .monotonic);
        @atomicStore(u64, &ctrl.seq, prev +% 2, .release);
        self.content_changed = false;

        if (!self.installed) {
            try posix.renameatZ(self.dir, staging_name, self.dir, arena_name);
            self.installed = true;
        }
    }

    pub fn deinit(self: *Writer) void {
        const ctrl = self.control();
        const prev = beginWrite(ctrl);
        @atomicStore(u32, &ctrl.producer_alive, 0, .monotonic);
        @atomicStore(u64, &ctrl.seq, prev +% 2, .release);
        if (!self.installed) removeStaging(self.dir) catch {};
        posix.munmap(self.mapping);
        posix.close(self.arena_fd);
        posix.close(self.owner_fd);
        posix.close(self.dir);
    }
};

pub fn unpremultiply(rgba: []u8) void {
    std.debug.assert(rgba.len % 4 == 0);
    var i: usize = 0;
    while (i < rgba.len) : (i += 4) {
        const pixel = rgba[i..][0..4];
        const alpha: u32 = pixel[3];
        switch (alpha) {
            0 => @memset(pixel[0..3], 0),
            255 => {},
            else => for (pixel[0..3]) |*c| {
                c.* = @intCast(@min(255, (@as(u32, c.*) * 255 + alpha / 2) / alpha));
            },
        }
    }
}

test "SITKFEED v1 control ABI and constants" {
    inline for (offsets) |entry| try std.testing.expectEqual(@as(usize, entry[1]), @offsetOf(Control, entry[0]));
    try std.testing.expectEqual(72, @sizeOf(Control));
    try std.testing.expectEqual(0x5349544B46454544, magic);
    try std.testing.expectEqual(1, version);
    try std.testing.expectEqual(4096, header_bytes);
}

test "SITKFEED uses only safe literal output names" {
    for ([_][]const u8{ "DP-1", "HDMI-A-1", "x.y:0_1", "a" ** 128 }) |name|
        try std.testing.expect(validOutputName(name));
    for ([_][]const u8{ "", "..", ".hidden", "DP..1", "a/b", "a\\b", "DP-1 ", "a\x00b", "é", "a" ** 129 }) |name|
        try std.testing.expect(!validOutputName(name));
}

test "SITKFEED normalizes premultiplied alpha with rounding and clamping" {
    var pixels = [_]u8{ 12, 34, 56, 0, 1, 64, 129, 128, 120, 255, 0, 255, 1, 2, 3, 3 };
    unpremultiply(&pixels);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 2, 128, 255, 128, 120, 255, 0, 255, 85, 170, 255, 3 }, &pixels);
}

// Sitka checks the POSIX arena lock in another process. The same process
// would not see its own lock and closing its reader fd would release it.
fn expectChildLock(dir: posix.fd_t, name: [:0]const u8, expected_pid: ?posix.pid_t) !void {
    const child = try posix.fork();
    if (child == 0) {
        const fd = posix.openatZ(dir, name, .{ .ACCMODE = .RDWR, .NOFOLLOW = true }, 0) catch posix.exit(1);
        var read_lock = lockRequest();
        read_lock.type = posix.F.RDLCK;
        _ = posix.fcntl(fd, posix.F.GETLK, @intFromPtr(&read_lock)) catch posix.exit(2);
        if (expected_pid) |pid| {
            if (read_lock.type != posix.F.WRLCK or read_lock.pid != pid) posix.exit(3);
            if (lockWriter(fd)) |_| posix.exit(4) else |err| if (err != error.Locked) posix.exit(5);
        } else {
            if (read_lock.type != posix.F.UNLCK) posix.exit(6);
            lockWriter(fd) catch posix.exit(7);
        }
        posix.exit(0);
    }
    try std.testing.expectEqual(0, posix.waitpid(child, 0).status);
}

fn readControl(fd: posix.fd_t) !Control {
    var ctrl: Control = undefined;
    const bytes = std.mem.asBytes(&ctrl);
    try std.testing.expectEqual(bytes.len, try posix.pread(fd, bytes, 0));
    return ctrl;
}

test "SITKFEED publishes a ready inode atomically and replaces it without changing old readers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(path);

    const frame_a = [_]u8{ 1, 2, 3, 4 } ** (16 * 16);
    const frame_b = [_]u8{ 5, 6, 7, 8 } ** (16 * 16);
    var first = try Writer.init(path, "DP-1", 16, 16);
    var first_closed = false;
    defer if (!first_closed) first.deinit();
    try std.testing.expectError(error.FileNotFound, posix.fstatatZ(first.dir, arena_name, posix.AT.SYMLINK_NOFOLLOW));
    const lock_inode = (try posix.fstat(first.owner_fd)).ino;
    const pid = std.c.getpid();
    try std.testing.expectError(error.WouldBlock, Writer.init(path, "DP-1", 16, 16));
    try expectChildLock(first.dir, lock_name, pid);
    try expectChildLock(first.dir, staging_name, pid);
    try first.publish(&frame_a);

    const old = try posix.openatZ(first.dir, arena_name, .{ .NOFOLLOW = true }, 0);
    defer posix.close(old); // Kept open until after teardown to preserve the writer lock.
    const old_info = try posix.fstat(old);
    try std.testing.expectEqual(0o600, old_info.mode & 0o7777);
    try std.testing.expectEqual(@as(posix.off_t, header_bytes + 2 * frame_a.len), old_info.size);
    const a = try readControl(old);
    try std.testing.expectEqual(magic, a.magic);
    try std.testing.expectEqual(1, a.version);
    try std.testing.expectEqual(16, a.width);
    try std.testing.expectEqual(16, a.height);
    try std.testing.expectEqual(64, a.stride);
    try std.testing.expectEqual(1, a.frame_index);
    try std.testing.expectEqual(1, a.content_gen);
    try std.testing.expectEqual(0, a.published_side);
    try std.testing.expectEqual(1, a.producer_alive);
    try std.testing.expectEqual(pid, a.producer_pid);
    try std.testing.expectEqual(0, a.flags);
    try std.testing.expectEqual(2, a.seq);
    try std.testing.expect(a.stamp_ns > 0);
    try std.testing.expectEqualSlices(u8, &frame_a, first.sideBytes(0));
    try expectChildLock(first.dir, arena_name, pid);

    try first.publish(&frame_b);
    const b = try readControl(old);
    try std.testing.expectEqual(2, b.frame_index);
    try std.testing.expectEqual(1, b.content_gen);
    try std.testing.expectEqual(1, b.published_side);
    try std.testing.expectEqual(a.seq + 2, b.seq);
    try std.testing.expect(b.stamp_ns >= a.stamp_ns);
    try std.testing.expectEqualSlices(u8, &frame_a, first.sideBytes(0));
    try std.testing.expectEqualSlices(u8, &frame_b, first.sideBytes(1));

    first.markContentChanged();
    try first.publish(&frame_b);
    first.markContentChanged();
    try first.publish(&frame_a);
    first.deinit();
    first_closed = true;
    const stopped = try readControl(old);
    try std.testing.expectEqual(4, stopped.frame_index);
    try std.testing.expectEqual(3, stopped.content_gen);
    try std.testing.expectEqual(10, stopped.seq);
    try std.testing.expectEqual(0, stopped.producer_alive);

    const dir = try posix.openat(tmp.dir.fd, "DP-1", dir_flags, 0);
    defer posix.close(dir);
    try expectChildLock(dir, arena_name, null);
    try expectChildLock(dir, lock_name, null);
    var second = try Writer.init(path, "DP-1", 17, 16);
    defer second.deinit();
    try std.testing.expectEqual(lock_inode, (try posix.fstat(second.owner_fd)).ino);
    try std.testing.expectEqual(old_info.ino, (try posix.fstatatZ(dir, arena_name, posix.AT.SYMLINK_NOFOLLOW)).ino);
    try second.publish(&([_]u8{0} ** (17 * 16 * 4)));
    try std.testing.expect(old_info.ino != (try posix.fstatatZ(dir, arena_name, posix.AT.SYMLINK_NOFOLLOW)).ino);
    const current = try readControl(second.arena_fd);
    try std.testing.expectEqual(1, current.frame_index);
    try std.testing.expectEqual(1, current.content_gen);
    try std.testing.expectEqual(17, current.width);
    try std.testing.expectEqual(stopped, try readControl(old));
}

test "SITKFEED rejects a hard-linked ownership file without dropping another output's lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(path);

    var writer = try Writer.init(path, "DP-1", 16, 16);
    defer writer.deinit();
    try tmp.dir.makeDir("DP-2");
    try posix.linkatZ(writer.dir, lock_name, tmp.dir.fd, "DP-2/feed.lock", 0);
    try std.testing.expectError(error.UnsafeFeedLock, Writer.init(path, "DP-2", 16, 16));
    try expectChildLock(writer.dir, lock_name, std.c.getpid());
}

test "SITKFEED rejects path redirects and cleans up after failed rename" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = std.testing.allocator;
    const path = try tmp.dir.realpathAlloc(a, ".");
    defer a.free(path);
    const base = try std.fs.path.join(a, &.{ path, "base" });
    defer a.free(base);
    const redirected = try std.fs.path.join(a, &.{ path, "redirect", "must-not-create" });
    defer a.free(redirected);

    try tmp.dir.makeDir("victim");
    var victim = try tmp.dir.openDir("victim", .{ .iterate = true });
    defer victim.close();
    try posix.fchmod(victim.fd, 0o755);
    try tmp.dir.symLink("victim", "base", .{ .is_directory = true });
    try tmp.dir.symLink("victim", "redirect", .{ .is_directory = true });
    try std.testing.expectError(error.NotDir, Writer.init(base, "DP-1", 16, 16));
    try std.testing.expectError(error.NotDir, Writer.init(redirected, "DP-1", 16, 16));
    try std.testing.expectError(error.FileNotFound, victim.access("must-not-create", .{}));
    try tmp.dir.deleteFile("base");
    try tmp.dir.makeDir("base");
    try tmp.dir.symLink("../victim", "base/DP-1", .{ .is_directory = true });
    try std.testing.expectError(error.NotDir, Writer.init(base, "DP-1", 16, 16));
    try std.testing.expectEqual(0o755, (try posix.fstat(victim.fd)).mode & 0o7777);
    try tmp.dir.deleteFile("base/DP-1");
    try tmp.dir.makeDir("base/DP-1");
    try tmp.dir.symLink("../../victim/file", "base/DP-1/feed.lock", .{});
    try std.testing.expectError(error.UnsafeFeedLock, Writer.init(base, "DP-1", 16, 16));
    try std.testing.expectError(error.FileNotFound, victim.access("file", .{}));
    try tmp.dir.deleteFile("base/DP-1/feed.lock");

    try tmp.dir.makeDir("base/DP-1/feed.shm");
    {
        var writer = try Writer.init(base, "DP-1", 16, 16);
        defer writer.deinit();
        if (writer.publish(&([_]u8{0} ** (16 * 16 * 4)))) |_| return error.ExpectedRenameFailure else |_| {}
        try std.testing.expect(!writer.installed);
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access("base/DP-1/" ++ staging_name, .{}));
    try tmp.dir.deleteDir("base/DP-1/feed.shm");
    var writer = try Writer.init(base, "DP-1", 16, 16);
    defer writer.deinit();
    try std.testing.expectEqual(0o700, (try posix.fstat(writer.dir)).mode & 0o7777);
    try std.testing.expectEqual(0o700, (try posix.fstatat(tmp.dir.fd, "base", 0)).mode & 0o7777);
    try writer.publish(&([_]u8{0} ** (16 * 16 * 4)));
}
