// SPDX-License-Identifier: GPL-3.0-only
//! Native Xlib/RandR windows. Only this backend owns X11 or platform EGL state.
const std = @import("std");
const gl = @import("zgl");
const audio = @import("audio.zig");
const beat_clock = @import("beat_clock.zig");
const managed = @import("managed.zig");
const ManagedSet = @import("managed_set.zig").ManagedSet;
const Targets = @import("managed_set.zig").Targets;
const shader = @import("shader.zig");
const Size = shader.Resolution;
const pipeline = @import("pipeline.zig");
const RenderTarget = @import("postprocess.zig").RenderTarget;
const PostProcessConfig = @import("pipeline_config.zig").PostProcessConfig;
const Hud = @import("overlay.zig").Hud;
const screensaver = @import("screensaver.zig");
const Allocator = std.mem.Allocator;
const x = @cImport({
    @cInclude("X11/Xlib.h");
    @cInclude("X11/Xutil.h");
    @cInclude("X11/Xatom.h");
    @cInclude("X11/extensions/Xrandr.h");
    @cInclude("X11/extensions/shape.h");
    @cInclude("EGL/egl.h");
    @cInclude("EGL/eglext.h");
});

// Xlib's handler is process-wide. Scope it to the one display owned by this
// backend, and restore the old handler after draining requests on close.
// Only the render thread uses Xlib; the audio supervisor never touches it.
var error_display: ?*x.Display = null;
var previous_handler: x.XErrorHandler = null;
var pending_error: ?x.XErrorEvent = null;

fn recordError(display: ?*x.Display, event: [*c]x.XErrorEvent) callconv(.c) c_int {
    if (display != error_display) {
        return if (previous_handler) |handler| handler(display, event) else 0;
    }
    if (pending_error == null) pending_error = event[0];
    return 0;
}

fn takeError() ?x.XErrorEvent {
    const event = pending_error;
    pending_error = null;
    return event;
}

fn proc(_: void, name: [:0]const u8) ?gl.binding.FunctionPointer {
    return x.eglGetProcAddress(name);
}

const Geometry = struct { x: c_int, y: c_int, size: Size };
const Output = struct {
    name: []const u8,
    connector: x.RROutput,
    crtc: x.RRCrtc,
    geometry: Geometry,
    hz: u32,
};

const Host = struct { id: x.Window, attrs: x.XWindowAttributes };
const Visual = struct { config: x.EGLConfig, info: x.XVisualInfo };

