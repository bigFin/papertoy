//! Optional, local coordination between PaperToy renderers, not a security
//! boundary or a claim about whether a buffer has reached the display.
const std = @import("std");
const posix = std.posix;
const builtin = @import("builtin");
const locks = @cImport({
    @cDefine("_GNU_SOURCE", "1");
    @cInclude("fcntl.h");
});

pub const recheck_ms: i32 = 100;

const SocketIdentity = struct {
    dev: u64,
    ino: u64,

    fn at(dir: posix.fd_t, path: []const u8) ?SocketIdentity {
        const info = posix.fstatat(dir, path, 0) catch return null;
        if (!posix.S.ISSOCK(info.mode)) return null;
        return .{ .dev = @intCast(info.dev), .ino = @intCast(info.ino) };
    }
};

pub const Session = struct {
    dir: posix.fd_t,
    socket: SocketIdentity,

    /// Sample the filesystem endpoint before libwayland connects. An inherited
    /// WAYLAND_SOCKET does not establish a relationship with WAYLAND_DISPLAY.
    pub fn beforeConnect() ?Session {
        if (builtin.os.tag != .linux or posix.getenv("WAYLAND_SOCKET") != null) return null;
        const runtime = posix.getenv("XDG_RUNTIME_DIR") orelse return null;
        const display = posix.getenv("WAYLAND_DISPLAY") orelse "wayland-0";
        const dir = openRuntime(runtime) orelse return null;
        const socket = SocketIdentity.at(dir, display) orelse {
            posix.close(dir);
            return null;
        };
        return .{ .dir = dir, .socket = socket };
    }

    /// Use the actual peer's filesystem socket (not fstat on the connected
    /// client FD, which is a different inode in every process). Comparing with
    /// the pre-connect sample rejects absent, replaced and ambiguous endpoints.
    pub fn matchesPeer(self: Session, fd: posix.fd_t) bool {
        if (builtin.os.tag != .linux) return false;
        var addr: posix.sockaddr.un = std.mem.zeroes(posix.sockaddr.un);
        var len: posix.socklen_t = @sizeOf(@TypeOf(addr));
        posix.getpeername(fd, @ptrCast(&addr), &len) catch return false;
        const offset = @offsetOf(posix.sockaddr.un, "path");
        if (addr.family != posix.AF.UNIX or len <= offset or len > offset + addr.path.len) return false;
        const path = std.mem.sliceTo(addr.path[0 .. len - offset], 0);
        if (!std.fs.path.isAbsolute(path)) return false;
        const actual = SocketIdentity.at(posix.AT.FDCWD, path) orelse return false;
        return std.meta.eql(self.socket, actual);
    }

    pub fn close(self: Session) void {
        posix.close(self.dir);
    }

    fn name(self: Session, buf: []u8, global_name: u32) []const u8 {
        // wl_registry names are shared across clients on one server. libwayland
        // allocates a new global name on re-add, even for the same connector.
        return std.fmt.bufPrint(buf, "papertoy-screensaver-{x}-{x}-{x}.lock", .{
            self.socket.dev, self.socket.ino, global_name,
        }) catch unreachable;
    }

    pub fn open(self: Session, global_name: u32) ?File {
        var buf: [80]u8 = undefined;
        // Never unlink this file: a concurrent opener must see the same inode.
        const fd = posix.openat(self.dir, self.name(&buf, global_name), .{
            .ACCMODE = .RDONLY,
            .CREAT = true,
            .CLOEXEC = true,
            .NOFOLLOW = true,
            .NONBLOCK = true,
        }, 0o600) catch return null;
        const file = File{ .fd = fd };
        if (!file.isPrivateRegular()) {
            file.close();
            return null;
        }
        return file;
    }
};

fn openRuntime(path: []const u8) ?posix.fd_t {
    if (!std.fs.path.isAbsolute(path)) return null;
    const dir = posix.open(std.mem.trimEnd(u8, path, "/"), .{
        .ACCMODE = .RDONLY,
        .CLOEXEC = true,
        .DIRECTORY = true,
        .NOFOLLOW = true,
    }, 0) catch return null;
    const info = posix.fstat(dir) catch {
        posix.close(dir);
        return null;
    };
    if (info.uid != posix.geteuid() or info.mode & 0o7777 != 0o700) {
        posix.close(dir);
        return null;
    }
    return dir;
}

