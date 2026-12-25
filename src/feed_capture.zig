// SPDX-License-Identifier: GPL-3.0-only
//! Optional Wayland back-buffer capture. All operations here report failures
//! rather than using zgl's assert-on-GL-error wrappers.
const std = @import("std");
const gl = @import("zgl").binding;
const feed = @import("feed.zig");

const width = feed.default_width;
const height = feed.default_height;

pub const Capture = struct {
    allocator: std.mem.Allocator,
    writer: feed.Writer,
    fbo: gl.GLuint,
    color: gl.GLuint,
    pixels: []u8,

    pub fn init(allocator: std.mem.Allocator, path: []const u8, output: []const u8) !Capture {
        var writer = try feed.Writer.init(path, output, width, height);
        errdefer writer.deinit();
        const pixels = try allocator.alloc(u8, width * height * 4);
        errdefer allocator.free(pixels);

        var fbo: gl.GLuint = 0;
        var color: gl.GLuint = 0;
        errdefer {
            gl.deleteFramebuffers(1, &fbo);
            gl.deleteRenderbuffers(1, &color);
        }
        var renderbuffer: gl.GLint = 0;
        gl.getIntegerv(gl.RENDERBUFFER_BINDING, &renderbuffer);
        gl.genRenderbuffers(1, &color);
        gl.genFramebuffers(1, &fbo);
        if (color != 0 and fbo != 0) {
            gl.bindRenderbuffer(gl.RENDERBUFFER, color);
            gl.renderbufferStorage(gl.RENDERBUFFER, gl.RGBA8, width, height);
            gl.bindRenderbuffer(gl.RENDERBUFFER, @bitCast(renderbuffer));
            gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, fbo);
            gl.framebufferRenderbuffer(gl.DRAW_FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.RENDERBUFFER, color);
        }
        const complete = fbo != 0 and color != 0 and gl.checkFramebufferStatus(gl.DRAW_FRAMEBUFFER) == gl.FRAMEBUFFER_COMPLETE;
        gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, 0);
        try checkGl();
        if (!complete) return error.FeedFramebufferIncomplete;

        return .{ .allocator = allocator, .writer = writer, .fbo = fbo, .color = color, .pixels = pixels };
    }

    // The Wayland renderer finishes with the default framebuffer bound, no
    // scissor or pixel-pack buffer, and default pack parameters (RGBA rows are
    // multiples of four bytes). Restore both framebuffer bindings afterwards.
    pub fn readBack(self: *Capture, src_width: u32, src_height: u32) !void {
        gl.bindFramebuffer(gl.READ_FRAMEBUFFER, 0);
        gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, self.fbo);
        // Reverse the destination Y axis in the blit: glReadPixels then
        // returns the presentation's top row first, as required by Sitka.
        gl.blitFramebuffer(0, 0, @intCast(src_width), @intCast(src_height), 0, height, width, 0, gl.COLOR_BUFFER_BIT, gl.LINEAR);
        gl.bindFramebuffer(gl.READ_FRAMEBUFFER, self.fbo);
        gl.readPixels(0, 0, width, height, gl.RGBA, gl.UNSIGNED_BYTE, self.pixels.ptr);
        gl.bindFramebuffer(gl.FRAMEBUFFER, 0);
        try checkGl();
    }

    pub fn publishAfterSwap(self: *Capture) !void {
        // The EGL presentation buffer is premultiplied. Sitka uploads
        // straight alpha and Qt premultiplies it again for compositing.
        feed.unpremultiply(self.pixels);
        try self.writer.publish(self.pixels);
    }

    pub fn deinitCurrent(self: *Capture) void {
        gl.deleteFramebuffers(1, &self.fbo);
        gl.deleteRenderbuffers(1, &self.color);
        self.freeStorage();
    }

    pub fn freeStorage(self: *Capture) void {
        self.writer.deinit();
        self.allocator.free(self.pixels);
    }
};

fn checkGl() !void {
    if (gl.getError() == gl.NO_ERROR) return;
    // Don't leave optional capture errors queued for the next shader draw.
    while (gl.getError() != gl.NO_ERROR) {}
    return error.FeedOpenGlFailed;
}