pub const Connection = struct {
    display: *x.Display,
    root: x.Window,
    screen: c_int,
    randr_event: c_int,
    host: ?Host,
    egl: x.EGLDisplay,

    pub fn open(window: ?u32) !Connection {
        const display = x.XOpenDisplay(null) orelse return error.CannotOpenDisplay;
        std.debug.assert(error_display == null);
        error_display = display;
        previous_handler = x.XSetErrorHandler(recordError);
        errdefer closeX(display);

        var screen = x.XDefaultScreen(display);
        var host: ?Host = null;
        if (window) |id| {
            // Subscribe before reading size so a concurrent resize cannot be
            // lost between the initial geometry query and event selection.
            _ = x.XSelectInput(display, id, x.StructureNotifyMask);
            var attrs: x.XWindowAttributes = undefined;
            const valid = x.XGetWindowAttributes(display, id, &attrs);
            _ = x.XSync(display, x.False);
            if (takeError() != null or valid == 0 or attrs.class != x.InputOutput) return error.InvalidHostWindow;
            screen = x.XScreenNumberOfScreen(attrs.screen);
            host = .{ .id = id, .attrs = attrs };
        }
        const root = x.XRootWindow(display, screen);
        var rr_event: c_int = 0;
        var rr_error: c_int = 0;
        var major: c_int = 0;
        var minor: c_int = 0;
        if (x.XRRQueryExtension(display, &rr_event, &rr_error) == 0 or
            x.XRRQueryVersion(display, &major, &minor) == 0 or !versionAtLeast(major, minor, 1, 3)) return error.RandR13Required;
        if (x.XShapeQueryVersion(display, &major, &minor) == 0 or !versionAtLeast(major, minor, 1, 1)) return error.Shape11Required;
        x.XRRSelectInput(display, root, x.RRScreenChangeNotifyMask | x.RRCrtcChangeNotifyMask | x.RROutputChangeNotifyMask);

        const egl = x.eglGetPlatformDisplay(x.EGL_PLATFORM_X11_KHR, display, &[_]x.EGLAttrib{ x.EGL_PLATFORM_X11_SCREEN_KHR, screen, x.EGL_NONE }) orelse return error.NoX11EglDisplay;
        if (x.eglInitialize(egl, null, null) == x.EGL_FALSE) return error.EglInitialize;
        errdefer _ = x.eglTerminate(egl);
        if (x.eglBindAPI(x.EGL_OPENGL_API) == x.EGL_FALSE) return error.DesktopGLUnavailable;
        return .{ .display = display, .screen = screen, .root = root, .randr_event = rr_event, .host = host, .egl = egl };
    }

    pub fn close(self: *Connection) void {
        _ = x.eglTerminate(self.egl);
        closeX(self.display);
    }

    fn closeX(display: *x.Display) void {
        _ = x.XSync(display, x.False);
        _ = x.XCloseDisplay(display);
        _ = x.XSetErrorHandler(previous_handler);
        error_display = null;
        previous_handler = null;
        pending_error = null;
    }

    fn sync(self: *const Connection) void {
        _ = x.XSync(self.display, x.False);
    }

    fn atom(self: *const Connection, name: [:0]const u8) x.Atom {
        return x.XInternAtom(self.display, name, x.False);
    }

    fn discover(self: *const Connection, allocator: Allocator) ![]Output {
        const rr = x.XRRGetScreenResourcesCurrent(self.display, self.root) orelse return error.RandRResourcesUnavailable;
        defer x.XRRFreeScreenResources(rr);
        var found: std.ArrayListUnmanaged(Output) = .empty;
        errdefer {
            for (found.items) |out| allocator.free(out.name);
            found.deinit(allocator);
        }
        for (rr.*.outputs[0..@intCast(rr.*.noutput)]) |id| {
            const info = x.XRRGetOutputInfo(self.display, rr, id) orelse continue;
            defer x.XRRFreeOutputInfo(info);
            if (info.*.connection != x.RR_Connected or info.*.crtc == x.None or info.*.nameLen <= 0) continue;
            const crtc = x.XRRGetCrtcInfo(self.display, rr, info.*.crtc) orelse continue;
            defer x.XRRFreeCrtcInfo(crtc);
            if (crtc.*.mode == x.None or crtc.*.width == 0 or crtc.*.height == 0) continue;
            const name = try allocator.dupe(u8, info.*.name[0..@intCast(info.*.nameLen)]);
            errdefer allocator.free(name);
            const hz = for (rr.*.modes[0..@intCast(rr.*.nmode)]) |m| {
                if (m.id == crtc.*.mode) break refresh(m.dotClock, m.hTotal, m.vTotal, m.modeFlags);
            } else 60;
            try found.append(allocator, .{
                .name = name,
                .connector = id,
                .crtc = info.*.crtc,
                .geometry = .{ .x = crtc.*.x, .y = crtc.*.y, .size = .{ .width = crtc.*.width, .height = crtc.*.height } },
                .hz = hz,
            });
        }
        return found.toOwnedSlice(allocator);
    }

    fn visual(self: *const Connection, allocator: Allocator) !Visual {
        const attribs = [_]x.EGLint{
            x.EGL_SURFACE_TYPE, x.EGL_WINDOW_BIT, x.EGL_RENDERABLE_TYPE, x.EGL_OPENGL_BIT,
            x.EGL_RED_SIZE,     8,                x.EGL_GREEN_SIZE,      8,
            x.EGL_BLUE_SIZE,    8,                x.EGL_SAMPLE_BUFFERS,  0,
            x.EGL_NONE,
        };
        var count: x.EGLint = 0;
        if (x.eglChooseConfig(self.egl, &attribs, null, 0, &count) == x.EGL_FALSE or count <= 0) return error.NoWindowEglConfig;
        const configs = try allocator.alloc(x.EGLConfig, @intCast(count));
        defer allocator.free(configs);
        if (x.eglChooseConfig(self.egl, &attribs, configs.ptr, count, &count) == x.EGL_FALSE) return error.NoWindowEglConfig;
        const host_id = if (self.host) |h| x.XVisualIDFromVisual(h.attrs.visual) else 0;
        const default_visual = x.XDefaultVisual(self.display, self.screen);
        var first: ?Visual = null;
        var first_default: ?Visual = null;
        for (configs[0..@intCast(count)]) |config| {
            // eglChooseConfig's value is a minimum, not an exact match.
            var samples: x.EGLint = 0;
            if (x.eglGetConfigAttrib(self.egl, config, x.EGL_SAMPLE_BUFFERS, &samples) == x.EGL_FALSE or samples != 0) continue;
            var id: x.EGLint = 0;
            if (x.eglGetConfigAttrib(self.egl, config, x.EGL_NATIVE_VISUAL_ID, &id) == x.EGL_FALSE or id == 0) continue;
            const visual_id: x.VisualID = @as(u32, @bitCast(id));
            if (host_id != 0 and visual_id != host_id) continue;
            var query = std.mem.zeroes(x.XVisualInfo);
            query.visualid = visual_id;
            query.screen = self.screen;
            var n: c_int = 0;
            const matches = x.XGetVisualInfo(self.display, x.VisualIDMask | x.VisualScreenMask, &query, &n) orelse continue;
            defer _ = x.XFree(matches);
            if (n == 0 or matches[0].class != x.TrueColor) continue;
            const candidate = Visual{ .config = config, .info = matches[0] };
            var alpha: x.EGLint = 0;
            _ = x.eglGetConfigAttrib(self.egl, config, x.EGL_ALPHA_SIZE, &alpha);
            // Prefer an alpha-capable ARGB visual for compositing WMs.
            if (host_id != 0 or (matches[0].depth == 32 and alpha >= 8)) return candidate;
            if (first == null) first = candidate;
            if (first_default == null and matches[0].visual == default_visual) first_default = candidate;
        }
        return first_default orelse first orelse error.NoMatchingEglVisual;
    }

    fn setDesktop(self: *const Connection, id: x.Window) void {
        const kind = [_]x.Atom{self.atom("_NET_WM_WINDOW_TYPE_DESKTOP")};
        const states = [_]x.Atom{
            self.atom("_NET_WM_STATE_BELOW"),
            self.atom("_NET_WM_STATE_STICKY"),
            self.atom("_NET_WM_STATE_SKIP_TASKBAR"),
            self.atom("_NET_WM_STATE_SKIP_PAGER"),
        };
        const desktops = [_]c_ulong{0xffffffff};
        _ = x.XChangeProperty(self.display, id, self.atom("_NET_WM_WINDOW_TYPE"), x.XA_ATOM, 32, x.PropModeReplace, @ptrCast(&kind), kind.len);
        _ = x.XChangeProperty(self.display, id, self.atom("_NET_WM_STATE"), x.XA_ATOM, 32, x.PropModeReplace, @ptrCast(&states), states.len);
        _ = x.XChangeProperty(self.display, id, self.atom("_NET_WM_DESKTOP"), x.XA_CARDINAL, 32, x.PropModeReplace, @ptrCast(&desktops), desktops.len);
        var class = x.XClassHint{ .res_name = @constCast("papertoy"), .res_class = @constCast("papertoy") };
        _ = x.XSetClassHint(self.display, id, &class);
        x.XShapeCombineRectangles(self.display, id, x.ShapeInput, 0, 0, null, 0, x.ShapeSet, x.Unsorted);
    }
};

fn versionAtLeast(major: c_int, minor: c_int, min_major: c_int, min_minor: c_int) bool {
    return major > min_major or (major == min_major and minor >= min_minor);
}

fn refresh(clock: c_ulong, htotal: c_uint, vtotal: c_uint, flags: c_ulong) u32 {
    if (clock == 0 or htotal == 0 or vtotal == 0) return 60;
    const scaled = @as(u128, clock) * @as(u128, if (flags & x.RR_Interlace != 0) 2 else 1);
    const total = @as(u128, htotal) * vtotal * @as(u128, if (flags & x.RR_DoubleScan != 0) 2 else 1);
    return @intCast(std.math.clamp((scaled + total / 2) / total, 1, std.math.maxInt(u32)));
}