pub const File = struct {
    fd: posix.fd_t,

    pub fn close(self: File) void {
        posix.close(self.fd);
    }

    fn isPrivateRegular(self: File) bool {
        const info = posix.fstat(self.fd) catch return false;
        return posix.S.ISREG(info.mode) and info.nlink == 1 and info.uid == posix.geteuid() and info.mode & 0o7777 == 0o600;
    }

    pub fn claim(self: File) bool {
        if (builtin.os.tag != .linux) return false;
        var request = lockRequest(locks.F_RDLCK);
        return self.isPrivateRegular() and self.fcntl(locks.F_OFD_SETLK, &request);
    }

    /// The wallpaper's distinct open description only asks about a write
    /// conflict. It never takes a lock and cannot prevent new shared claims.
    pub fn claimed(self: File) ?bool {
        if (builtin.os.tag != .linux) return null;
        var request = lockRequest(locks.F_WRLCK);
        if (!self.isPrivateRegular() or !self.fcntl(locks.F_OFD_GETLK, &request)) return null;
        if (request.l_type == locks.F_UNLCK) return false;
        if (request.l_type == locks.F_RDLCK and request.l_pid == -1) return true;
        return null;
    }

    fn fcntl(self: File, operation: c_int, request: *locks.struct_flock) bool {
        // std.posix.fcntl treats EINVAL as unreachable; an old kernel or an
        // unsupported filesystem may return it for OFD locks.
        while (true) {
            switch (posix.errno(locks.fcntl(self.fd, operation, request))) {
                .SUCCESS => return true,
                .INTR => continue,
                else => return false,
            }
        }
    }

    fn lockRequest(kind: i16) locks.struct_flock {
        return .{ .l_type = kind, .l_whence = posix.SEEK.SET, .l_start = 0, .l_len = 0, .l_pid = 0 };
    }
};

/// Keep animation scheduling separate from first frames and explicit draws.
pub const Gate = struct {
    paused: bool = false,

    pub fn step(self: *Gate, claimed: bool, first: bool) enum { normal, pause, refresh } {
        if (first) return .normal;
        const was_paused = self.paused;
        self.paused = claimed;
        if (claimed) return .pause;
        return if (was_paused) .refresh else .normal;
    }
};

test "shared claims overlap, never bleed to a different global and release on close" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session = Session{ .dir = tmp.dir.fd, .socket = .{ .dev = 2, .ino = 3 } };
    const observer = session.open(1) orelse return error.NoObserver;
    defer observer.close();
    const other_output = session.open(2) orelse return error.NoObserver;
    defer other_output.close();
    const other_session = Session{ .dir = tmp.dir.fd, .socket = .{ .dev = 2, .ino = 4 } };
    const other_compositor = other_session.open(1) orelse return error.NoObserver;
    defer other_compositor.close();

    try std.testing.expectEqual(@as(?bool, false), observer.claimed());
    {
        const one = session.open(1) orelse return error.NoClaim;
        defer one.close();
        try std.testing.expect(one.claim());
        try std.testing.expectEqual(@as(?bool, true), observer.claimed());
        {
            const two = session.open(1) orelse return error.NoClaim;
            defer two.close();
            try std.testing.expect(two.claim());
            try std.testing.expectEqual(@as(?bool, false), other_output.claimed());
            try std.testing.expectEqual(@as(?bool, false), other_compositor.claimed());
        }
        try std.testing.expectEqual(@as(?bool, true), observer.claimed());
    }
    try std.testing.expectEqual(@as(?bool, false), observer.claimed());
    try std.testing.expect((try posix.fcntl(observer.fd, posix.F.GETFD, 0)) & posix.FD_CLOEXEC != 0);
}

test "file identity rejects symlinks, directories, and lock inode replacement" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session = Session{ .dir = tmp.dir.fd, .socket = .{ .dev = 2, .ino = 3 } };
    var buf: [80]u8 = undefined;
    const name = session.name(&buf, 1);
    try tmp.dir.symLink("missing-target", name, .{});
    try std.testing.expectEqual(null, session.open(1));
    try tmp.dir.deleteFile(name);
    try tmp.dir.makeDir(name);
    try std.testing.expectEqual(null, session.open(1));
    try tmp.dir.deleteDir(name);

    const observer = session.open(1) orelse return error.NoObserver;
    defer observer.close();
    try tmp.dir.deleteFile(name);
    const new_file = session.open(1) orelse return error.NoClaim;
    defer new_file.close();
    try std.testing.expect(new_file.claim());
    try std.testing.expectEqual(null, observer.claimed());
}

test "relative and absolute socket spellings share an endpoint; replacement is not accepted" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try posix.mkdirat(tmp.dir.fd, "runtime", 0o700);
    var runtime_buf: [100]u8 = undefined;
    const runtime = try std.fmt.bufPrint(&runtime_buf, "/proc/self/fd/{d}/runtime", .{tmp.dir.fd});
    const dir = openRuntime(runtime) orelse return error.NoRuntime;
    defer posix.close(dir);
    var path_buf: [100]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/wl", .{runtime});
    const server = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    defer posix.close(server);
    const addr = try std.net.Address.initUnix(path);
    try posix.bind(server, &addr.any, addr.getOsSockLen());
    try posix.listen(server, 1);
    const from_relative = Session{ .dir = dir, .socket = SocketIdentity.at(dir, "wl") orelse return error.NoIdentity };
    const from_absolute = Session{ .dir = dir, .socket = SocketIdentity.at(dir, path) orelse return error.NoIdentity };
    try std.testing.expectEqual(from_absolute.socket, from_relative.socket);
    const client = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    defer posix.close(client);
    try posix.connect(client, &addr.any, addr.getOsSockLen());
    try std.testing.expect(from_relative.matchesPeer(client));

    try posix.unlinkat(dir, "wl", 0);
    try std.testing.expect(!from_relative.matchesPeer(client));
    const replacement = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    defer posix.close(replacement);
    try posix.bind(replacement, &addr.any, addr.getOsSockLen());
    try std.testing.expect(!from_relative.matchesPeer(client));
    try posix.fchmod(dir, 0o755);
    try std.testing.expectEqual(null, openRuntime(runtime));
}