const RenderOptions = struct {
    absolute: ?Size,
    scale: ?f64,
    cap: ?u32,

    fn from(config: anytype) RenderOptions {
        return .{
            .absolute = if (config.resolution) |resolution| .{ .width = resolution.width, .height = resolution.height } else null,
            .scale = config.render_scale,
            .cap = config.frame_rate,
        };
    }

    fn size(self: RenderOptions, native: Size) Size {
        if (self.absolute) |absolute| return absolute;
        if (self.scale) |scale| return .{
            .width = pipeline.renderDimension(native.width, scale),
            .height = pipeline.renderDimension(native.height, scale),
        };
        return native;
    }
};

fn needsPresentationTarget(render: Size, native: Size) bool {
    return !std.meta.eql(render, native);
}

const Paper = struct {
    allocator: Allocator,
    connection: *Connection,
    window: x.Window,
    colormap: x.Colormap,
    owned: bool,
    destroyed: bool = false,
    mapped: bool,
    refresh_host: bool = false,
    connector: x.RROutput,
    geometry: Geometry,
    native: Size,
    options: RenderOptions,
    render_limit: u32,
    hz: u32,
    context: x.EGLContext,
    surface: x.EGLSurface,
    attributes: shader.GlobalAttributes,
    pipeline: pipeline.PipelineRunner,
    spare: ?*shader.Shader = null,
    spare_runner: ?pipeline.PipelineRunner = null,
    hud: ?Hud = null,
    clock_status: beat_clock.ClockStatus = .{},
    presentation: ?RenderTarget = null,
    // A prepared trial either shares the active target (same size), or owns
    // a separate target. A null replacement means drawing directly to EGL.
    spare_presentation: union(enum) { reuse, replace: ?RenderTarget } = .reuse,
    redraw: bool = true,
    presented: bool = false,
    suspended: bool = false,
    deadline: u64 = 0,

    fn create(allocator: Allocator, conn: *Connection, out: Output, options: RenderOptions, settings: anytype) !*Paper {
        const self = try allocator.create(Paper);
        errdefer allocator.destroy(self);
        const display = conn.display;
        const visual = try conn.visual(allocator);
        const geom = out.geometry;
        var colormap: x.Colormap = x.None;
        var window: x.Window = undefined;
        const owned = conn.host == null;
        if (conn.host) |host| {
            window = host.id;
        } else {
            colormap = x.XCreateColormap(display, conn.root, visual.info.visual, x.AllocNone);
            var attrs = std.mem.zeroes(x.XSetWindowAttributes);
            attrs.colormap = colormap;
            attrs.override_redirect = @intFromBool(settings.claim_overlay);
            attrs.event_mask = x.StructureNotifyMask | x.ExposureMask;
            if (settings.claim_overlay) attrs.event_mask |= x.KeyPressMask | x.ButtonPressMask | x.PointerMotionMask;
            if (settings.dismiss_on_input) attrs.event_mask |= x.PropertyChangeMask;
            window = x.XCreateWindow(display, conn.root, geom.x, geom.y, geom.size.width, geom.size.height, 0, visual.info.depth, x.InputOutput, visual.info.visual, x.CWBackPixel | x.CWBorderPixel | x.CWColormap | x.CWOverrideRedirect | x.CWEventMask, &attrs);
            _ = x.XStoreName(display, window, "papertoy");
            if (!settings.claim_overlay) conn.setDesktop(window);
        }
        errdefer if (owned) {
            _ = x.XDestroyWindow(display, window);
            _ = x.XFreeColormap(display, colormap);
        };
        conn.sync();
        if (takeError() != null) return if (owned) error.CreateXWindow else error.HostWindowGone;

        const context = x.eglCreateContext(conn.egl, visual.config, null, &[_]x.EGLint{
            x.EGL_CONTEXT_MAJOR_VERSION,       3,                                     x.EGL_CONTEXT_MINOR_VERSION, 3,
            x.EGL_CONTEXT_OPENGL_PROFILE_MASK, x.EGL_CONTEXT_OPENGL_CORE_PROFILE_BIT, x.EGL_NONE,
        }) orelse return error.NoCoreContext;
        errdefer _ = x.eglDestroyContext(conn.egl, context);
        // EGL_PLATFORM_X11 takes a pointer to Window, not a cast of the XID.
        const surface = x.eglCreatePlatformWindowSurface(conn.egl, visual.config, &window, null) orelse return error.NoX11EglSurface;
        errdefer _ = x.eglDestroySurface(conn.egl, surface);
        if (x.eglMakeCurrent(conn.egl, surface, surface, context) == x.EGL_FALSE) return error.MakeCurrentFailed;
        errdefer _ = x.eglMakeCurrent(conn.egl, null, null, null);
        try gl.loadExtensions({}, proc);
        _ = x.eglSwapInterval(conn.egl, 0); // The X11 scheduler paces every drawable independently.

        const size = options.size(geom.size);
        // Every scaled frame needs a real GL texture. Validate before passing
        // dimensions to any GL call (which takes signed 32-bit sizes).
        const render_limit: u32 = @intCast(@max(0, gl.getInteger(.max_texture_size)));
        try checkRenderSize(size, render_limit);
        var presentation: ?RenderTarget = if (needsPresentationTarget(size, geom.size)) try .init(size) else null;
        errdefer if (presentation) |*stage| stage.deinit();
        const attributes = shader.GlobalAttributes.init();
        attributes.bind();
        var configured = try pipeline.PipelineConfig.withPostprocessPasses(settings.source, size, options.cap orelse out.hz, settings.time_modulation, settings.visual_modulation, settings.passes);
        configured.passes[0].channels = settings.channels;
        configured.common_source = settings.common_source;
        configured.buffers = settings.buffers;
        var runner = try pipeline.PipelineRunner.create(allocator, configured, settings.opacity, settings.gain);
        errdefer runner.destroy(allocator);
        self.* = .{
            .allocator = allocator,
            .connection = conn,
            .window = window,
            .colormap = colormap,
            .owned = owned,
            .mapped = if (conn.host) |host| host.attrs.map_state != x.IsUnmapped else true,
            .connector = out.connector,
            .geometry = geom,
            .native = geom.size,
            .options = options,
            .render_limit = render_limit,
            .hz = out.hz,
            .context = context,
            .surface = surface,
            .attributes = attributes,
            .pipeline = runner,
            .hud = if (settings.audio_overlay) try .init() else null,
            .presentation = presentation,
        };
        if (owned) {
            if (settings.claim_overlay) {
                _ = x.XMapRaised(display, window);
            } else {
                _ = x.XMapWindow(display, window);
                _ = x.XLowerWindow(display, window);
            }
        }
        std.log.info("Rendering on X11 output: {s} (resolution: {}x{}, drawable: {}x{}, frame-rate: {})", .{
            out.name, size.width, size.height, geom.size.width, geom.size.height, options.cap orelse out.hz,
        });
        return self;
    }

    fn deinit(self: *Paper) void {
        const conn = self.connection;
        self.pipeline.freeStorage(self.allocator);
        if (self.spare) |spare| self.allocator.destroy(spare);
        if (self.spare_runner) |*runner| runner.freeStorage(self.allocator);
        // The host can disappear asynchronously; release GL objects with the
        // unshared context rather than binding the potentially dead drawable.
        if (x.eglGetCurrentContext() == self.context) _ = x.eglMakeCurrent(conn.egl, null, null, null);
        _ = x.eglDestroySurface(conn.egl, self.surface);
        _ = x.eglDestroyContext(conn.egl, self.context);
        if (self.owned) {
            if (!self.destroyed) _ = x.XDestroyWindow(conn.display, self.window);
            _ = x.XFreeColormap(conn.display, self.colormap);
        }
        self.allocator.destroy(self);
    }

    pub fn makeCurrent(self: *Paper) !void {
        if (self.destroyed or x.eglMakeCurrent(self.connection.egl, self.surface, self.surface, self.context) == x.EGL_FALSE)
            return error.MakeCurrentFailed;
    }

    pub fn applyConfiguration(self: *Paper) !bool {
        // X11 has no configure acknowledgement. The event pump has already
        // installed the latest drawable size before admitting control.
        const size = self.renderSize();
        return !std.meta.eql(size, self.pipeline.base_pass.resolution);
    }

    pub fn resizeSuspended(self: *const Paper) bool {
        return self.suspended;
    }

    pub fn renderSize(self: *const Paper) Size {
        return self.options.size(self.native);
    }

    pub fn preparePresentation(self: *Paper, size: Size) !void {
        std.debug.assert(self.spare_presentation == .reuse);
        checkRenderSize(size, self.render_limit) catch return error.PresentationResourceLimit;
        if (needsPresentationTarget(size, self.native)) {
            if (self.presentation) |current| if (std.meta.eql(current.resolution, size)) return;
            const stage = RenderTarget.init(size) catch return error.PresentationResourceLimit;
            self.spare_presentation = .{ .replace = stage };
        } else if (self.presentation != null) {
            self.spare_presentation = .{ .replace = null };
        }
    }

    pub fn discardPresentation(self: *Paper) !void {
        if (self.spare_presentation == .replace) {
            if (self.spare_presentation.replace) |*stage| {
                try self.makeCurrent();
                stage.deinit();
            }
        }
        self.spare_presentation = .reuse;
    }

    pub fn exchange(self: *Paper) void {
        if (self.spare_presentation == .replace) std.mem.swap(?RenderTarget, &self.presentation, &self.spare_presentation.replace);
        if (self.spare_runner) |*runner| {
            std.mem.swap(pipeline.PipelineRunner, &self.pipeline, runner);
        } else {
            std.mem.swap(*shader.Shader, &self.pipeline.base_pass, &self.spare.?);
            self.pipeline.base_pass.resolution = self.spare.?.resolution;
        }
        self.suspended = if (self.pipeline.graph) |graph| graph.invalid else false;
    }

    pub fn drawFrame(self: *Paper, snapshot: audio.Snapshot, image: *const audio.TextureSnapshot) !void {
        try self.makeCurrent();
        self.resizeRunner() catch |err| {
            self.suspended = true;
            self.redraw = false;
            std.log.warn("suspending X11 wallpaper resize: {s}", .{@errorName(err)});
            return error.ResizeSuspended;
        };
        self.suspended = false;
        try self.drawPrepared(snapshot, image);
    }

    fn resizeRunner(self: *Paper) !void {
        const size = self.renderSize();
        try checkRenderSize(size, self.render_limit);
        try self.updatePresentation(size);
        try self.pipeline.resize(size);
    }

    fn updatePresentation(self: *Paper, size: Size) !void {
        if (needsPresentationTarget(size, self.native)) {
            if (self.presentation) |*target_fb| {
                _ = try target_fb.resize(size);
            } else self.presentation = try .init(size);
        } else if (self.presentation) |*target_fb| {
            target_fb.deinit();
            self.presentation = null;
        }
    }

    pub fn drawConfigured(self: *Paper, snapshot: audio.Snapshot, image: *const audio.TextureSnapshot) !void {
        try self.updatePresentation(self.pipeline.base_pass.resolution);
        try self.drawPrepared(snapshot, image);
    }

    pub fn drawApplied(self: *Paper, snapshot: audio.Snapshot, image: *const audio.TextureSnapshot) !void {
        try self.makeCurrent();
        try self.drawPrepared(snapshot, image);
    }

    fn drawPrepared(self: *Paper, snapshot: audio.Snapshot, image: *const audio.TextureSnapshot) !void {
        const size = self.pipeline.base_pass.resolution;
        std.debug.assert((self.presentation != null) == needsPresentationTarget(size, self.native));
        if (self.presentation) |stage| std.debug.assert(std.meta.eql(stage.resolution, size));
        self.pipeline.base_pass.frame_rate = self.options.cap orelse self.hz;
        self.attributes.bind();
        const frame = try self.pipeline.base_pass.beginFrame(snapshot, image);
        const fb: gl.Framebuffer = if (self.presentation) |stage| stage.framebuffer else .invalid;
        try self.pipeline.renderToDestination(frame, .{ .framebuffer = fb, .mode = .presentation });
        if (self.hud) |*hud| hud.render(snapshot, self.clock_status, size, self.pipeline.gain);
        if (self.presentation != null) {
            gl.bindFramebuffer(fb, .read_buffer);
            gl.bindFramebuffer(.invalid, .draw_buffer);
            gl.blitFramebuffer(0, 0, size.width, size.height, 0, 0, self.native.width, self.native.height, .{ .color = true }, .linear);
            gl.bindFramebuffer(.invalid, .buffer);
        }
        if (x.eglSwapBuffers(self.connection.egl, self.surface) == x.EGL_FALSE) return error.SwapBuffersFailed;
        self.presented = true;
        self.redraw = false;
    }
};

fn checkRenderSize(size: Size, limit: u32) !void {
    if (@max(size.width, size.height) > limit) return error.X11RenderSizeTooLarge;
}

fn freeOutputs(allocator: Allocator, outputs: []Output) void {
    for (outputs) |out| allocator.free(out.name);
    allocator.free(outputs);
}

const Drawable = struct { output: Output, options: RenderOptions };

fn computeDrawables(allocator: Allocator, desired: *std.ArrayListUnmanaged(Drawable), outputs: []const Output, policy: anytype, pins: []const usize) !void {
    try desired.ensureTotalCapacity(allocator, outputs.len);
    desired.clearRetainingCapacity();
    // Filter connectors first, then group by CRTC. The first selected
    // connector in RandR's order supplies the clone group's render options.
    for (outputs) |out| {
        const config = policy.configFor(out.name) orelse continue;
        if (pins.len != 0 and std.mem.indexOfScalar(usize, pins, out.connector) == null) continue;
        for (desired.items) |drawable| {
            if (drawable.output.crtc == out.crtc) break;
        } else desired.appendAssumeCapacity(.{ .output = out, .options = RenderOptions.from(config) });
    }
}

fn findDrawable(desired: []const Drawable, connector: x.RROutput) ?Drawable {
    for (desired) |d| if (d.output.connector == connector) return d;
    return null;
}