test "a claim allows the first frame and release forces one fresh frame" {
    var gate = Gate{};
    try std.testing.expect(gate.step(true, true) == .normal);
    try std.testing.expect(gate.step(true, false) == .pause);
    try std.testing.expect(gate.step(true, false) == .pause);
    try std.testing.expect(gate.step(false, false) == .refresh);
    try std.testing.expect(gate.step(false, false) == .normal);
}

pub const DismissGate = struct {
    const grace_ns = 500 * std.time.ns_per_ms;
    const motion_threshold = 8.0;
    const Point = struct { x: f64, y: f64 };
    pub const Event = union(enum) { press_or_scroll, motion: Point, release };

    origin: ?Point = null,
    grace_end_ms: ?u32 = null,

    pub fn anchor(self: *DismissGate, start_ms: u32) void {
        self.grace_end_ms = start_ms +% @as(u32, grace_ns / std.time.ns_per_ms);
    }

    pub fn handle(self: *DismissGate, elapsed_ns: u64, time_ms: u32, event: Event) bool {
        if (elapsed_ns < grace_ns) {
            // Wayland timestamps have an unspecified epoch. Anchor once using
            // the first event observed before the local grace period expires.
            if (self.grace_end_ms == null) {
                const remaining = std.math.divCeil(u64, grace_ns - elapsed_ns, std.time.ns_per_ms) catch unreachable;
                self.grace_end_ms = time_ms +% @as(u32, @intCast(remaining));
            }
            return false;
        }
        if (self.grace_end_ms) |end| {
            // A signed modular difference orders timestamps across u32 wrap.
            // Stop using it before half the timestamp range makes it ambiguous.
            if (elapsed_ns < grace_ns + (@as(u64, 1) << 31) * std.time.ns_per_ms) {
                if (@as(i32, @bitCast(time_ms -% end)) < 0) return false;
            } else self.grace_end_ms = null;
        }
        switch (event) {
            .press_or_scroll => return true,
            .release => return false,
            .motion => |point| {
                const origin = self.origin orelse {
                    self.origin = point;
                    return false;
                };
                const dx = point.x - origin.x;
                const dy = point.y - origin.y;
                return dx * dx + dy * dy > motion_threshold * motion_threshold;
            },
        }
    }
};

test "screensaver dismissal ignores startup input and measures cumulative logical motion" {
    var gate: DismissGate = .{};
    const grace = DismissGate.grace_ns;
    try std.testing.expect(!gate.handle(grace - 1, 99, .press_or_scroll));
    try std.testing.expect(!gate.handle(grace - 1, 99, .{ .motion = .{ .x = 1, .y = 1 } }));
    try std.testing.expect(gate.origin == null);
    try std.testing.expect(!gate.handle(grace, 100, .{ .motion = .{ .x = 100, .y = 40 } }));
    try std.testing.expect(!gate.handle(grace + 1, 101, .{ .motion = .{ .x = 105, .y = 40 } }));
    try std.testing.expect(!gate.handle(grace + 2, 102, .{ .motion = .{ .x = 108, .y = 40 } }));
    try std.testing.expect(gate.handle(grace + 3, 103, .{ .motion = .{ .x = 108, .y = 41 } }));
    try std.testing.expect(gate.handle(grace, 100, .press_or_scroll));
}

test "screensaver ignores queued grace events after dispatch resumes across timestamp wrap" {
    var gate: DismissGate = .{};
    const ms = std.time.ns_per_ms;
    const stamp: u32 = std.math.maxInt(u32) - 49;
    try std.testing.expect(!gate.handle(400 * ms, stamp, .release));
    try std.testing.expectEqual(@as(?u32, 50), gate.grace_end_ms);
    try std.testing.expect(!gate.handle(750 * ms, stamp +% 80, .press_or_scroll));
    try std.testing.expect(!gate.handle(751 * ms, 49, .{ .motion = .{ .x = 99, .y = 99 } }));
    try std.testing.expect(gate.origin == null);
    try std.testing.expect(gate.handle(752 * ms, 50, .press_or_scroll));

    var no_anchor: DismissGate = .{};
    try std.testing.expect(no_anchor.handle(750 * ms, 0, .press_or_scroll));
}