fn findSelected(outputs: []const Output, connector: x.RROutput, policy: anytype) ?Output {
    for (outputs) |out| if (out.connector == connector and policy.configFor(out.name) != null) return out;
    return null;
}

fn snapshotConnectors(allocator: Allocator, targets: *Targets, outputs: []const Output, policy: anytype) !void {
    // Include cloned connectors: later CRTC reassignment doesn't prove
    // either connector survived, and a clone can split during a trial.
    std.debug.assert(targets.items.len == 0);
    try targets.ensureTotalCapacity(allocator, outputs.len);
    for (outputs) |out| if (policy.configFor(out.name) != null) targets.appendAssumeCapacity(out.connector);
}

fn connectorsLost(outputs: []const Output, pins: []const usize, policy: anytype) bool {
    for (pins) |connector| if (findSelected(outputs, connector, policy) == null) return true;
    for (outputs) |out| if (policy.configFor(out.name) != null) return false;
    return true;
}

const Events = struct {
    dirty: bool = false,
    dismissed: bool = false,
    timer: ?std.time.Timer = null,
    gate: screensaver.DismissGate = .{},

    fn drain(self: *Events, conn: *Connection, papers: []const *Paper) void {
        while (x.XPending(conn.display) > 0) {
            var event: x.XEvent = undefined;
            _ = x.XNextEvent(conn.display, &event);
            const kind = event.type;
            if (kind == conn.randr_event + x.RRScreenChangeNotify or kind == conn.randr_event + x.RRNotify) {
                if (kind == conn.randr_event + x.RRScreenChangeNotify) _ = x.XRRUpdateConfiguration(&event);
                self.dirty = true;
                continue;
            }
            switch (kind) {
                x.ConfigureNotify => {
                    const configure = event.xconfigure;
                    for (papers) |paper| if (paper.window == configure.window) {
                        const size: Size = .{ .width = @intCast(configure.width), .height = @intCast(configure.height) };
                        if (!std.meta.eql(size, paper.native)) {
                            paper.native = size;
                            paper.redraw = true;
                        }
                    };
                },
                x.DestroyNotify => {
                    for (papers) |paper| if (paper.window == event.xdestroywindow.window) {
                        paper.destroyed = true;
                    };
                },
                x.UnmapNotify => {
                    for (papers) |paper| if (!paper.owned and paper.window == event.xunmap.window) {
                        paper.mapped = false;
                        paper.refresh_host = false;
                    };
                },
                x.MapNotify => {
                    for (papers) |paper| if (!paper.owned and paper.window == event.xmap.window) {
                        paper.refresh_host = true;
                    };
                },
                x.Expose => {
                    for (papers) |paper| if (paper.window == event.xexpose.window) {
                        paper.redraw = true;
                    };
                },
                x.KeyPress, x.ButtonPress, x.MotionNotify => if (self.timer) |*timer| {
                    const stamp = switch (kind) {
                        x.KeyPress => event.xkey.time,
                        x.ButtonPress => event.xbutton.time,
                        else => event.xmotion.time,
                    };
                    self.dismissed = self.dismissed or self.gate.handle(timer.read(), @truncate(stamp), if (kind == x.MotionNotify) .{ .motion = .{
                        .x = @floatFromInt(event.xmotion.x_root),
                        .y = @floatFromInt(event.xmotion.y_root),
                    } } else .press_or_scroll);
                },
                else => {},
            }
        }
    }
};

fn Session(comptime Policy: type) type {
    return struct {
        const Self = @This();
        connection: *Connection,
        group: *ManagedSet,
        policy: Policy,
        outputs: []Output = &.{},
        desired: std.ArrayListUnmanaged(Drawable) = .empty,
        topology_generation: usize = 0,
        named_connector: ?x.RROutput = null,
        papers: std.ArrayListUnmanaged(*Paper) = .empty,
        events: Events = .{},
        keyboard_grabbed: bool = false,
        pointer_grabbed: bool = false,
        retry_grab_ns: u64 = 0,

        fn updateOutputs(self: *Self) !void {
            if (!self.events.dirty or self.connection.host != null) return;
            const current = try self.connection.discover(self.group.allocator);
            freeOutputs(self.group.allocator, self.outputs);
            self.outputs = current;
            self.events.dirty = false;
            self.topology_generation +%= 1;
        }

        fn anyLost(self: *const Self) bool {
            if (self.named_connector) |id| if (findSelected(self.outputs, id, self.policy) == null) return true;
            return connectorsLost(self.outputs, self.group.targets.items, self.policy);
        }

        pub fn snapshotTargets(self: *const Self, allocator: Allocator, targets: *Targets) !void {
            try snapshotConnectors(allocator, targets, self.outputs, self.policy);
        }

        // Shared managed code calls this before publishing a decision.
        pub fn lost(self: *Self) !bool {
            self.connection.sync();
            self.events.drain(self.connection, self.papers.items);
            try self.updateOutputs();
            if (self.anyLost()) return true;
            for (self.papers.items) |paper| {
                if (paper.destroyed and findSelected(self.outputs, paper.connector, self.policy) != null)
                    return error.ManagedWindowDestroyed;
            }
            if (takeError() != null) return error.X11RequestFailed;
            return false;
        }

        fn hostLost(self: *Self) bool {
            const host = self.connection.host orelse return false;
            self.connection.sync();
            self.events.drain(self.connection, self.papers.items);
            for (self.papers.items) |paper| if (paper.destroyed) return true;
            if (pending_error) |err| {
                if (err.error_code == x.BadWindow and err.resourceid == host.id) return true;
            }
            var attrs: x.XWindowAttributes = undefined;
            return x.XGetWindowAttributes(self.connection.display, host.id, &attrs) == 0;
        }

        fn syncPapers(self: *Self, settings: anytype, is_managed: bool) !void {
            const allocator = self.group.allocator;
            // The active trial owns resources in the existing contexts. Do
            // not initialize newly split windows with confirmed (old) state
            // or drop a parked runner before the decision. Connector loss
            // is still checked immediately, even for clones without a paper.
            if (self.group.trial != null) {
                for (self.papers.items) |paper| {
                    if (paper.destroyed) return error.ManagedWindowDestroyed;
                    const out = findSelected(self.outputs, paper.connector, self.policy) orelse unreachable;
                    self.updatePaper(paper, .{ .output = out, .options = RenderOptions.from(self.policy.configFor(out.name).?) });
                }
                return;
            }
            try computeDrawables(allocator, &self.desired, self.outputs, self.policy, self.group.targets.items);
            var i: usize = 0;
            while (i < self.papers.items.len) {
                const paper = self.papers.items[i];
                if (findDrawable(self.desired.items, paper.connector)) |want| {
                    if (paper.destroyed) {
                        if (is_managed) return error.ManagedWindowDestroyed;
                        self.papers.orderedRemove(i).deinit();
                        continue;
                    }
                    self.updatePaper(paper, want);
                    i += 1;
                } else self.papers.orderedRemove(i).deinit();
            }
            for (self.desired.items) |want| {
                for (self.papers.items) |paper| {
                    if (paper.connector == want.output.connector) break;
                } else {
                    try self.papers.ensureUnusedCapacity(allocator, 1);
                    self.papers.appendAssumeCapacity(try Paper.create(allocator, self.connection, want.output, want.options, settings));
                }
            }
        }

        fn updatePaper(self: *Self, paper: *Paper, want: Drawable) void {
            const out = want.output;
            paper.hz = out.hz;
            paper.options = want.options;
            if (!std.meta.eql(out.geometry, paper.geometry)) {
                const g = out.geometry;
                _ = x.XMoveResizeWindow(self.connection.display, paper.window, g.x, g.y, g.size.width, g.size.height);
                paper.geometry = g;
            }
        }

        fn grab(self: *Self) !void {
            if (self.papers.items.len == 0) {
                self.ungrab();
                self.events.timer = null;
                self.events.gate = .{};
                self.retry_grab_ns = 0;
                return;
            }
            if (self.keyboard_grabbed and self.pointer_grabbed) return;
            const display = self.connection.display;
            if (self.events.timer == null) {
                const win = self.papers.items[0].window;
                // A slow first draw or scheduler stall may leave grace-period
                // input queued. Anchor to X server time before grabbing.
                const atom = self.connection.atom("_PAPERTOY_INPUT_CLOCK");
                _ = x.XChangeProperty(display, win, atom, x.XA_INTEGER, 8, x.PropModeReplace, null, 0);
                self.connection.sync();
                var stamp: x.XEvent = undefined;
                while (x.XCheckTypedWindowEvent(display, win, x.PropertyNotify, &stamp) != 0) {
                    if (stamp.xproperty.atom == atom) {
                        self.events.gate.anchor(@truncate(stamp.xproperty.time));
                        break;
                    }
                }
                self.events.timer = try std.time.Timer.start();
            }
            const elapsed = self.events.timer.?.read();
            if (elapsed < self.retry_grab_ns) return;
            defer self.retry_grab_ns = elapsed + 100 * std.time.ns_per_ms;
            // Grab on the root so losing the first output does not drop input
            // on a screensaver that still covers another output.
            const root = self.connection.root;
            if (!self.keyboard_grabbed) self.keyboard_grabbed = x.XGrabKeyboard(display, root, x.False, x.GrabModeAsync, x.GrabModeAsync, x.CurrentTime) == x.GrabSuccess;
            if (!self.pointer_grabbed) self.pointer_grabbed = x.XGrabPointer(display, root, x.False, x.ButtonPressMask | x.PointerMotionMask, x.GrabModeAsync, x.GrabModeAsync, x.None, x.None, x.CurrentTime) == x.GrabSuccess;
            if (self.keyboard_grabbed and self.pointer_grabbed) {
                std.log.info("X11 screensaver input grabs active", .{});
            } else if (self.retry_grab_ns == 0) {
                std.log.warn("waiting for X11 screensaver input grabs", .{});
            }
        }

        fn ungrab(self: *Self) void {
            if (self.keyboard_grabbed) _ = x.XUngrabKeyboard(self.connection.display, x.CurrentTime);
            if (self.pointer_grabbed) _ = x.XUngrabPointer(self.connection.display, x.CurrentTime);
            self.keyboard_grabbed = false;
            self.pointer_grabbed = false;
        }

        fn deinit(self: *Self) void {
            self.ungrab();
            for (self.papers.items) |paper| paper.deinit();
            self.papers.deinit(self.group.allocator);
            self.desired.deinit(self.group.allocator);
            freeOutputs(self.group.allocator, self.outputs);
        }
    };
}

pub fn run(conn: *Connection, policy: anytype, initial: anytype, group: *ManagedSet, reader: *managed.Reader, meter: *managed.Meter, version: managed.Version, analyzer: *audio.AudioAnalyzer, clock_receiver: ?*beat_clock.Receiver, is_managed: bool, quiet: anytype, terminating: *const std.atomic.Value(bool), audio_debug: ?*const fn (*const audio.AudioAnalyzer, audio.Snapshot) void) !u8 {
    var session = Session(@TypeOf(policy)){ .connection = conn, .group = group, .policy = policy };
    defer session.deinit();
    var settings = initial;
    var recipe: [1]PostProcessConfig = undefined;
    group.configure(&settings, initial.source, &recipe, is_managed);
    if (conn.host) |host| {
        const out: Output = .{
            .name = "embedded window",
            .connector = 0,
            .crtc = 0,
            .hz = 60,
            .geometry = .{ .x = 0, .y = 0, .size = .{ .width = @intCast(host.attrs.width), .height = @intCast(host.attrs.height) } },
        };
        try session.papers.ensureUnusedCapacity(group.allocator, 1);
        const paper = Paper.create(group.allocator, conn, out, RenderOptions.from(policy.defaults), settings) catch |err| {
            if (session.hostLost()) return 0;
            return err;
        };
        session.papers.appendAssumeCapacity(paper);
    } else {
        session.events.dirty = true;
        try session.updateOutputs();
        for (policy.explicit) |config| {
            for (session.outputs) |out| {
                if (std.mem.eql(u8, config.id.?, out.name)) {
                    if (is_managed) session.named_connector = out.connector;
                    break;
                }
            } else {
                std.log.err("output with name '{s}' not found", .{config.id.?});
                for (session.outputs) |out| std.log.info("available X11 output: {s}", .{out.name});
                if (!is_managed) return 1;
                try managed.reply(version, 0, .waiting_for_output);
                return 3;
            }
        }
        if (is_managed) {
            try session.snapshotTargets(group.allocator, &group.targets);
            if (group.targets.items.len == 0) {
                try managed.reply(version, 0, .waiting_for_output);
                return 3;
            }
        }
    }

    var clock = try std.time.Timer.start();
    var next_debug: u64 = 0;
    var next_quiet: u64 = 0;
    while (!terminating.load(.monotonic)) {
        session.events.drain(conn, session.papers.items);
        if (session.events.dismissed) return 0;
        if (conn.host != null) {
            const paper = session.papers.items[0];
            if (paper.destroyed) return 0;
            if (paper.refresh_host) {
                var attrs: x.XWindowAttributes = undefined;
                if (x.XGetWindowAttributes(conn.display, paper.window, &attrs) == 0) return 0;
                paper.native = .{ .width = @intCast(attrs.width), .height = @intCast(attrs.height) };
                paper.mapped = attrs.map_state != x.IsUnmapped;
                paper.redraw = true;
                paper.refresh_host = false;
            }
        }
        try session.updateOutputs();
        if (is_managed and session.anyLost()) return managed.lostOutput(version);
        if (takeError()) |err| {
            if (conn.host != null and session.hostLost()) return 0;
            std.log.err("X11 error {} on resource 0x{x}, request {}.{}", .{ err.error_code, err.resourceid, err.request_code, err.minor_code });
            return error.X11RequestFailed;
        }
        const now = clock.read();
        if (quiet) |watch| if (now >= next_quiet) {
            if (watch.changed()) return 0;
            next_quiet = now + screensaver.recheck_ms * std.time.ns_per_ms;
        };

        if (conn.host == null) {
            group.configure(&settings, initial.source, &recipe, is_managed);
            session.syncPapers(settings, is_managed) catch |err| {
                if (is_managed and try session.lost()) return managed.lostOutput(version);
                return err;
            };
        }
        if (settings.dismiss_on_input) try session.grab();

        const audio_update = try beat_clock.updateAudioWithClock(clock_receiver, analyzer);
        const snapshot = audio_update.snapshot;
        if (audio_debug) |log| if (now >= next_debug) {
            log(analyzer, snapshot);
            next_debug = now + std.time.ns_per_s;
        };

        var next = now + screensaver.recheck_ms * std.time.ns_per_ms;
        var all_started = session.papers.items.len != 0;
        for (session.papers.items) |paper| {
            if (!paper.mapped) continue;
            if (paper.redraw or (!paper.suspended and now >= paper.deadline)) {
                paper.clock_status = audio_update.clock;
                const draw = if (group.paramsPending()) blk: {
                    paper.makeCurrent() catch |err| break :blk err;
                    break :blk paper.drawConfigured(snapshot, &analyzer.image);
                } else paper.drawFrame(snapshot, &analyzer.image);
                draw catch |err| {
                    if (err == error.ResizeSuspended) {
                        if (!group.ready or !paper.presented) all_started = false;
                        continue;
                    }
                    if (conn.host != null and session.hostLost()) return 0;
                    if (is_managed and try session.lost()) return managed.lostOutput(version);
                    return err;
                };
                paper.deadline = now + @max(1, std.time.ns_per_s / @as(u64, paper.options.cap orelse paper.hz));
            }
            // Even plain PT1 can prepare a complete replacement for a
            // suspended X11 runner. Never skip an output's first swap.
            if (!paper.presented or (paper.suspended and !group.ready)) all_started = false;
            if (!paper.suspended) next = @min(next, paper.deadline);
        }
        if (is_managed and !group.ready and all_started) {
            const generation = session.topology_generation;
            if (try session.lost()) return managed.lostOutput(version);
            if (generation != session.topology_generation) continue;
            try managed.reply(version, 0, reader.readyStatus());
            group.ready = true;
            group.targets.clearRetainingCapacity();
            // A fence can consume RandR events and discover a new drawable.
            // Join it before allowing a request against the all-displays set.
            continue;
        }

        const accept = !group.ready or group.trial != null or all_started;
        const timeout: i32 = @intCast(std.math.divCeil(u64, next -| clock.read(), std.time.ns_per_ms) catch unreachable);
        if (try waitForEvents(conn, timeout, if (is_managed) accept else null)) switch (try group.readControl(reader, meter, version, session.papers.items, analyzer, accept, &session)) {
            .eof => return 0,
            .lost => return managed.lostOutput(version),
            .keep => {},
        };
    }
    return 0;
}

fn waitForEvents(conn: *const Connection, timeout: i32, accept: ?bool) !bool {
    // XPending flushes requests and checks Xlib's own event queue before
    // polling the fd. Give configure/loss events precedence over control.
    if (x.XPending(conn.display) != 0 or pending_error != null) return false;
    var fds = [_]std.posix.pollfd{
        .{ .fd = x.XConnectionNumber(conn.display), .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = std.posix.STDIN_FILENO, .events = if (accept orelse false) std.posix.POLL.IN else 0, .revents = 0 },
    };
    _ = try std.posix.poll(fds[0..(if (accept == null) @as(usize, 1) else 2)], timeout);
    if (fds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL) != 0) return error.X11Disconnected;
    return fds[0].revents == 0 and fds[1].revents != 0;
}

test "RandR refresh handles unknown, interlaced and doublescan modes" {
    try std.testing.expectEqual(60, refresh(0, 0, 0, 0));
    try std.testing.expectEqual(60, refresh(148500000, 2200, 1125, 0));
    try std.testing.expectEqual(120, refresh(148500000, 2200, 1125, x.RR_Interlace));
    try std.testing.expectEqual(30, refresh(148500000, 2200, 1125, x.RR_DoubleScan));
    try std.testing.expect(versionAtLeast(1, 3, 1, 3));
    try std.testing.expect(!versionAtLeast(1, 2, 1, 3));
}

const TestPolicy = struct {
    name: ?[]const u8 = null,
    fn configFor(self: @This(), name: []const u8) ?struct { resolution: ?Size = null, render_scale: ?f64, frame_rate: ?u32 } {
        if (self.name) |selected| if (!std.mem.eql(u8, selected, name)) return null;
        const first = std.mem.eql(u8, "DP-1", name);
        return .{ .render_scale = if (first) 0.5 else null, .frame_rate = if (first) 5 else 10 };
    }
};

const test_primary: Output = .{ .name = "DP-1", .connector = 5, .crtc = 7, .geometry = .{ .x = 0, .y = 0, .size = .{ .width = 800, .height = 600 } }, .hz = 60 };
const test_secondary: Output = .{ .name = "DP-2", .connector = 6, .crtc = 8, .geometry = .{ .x = 800, .y = 12, .size = .{ .width = 640, .height = 480 } }, .hz = 75 };

test "RandR clone deduplication happens after filtering selected and pinned connectors" {
    const a = std.testing.allocator;
    var desired: std.ArrayListUnmanaged(Drawable) = .empty;
    defer desired.deinit(a);
    var clone = test_secondary;
    clone.crtc = test_primary.crtc;
    clone.geometry = test_primary.geometry;
    try computeDrawables(a, &desired, &.{ test_primary, clone }, TestPolicy{ .name = "DP-2" }, &.{});
    try std.testing.expectEqual(1, desired.items.len);
    try std.testing.expectEqualDeep(clone, desired.items[0].output);
    try computeDrawables(a, &desired, &.{ test_primary, clone }, TestPolicy{}, &.{clone.connector});
    try std.testing.expectEqualDeep(clone, desired.items[0].output);
}

test "RandR desired drawables retire a clone representative and restore its geometry and config on split" {
    const a = std.testing.allocator;
    var desired: std.ArrayListUnmanaged(Drawable) = .empty;
    defer desired.deinit(a);
    const first = Drawable{ .output = test_primary, .options = .{ .absolute = null, .scale = 0.5, .cap = 5 } };
    const second = Drawable{ .output = test_secondary, .options = .{ .absolute = null, .scale = null, .cap = 10 } };
    var clone = test_secondary;
    clone.crtc = test_primary.crtc;
    clone.geometry = test_primary.geometry;
    try computeDrawables(a, &desired, &.{ test_primary, test_secondary }, TestPolicy{}, &.{});
    try std.testing.expectEqualDeep(&[_]Drawable{ first, second }, desired.items);
    try computeDrawables(a, &desired, &.{ test_primary, clone }, TestPolicy{}, &.{});
    try std.testing.expectEqualDeep(&[_]Drawable{first}, desired.items);
    try std.testing.expect(findDrawable(desired.items, clone.connector) == null);
    try computeDrawables(a, &desired, &.{ test_primary, test_secondary }, TestPolicy{}, &.{});
    try std.testing.expectEqualDeep(&[_]Drawable{ first, second }, desired.items);
}

test "managed connector pins detect CRTC reuse but allow reassignment and clone splits" {
    const a = std.testing.allocator;
    var targets: Targets = .empty;
    defer targets.deinit(a);
    var clone = test_secondary;
    clone.crtc = test_primary.crtc;
    try snapshotConnectors(a, &targets, &.{ test_primary, clone }, TestPolicy{});
    try std.testing.expectEqualSlices(usize, &.{ 5, 6 }, targets.items);
    try std.testing.expect(!connectorsLost(&.{ test_primary, test_secondary }, targets.items, TestPolicy{}));
    var moved = test_primary;
    moved.crtc = 12;
    try std.testing.expect(!connectorsLost(&.{ moved, test_secondary }, targets.items, TestPolicy{}));
    try std.testing.expect(connectorsLost(&.{clone}, targets.items, TestPolicy{}));
}

test "APPLY and SET_PARAMS retain connector membership through the decision fence" {
    const a = std.testing.allocator;
    var group: ManagedSet = .{ .allocator = a };
    defer group.deinit();
    const original = [_]Output{ test_primary, test_secondary };
    for ([_]managed.Operation{ .apply, .set_params }) |op| {
        try snapshotConnectors(a, &group.targets, &original, TestPolicy{});
        const payload = if (op == .apply) try a.dupe(u8, "candidate") else null;
        defer if (payload) |p| a.free(p);
        group.trial = .{ .id = 1, .params = .{}, .payload = payload };
        defer group.trial = null;
        try std.testing.expectEqual(op == .set_params, group.paramsPending());
        try std.testing.expect(!connectorsLost(&original, group.targets.items, TestPolicy{}));
        var replacement = [_]Output{ test_primary, test_secondary };
        replacement[0].connector = 17; // Even the same name and CRTC don't preserve its identity.
        try std.testing.expect(connectorsLost(&replacement, group.targets.items, TestPolicy{}));
        group.targets.clearRetainingCapacity();
    }
}

test "X11 scales the render target independently from the native blit destination" {
    const native: Size = .{ .width = 800, .height = 600 };
    const odd: Size = .{ .width = 321, .height = 181 };
    try std.testing.expect(!needsPresentationTarget(native, native));
    try std.testing.expect(needsPresentationTarget(odd, native));
    try std.testing.expectEqual(odd, (RenderOptions{ .absolute = odd, .scale = null, .cap = null }).size(native));
    try std.testing.expectEqual(Size{ .width = 400, .height = 300 }, (RenderOptions{ .absolute = null, .scale = 0.5, .cap = null }).size(native));
}
