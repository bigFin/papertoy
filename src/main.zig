// Copyright (c) 2025, sin-ack <sin-ack@protonmail.com>
//
// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const gl = @import("zgl");
const wayland = @import("wayland");
const zig_args = @import("zig-args");
const managed = @import("managed.zig");
const RenderParams = managed.RenderParams;
const bundle = @import("bundle.zig");
const screensaver = @import("screensaver.zig");
const feed_capture = @import("feed_capture.zig");
const x11 = @import("x11.zig");
const Shader = @import("shader.zig").Shader;

const AudioAnalyzer = @import("audio.zig").AudioAnalyzer;
const pipewire_app = @import("pipewire_app.zig");
const beat_clock = @import("beat_clock.zig");
const render_frames = @import("render_frames.zig");
const CaptureMode = @import("audio.zig").CaptureMode;
const effects = @import("effects.zig");
const GlobalAttributes = @import("shader.zig").GlobalAttributes;
const overlay = @import("overlay.zig");
const TimeModulation = @import("shader.zig").TimeModulation;
const VisualModulation = @import("shader.zig").VisualModulation;
const VisualStyle = @import("shader.zig").VisualStyle;
const PipelineRunner = @import("pipeline.zig").PipelineRunner;
const pipeline_config = @import("pipeline_config.zig");
const channels = @import("channels.zig");
const PipelineConfig = pipeline_config.PipelineConfig;
const PipelineFileConfig = pipeline_config.FileConfig;
const PipelineParseDiagnostic = pipeline_config.ParseDiagnostic;
const PostProcessConfig = pipeline_config.PostProcessConfig;
const loadPipelineFileConfigWithDiagnostic = pipeline_config.loadFileConfigWithDiagnostic;

const max_shader_file_size = @import("shader.zig").max_file_size;

const egl = @cImport({
    @cDefine("WL_EGL_PLATFORM", "1");
    @cInclude("EGL/egl.h");
    @cInclude("EGL/eglext.h");
    @cUndef("WL_EGL_PLATFORM");
});

const wl = wayland.client.wl;
const wp = wayland.client.wp;
const zwlr = wayland.client.zwlr;

pub const opengl_error_handling = .assert;
pub const std_options: std.Options = .{
    .log_level = if (builtin.mode == .Debug) .debug else .info,
};

test {
    _ = x11;
    _ = @import("feed.zig");
    _ = @import("audio.zig");
    _ = @import("effects.zig");
    _ = @import("overlay.zig");
    _ = @import("pipeline.zig");
    _ = bundle;
    _ = managed;
    _ = @import("pipeline_config.zig");
    _ = @import("postprocess.zig");
    _ = @import("shader.zig");
    _ = @import("shadertoy_graph.zig");
    _ = @import("noise.zig");
}

/// An output that represents a physical display.
const Output = struct {
    allocator: Allocator,

    /// The Wayland object representing the output.
    output: *wl.Output,
    /// Whether the `done` event has been received. This flag is cleared if any property
    /// is updated until the compositor sends the `done` event again.
    ready: bool = false,
    revision: u64 = 0,

    /// The registry global name for this output. This is the value reported by
    /// `wl_registry.global` and `wl_registry.global_remove`.
    global_name: u32,
    /// The proxy ID of the output.
    id: u32,
    /// Whether the compositor has removed this output global.
    removed: bool = false,
    /// Try at most once per global, even if the compositor closes its layer.
    wallpaper_attempted: bool = false,
    invalid_metadata: bool = false,
    invalid_done: bool = false,
    invalid_geometry: bool = true, // Wait for the first valid mode.
    invalid_scale: bool = false,
    /// The name of the output. Set by the `name` event.
    name: ?[]const u8 = null,
    /// The human-friendly description of the output. Set by the `description` event.
    description: ?[]const u8 = null,
    /// The scale of this output. Defaults to 1. This only determines the scale of the
    /// output in the compositor, not the scale of the rendered content (which is
    /// determined by the `fractional_scale` object, if available). Set by the `scale` event.
    scale: u32 = 1,
    /// The width of the output in pixels. This is not affected by the scale. Set by the
    /// `mode` event.
    width: u32 = undefined,
    /// The height of the output in pixels. This is not affected by the scale. Set by the
    /// `mode` event.
    height: u32 = undefined,
    /// The refresh rate of the output in Hz (informative, not used for rendering).
    /// We pass it down to the shader in case it wants to use it.
    refresh_rate: u32 = undefined,
    /// The transform of the output. Set by the `geometry` event.
    transform: wl.Output.Transform = .normal,

    /// Create a new output object.
    pub fn create(allocator: Allocator, global_name: u32, output: *wl.Output) !*Output {
        const self = try allocator.create(Output);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .output = output,
            .global_name = global_name,
            .id = output.getId(),
        };
        output.setListener(*Output, listener, self);

        return self;
    }

    /// The listener callback. This should be passed to `wl.Output.setListener`.
    fn listener(output: *wl.Output, event: wl.Output.Event, self: *Output) void {
        self.handle(output, event);
    }

    /// Destroy the output object and free its resources.
    pub fn destroy(self: *Output) void {
        self.output.release();
        if (self.name) |n| self.allocator.free(n);
        if (self.description) |description| self.allocator.free(description);
        self.allocator.destroy(self);
    }

    fn isInvalid(self: *const Output) bool {
        return self.invalid_metadata or self.invalid_geometry or self.invalid_scale;
    }

    /// Handle an output event.
    fn handle(self: *Output, output: *wl.Output, event: wl.Output.Event) void {
        _ = output;

        switch (event) {
            .name => |name| {
                self.ready = false;
                const new_name = self.allocator.dupe(u8, std.mem.sliceTo(name.name, 0)) catch {
                    self.invalid_metadata = true;
                    std.log.err("failed to store name for output global {}", .{self.global_name});
                    return;
                };
                if (self.name) |n| self.allocator.free(n);
                self.name = new_name;
                self.invalid_metadata = false;
            },
            .description => |description| {
                self.ready = false;
                const new_description = self.allocator.dupe(u8, std.mem.sliceTo(description.description, 0)) catch {
                    std.log.warn("failed to store description for output global {}", .{self.global_name});
                    return;
                };
                if (self.description) |d| self.allocator.free(d);
                self.description = new_description;
            },
            .mode => |mode| {
                if (!mode.flags.current) return;
                self.ready = false;

                if (mode.width <= 0 or mode.height <= 0) {
                    self.invalid_geometry = true;
                    std.log.err("output global {} reported invalid mode {}x{}", .{ self.global_name, mode.width, mode.height });
                    return;
                }

                self.width = @intCast(mode.width);
                self.height = @intCast(mode.height);
                self.refresh_rate = refreshHz(mode.refresh);
                if (mode.refresh < 500) {
                    std.log.warn("output global {} reported unknown refresh rate, using 60Hz for shader metadata", .{self.global_name});
                }
                self.invalid_geometry = false;
            },
            .scale => |scale| {
                self.ready = false;

                if (scale.factor <= 0) {
                    self.invalid_scale = true;
                    std.log.err("output global {} reported invalid scale factor {}", .{ self.global_name, scale.factor });
                    return;
                }

                self.scale = @intCast(scale.factor);
                self.invalid_scale = false;
            },
            .done => {
                if (self.name == null) {
                    self.invalid_metadata = true;
                    std.log.err("output global {} did not report a name", .{self.global_name});
                }
                self.ready = !self.isInvalid();
                if (self.ready) self.revision +%= 1;
                self.invalid_done = !self.ready;
            },
            .geometry => |geometry| {
                self.ready = false;
                self.transform = geometry.transform;
            },
        }
    }
};

fn refreshHz(millihertz: i32) u32 {
    if (millihertz < 500) return 60;
    return (@as(u32, @intCast(millihertz)) + 500) / 1000;
}

test "shader refresh rounds millihertz and defaults unknown rates to 60" {
    try std.testing.expectEqual(60, refreshHz(59940));
    try std.testing.expectEqual(144, refreshHz(143998));
    try std.testing.expectEqual(60, refreshHz(0));
}

test "only current output modes change active geometry and refresh" {
    var out = Output{ .allocator = std.testing.allocator, .output = undefined, .global_name = 1, .id = 1, .name = "test" };
    out.handle(undefined, .{ .mode = .{ .flags = .{ .current = true }, .width = 1920, .height = 1080, .refresh = 143998 } });
    out.handle(undefined, .done);
    out.handle(undefined, .{ .mode = .{ .flags = .{ .preferred = true }, .width = 800, .height = 600, .refresh = 59940 } });
    try std.testing.expect(out.ready);
    try std.testing.expectEqual(1920, out.width);
    try std.testing.expectEqual(1080, out.height);
    try std.testing.expectEqual(144, out.refresh_rate);
}

const DismissGate = screensaver.DismissGate;

const DismissInput = struct {
    timer: std.time.Timer,
    requested: bool = false,
};

const InputSeat = struct {
    name: u32,
    proxy: *wl.Seat,
    input: *DismissInput,
    gate: DismissGate = .{},
    keyboard: ?*wl.Keyboard = null,
    pointer: ?*wl.Pointer = null,
    touch: ?*wl.Touch = null,

    fn deinit(self: *InputSeat) void {
        self.setCapabilities(.{});
        if (self.proxy.getVersion() >= 5) self.proxy.release() else self.proxy.destroy();
    }

    fn setCapabilities(self: *InputSeat, caps: wl.Seat.Capability) void {
        if (caps.keyboard) {
            if (self.keyboard == null) {
                self.keyboard = self.proxy.getKeyboard() catch null;
                if (self.keyboard) |kbd| kbd.setListener(*InputSeat, keyboardListener, self);
            }
        } else if (self.keyboard) |kbd| {
            if (kbd.getVersion() >= 3) kbd.release() else kbd.destroy();
            self.keyboard = null;
        }
        if (caps.pointer) {
            if (self.pointer == null) {
                self.pointer = self.proxy.getPointer() catch null;
                if (self.pointer) |ptr| ptr.setListener(*InputSeat, pointerListener, self);
            }
        } else if (self.pointer) |ptr| {
            if (ptr.getVersion() >= 3) ptr.release() else ptr.destroy();
            self.pointer = null;
            self.gate.origin = null;
        }
        if (caps.touch) {
            if (self.touch == null) {
                self.touch = self.proxy.getTouch() catch null;
                if (self.touch) |touch| touch.setListener(*InputSeat, touchListener, self);
            }
        } else if (self.touch) |touch| {
            if (touch.getVersion() >= 3) touch.release() else touch.destroy();
            self.touch = null;
        }
    }

    fn seatListener(_: *wl.Seat, event: wl.Seat.Event, self: *InputSeat) void {
        if (event == .capabilities) self.setCapabilities(event.capabilities.capabilities);
    }

    fn note(self: *InputSeat, time_ms: u32, event: DismissGate.Event) void {
        if (self.gate.handle(self.input.timer.read(), time_ms, event)) self.input.requested = true;
    }

    fn keyboardListener(_: *wl.Keyboard, event: wl.Keyboard.Event, self: *InputSeat) void {
        switch (event) {
            .keymap => |map| std.posix.close(map.fd),
            .key => |key| self.note(key.time, if (key.state == .pressed) .press_or_scroll else .release),
            else => {},
        }
    }

    fn pointerListener(_: *wl.Pointer, event: wl.Pointer.Event, self: *InputSeat) void {
        switch (event) {
            // Coordinates are local to the focused surface; never compare
            // positions from different outputs as if they share an origin.
            .enter, .leave => self.gate.origin = null,
            .motion => |motion| self.note(motion.time, .{ .motion = .{
                .x = motion.surface_x.toDouble(),
                .y = motion.surface_y.toDouble(),
            } }),
            .button => |button| self.note(button.time, if (button.state == .pressed) .press_or_scroll else .release),
            .axis => |axis| self.note(axis.time, .press_or_scroll),
            else => {},
        }
    }

    fn touchListener(_: *wl.Touch, event: wl.Touch.Event, self: *InputSeat) void {
        if (event == .down) self.note(event.down.time, .press_or_scroll);
    }
};

/// A registry listener. This is used to listen for and instantiate global objects.
const RegistryListener = struct {
    allocator: Allocator,

    // Protocol objects
    compositor: ?*wl.Compositor,
    layer_shell_v1: ?*zwlr.LayerShellV1,
    fractional_scale_manager_v1: ?*wp.FractionalScaleManagerV1,
    viewporter_v1: ?*wp.Viewporter,

    /// The outputs currently available.
    outputs: std.ArrayListUnmanaged(*Output),
    missed_output: bool = false,
    dismiss_input: ?*DismissInput = null,
    seats: std.ArrayListUnmanaged(*InputSeat) = .empty,

    /// The listener callback. This should be passed to `wl.Registry.setListener`.
    pub fn listener(registry: *wl.Registry, event: wl.Registry.Event, self: *RegistryListener) void {
        self.handle(registry, event);
    }

    /// Deinitialize the registry listener.
    pub fn deinit(self: *RegistryListener) void {
        for (self.seats.items) |seat| {
            seat.deinit();
            self.allocator.destroy(seat);
        }
        self.seats.deinit(self.allocator);
        if (self.compositor) |compositor| compositor.destroy();
        if (self.layer_shell_v1) |layer_shell_v1| layer_shell_v1.destroy();
        if (self.fractional_scale_manager_v1) |fractional_scale_manager_v1| fractional_scale_manager_v1.destroy();
        if (self.viewporter_v1) |viewporter_v1| viewporter_v1.destroy();

        for (self.outputs.items) |output| {
            output.destroy();
        }
        self.outputs.deinit(self.allocator);
    }

    /// Handle a registry event.
    fn handle(self: *RegistryListener, registry: *wl.Registry, event: wl.Registry.Event) void {
        switch (event) {
            .global => |global| {
                // Protocol objects
                if (std.mem.orderZ(u8, global.interface, wl.Compositor.interface.name) == .eq) {
                    self.compositor = registry.bind(global.name, wl.Compositor, 4) catch return;
                } else if (std.mem.orderZ(u8, global.interface, zwlr.LayerShellV1.interface.name) == .eq) {
                    self.layer_shell_v1 = registry.bind(global.name, zwlr.LayerShellV1, 1) catch return;
                } else if (std.mem.orderZ(u8, global.interface, wp.FractionalScaleManagerV1.interface.name) == .eq) {
                    self.fractional_scale_manager_v1 = registry.bind(global.name, wp.FractionalScaleManagerV1, 1) catch return;
                } else if (std.mem.orderZ(u8, global.interface, wp.Viewporter.interface.name) == .eq) {
                    self.viewporter_v1 = registry.bind(global.name, wp.Viewporter, 1) catch return;
                } else if (std.mem.orderZ(u8, global.interface, wl.Seat.interface.name) == .eq) {
                    if (self.dismiss_input) |input| self.addSeat(registry, global.name, global.version, input) catch |err|
                        std.log.warn("failed to bind input seat {}: {}", .{ global.name, err });
                }

                // Outputs
                if (std.mem.orderZ(u8, global.interface, wl.Output.interface.name) == .eq) {
                    const output = registry.bind(global.name, wl.Output, 4) catch {
                        self.missed_output = true;
                        return;
                    };
                    self.addOutput(global.name, output) catch |err| {
                        self.missed_output = true;
                        std.log.warn("failed to add output global {}: {}", .{ global.name, err });
                    };
                }
            },
            .global_remove => |global_remove| {
                for (self.seats.items, 0..) |seat, index| {
                    if (seat.name != global_remove.name) continue;
                    _ = self.seats.swapRemove(index);
                    seat.deinit();
                    self.allocator.destroy(seat);
                    break;
                }
                for (self.outputs.items) |output| {
                    if (output.global_name == global_remove.name) {
                        output.removed = true;
                        break;
                    }
                }
            },
        }
    }

    fn addSeat(self: *RegistryListener, registry: *wl.Registry, name: u32, version: u32, input: *DismissInput) !void {
        try self.seats.ensureUnusedCapacity(self.allocator, 1);
        const seat = try self.allocator.create(InputSeat);
        errdefer self.allocator.destroy(seat);
        seat.* = .{ .name = name, .proxy = try registry.bind(name, wl.Seat, @min(version, 5)), .input = input };
        seat.proxy.setListener(*InputSeat, InputSeat.seatListener, seat);
        self.seats.appendAssumeCapacity(seat);
    }

    fn addOutput(self: *RegistryListener, global_name: u32, wl_output: *wl.Output) !void {
        const output = Output.create(self.allocator, global_name, wl_output) catch |err| {
            wl_output.release();
            return err;
        };
        errdefer output.destroy();

        try self.outputs.append(self.allocator, output);
    }

    /// Run only after papers referencing these records have been destroyed.
    fn pruneRemovedOutputs(self: *RegistryListener) void {
        var i: usize = 0;
        while (i < self.outputs.items.len) {
            const output = self.outputs.items[i];
            if (!output.removed) {
                i += 1;
                continue;
            }

            output.destroy();
            _ = self.outputs.orderedRemove(i);
        }
    }
};

/// Wrapper around the Wayland EGL display and configuration.
const GLDisplay = struct {
    /// The EGL display handle.
    egl_display: egl.EGLDisplay,
    /// The configuration chosen for EGL.
    egl_config: egl.EGLConfig,

    pub fn init(display: *wl.Display) !GLDisplay {
        var self: GLDisplay = .{
            .egl_display = egl.eglGetPlatformDisplay(egl.EGL_PLATFORM_WAYLAND_KHR, display, null),
            .egl_config = undefined,
        };

        var egl_major: egl.EGLint = 0;
        var egl_minor: egl.EGLint = 0;
        if (egl.eglInitialize(self.egl_display, &egl_major, &egl_minor) == egl.EGL_TRUE) {
            std.log.debug("EGL version {}.{}", .{ egl_major, egl_minor });
        } else switch (egl.eglGetError()) {
            egl.EGL_BAD_DISPLAY => return error.EglBadDisplay,
            else => return error.EglUnknownError,
        }

        errdefer self.deinit();

        self.egl_config = egl_config: {
            // zig fmt: off
            const egl_attributes = [_:egl.EGL_NONE]egl.EGLint{
                egl.EGL_SURFACE_TYPE,    egl.EGL_WINDOW_BIT,
                egl.EGL_RENDERABLE_TYPE, egl.EGL_OPENGL_BIT,
                egl.EGL_RED_SIZE,        8,
                egl.EGL_GREEN_SIZE,      8,
                egl.EGL_BLUE_SIZE,       8,
                egl.EGL_ALPHA_SIZE,      8,
            };
            // zig fmt: on

            var egl_config: egl.EGLConfig = null;
            var egl_config_count: egl.EGLint = 0;
            if (egl.eglChooseConfig(self.egl_display, &egl_attributes, &egl_config, 1, &egl_config_count) == egl.EGL_TRUE) {
                std.log.debug("EGL config count: {}", .{egl_config_count});
                if (egl_config_count < 1) return error.UnsupportedConfig;
            } else switch (egl.eglGetError()) {
                egl.EGL_BAD_ATTRIBUTE => return error.EglBadAttribute,
                else => return error.EglUnknownError,
            }

            break :egl_config egl_config;
        };

        if (egl.eglBindAPI(egl.EGL_OPENGL_API) != egl.EGL_TRUE) {
            switch (egl.eglGetError()) {
                egl.EGL_BAD_PARAMETER => return error.EglOpenglUnsupported,
                else => return error.EglUnknownError,
            }
        }

        try gl.loadExtensions({}, getProcAddress);

        return self;
    }

    pub fn deinit(self: *GLDisplay) void {
        _ = egl.eglTerminate(self.egl_display);
    }

    fn getProcAddress(ctx: void, name: [:0]const u8) ?gl.binding.FunctionPointer {
        _ = ctx;
        return egl.eglGetProcAddress(name);
    }
};

/// Wrapper around an EGL context for one output.
const GLContext = struct {
    /// The EGL display and config this context belongs to.
    gl_display: *GLDisplay,
    /// The EGL context handle.
    egl_context: egl.EGLContext,

    pub fn init(gl_display: *GLDisplay) !GLContext {
        const egl_context = egl_context: {
            const config_attributes = [_:egl.EGL_NONE]egl.EGLint{
                egl.EGL_CONTEXT_MAJOR_VERSION, 3,
                egl.EGL_CONTEXT_MINOR_VERSION, 3,
            };

            break :egl_context egl.eglCreateContext(gl_display.egl_display, gl_display.egl_config, egl.EGL_NO_CONTEXT, &config_attributes) orelse switch (try outputEglError()) {
                egl.EGL_BAD_ATTRIBUTE => return error.InvalidContextAttribute,
                egl.EGL_BAD_CONTEXT => return error.EglBadContext,
                egl.EGL_BAD_MATCH => return error.UnsupportedConfig,
                else => return error.EglUnknownError,
            };
        };

        return .{
            .gl_display = gl_display,
            .egl_context = egl_context,
        };
    }

    pub fn deinit(self: *GLContext) void {
        _ = egl.eglDestroyContext(self.gl_display.egl_display, self.egl_context);
    }
};

// Keep failures that invalidate the shared EGL display (or all its contexts)
// out of per-output recovery, regardless of which EGL call reported them.
fn outputEglError() error{ InvalidDisplay, EGLContextLost }!egl.EGLint {
    return switch (egl.eglGetError()) {
        egl.EGL_BAD_DISPLAY, egl.EGL_NOT_INITIALIZED => error.InvalidDisplay,
        egl.EGL_CONTEXT_LOST => error.EGLContextLost,
        else => |code| code,
    };
}

fn isDisplayFailure(err: anyerror) bool {
    return err == error.InvalidDisplay or err == error.EGLContextLost;
}

/// A wlroots surface object. This is used for the wlroots shell layer to display a surface.
const WlrSurface = struct {
    const LayerConfig = struct {
        serial: ?u32,
        width: u32,
        height: u32,
    };

    allocator: Allocator,

    // --- EGL ---
    /// The EGL display and config shared by all output contexts.
    gl_display: *GLDisplay,
    /// The OpenGL context for this surface.
    gl_context: GLContext,
    /// The EGL surface created for the window.
    egl_surface: egl.EGLSurface, // --- State ---
    /// The current width of the surface.
    width: u32 = undefined,
    /// The current height of the surface.
    height: u32 = undefined,
    /// The current scale of the surface buffer.
    scale: u32 = undefined,
    /// The destination width of the surface after applying any scaling necessary for the output.
    destination_width: u32 = undefined,
    /// The destination height of the surface after applying any scaling necessary for the output.
    destination_height: u32 = undefined,
    /// The custom resolution to use for the surface set by the user. If set,
    /// overrides the output resolution.
    custom_resolution: ?Resolution = null,
    render_scale: f64,

    // --- Wayland Core ---
    /// The Wayland EGL window.
    wl_egl_window: *wl.EglWindow,
    /// The output associated with this surface.
    output: *Output,
    /// The Wayland surface.
    wl_surface: *wl.Surface,

    // --- Fractional scale handling ---
    /// The fractional scale object associated with the wl_surface. If the compositor does not
    /// support fractional scaling, this will be null.
    fractional_scale: ?*FractionalScale,
    /// The viewport associated with the wl_surface. This is used to scale the surface back to
    /// native size in a fractionally-scaled output.
    viewport: ?*wp.Viewport,

    // --- wlroots Layer Shell ---
    /// The wlroots surface.
    wlr_surface: *zwlr.LayerSurfaceV1,

    /// Pending configuration from the compositor.
    pending_config: ?LayerConfig = null,
    output_revision: u64 = 0,
    closed: bool = false,

    /// Create a wlroots surface with EGL for GPU rendering.
    pub fn createEgl(allocator: Allocator, gl_display: *GLDisplay, compositor: *wl.Compositor, layer_shell: *zwlr.LayerShellV1, fractional_scale_manager: ?*wp.FractionalScaleManagerV1, viewporter: ?*wp.Viewporter, output: *Output, config: OutputConfig, dismiss_on_input: bool) !*WlrSurface {
        const render_scale = config.render_scale orelse 1.0;
        const needs_viewport = fractional_scale_manager != null or config.resolution != null or render_scale < 1.0;
        if (needs_viewport and viewporter == null) {
            std.log.err("compositor must support wp_viewporter for --resolution, reduced render-scale or fractional scaling", .{});
            return error.NoViewporter;
        }
        const self = try allocator.create(WlrSurface);
        errdefer allocator.destroy(self);

        self.allocator = allocator;
        self.output = output;
        self.gl_display = gl_display;
        self.pending_config = null;
        self.output_revision = output.revision;
        self.closed = false;
        self.fractional_scale = null;
        self.viewport = null;
        self.gl_context = try GLContext.init(gl_display);
        errdefer self.gl_context.deinit();

        self.custom_resolution = config.resolution;
        self.render_scale = render_scale;
        const initial = computeSurfaceConfiguration(.{
            .configure_width = 0,
            .configure_height = 0,
            .output_width = output.width,
            .output_height = output.height,
            .output_scale = output.scale,
            .output_transform = output.transform,
            .has_fractional_scale = fractional_scale_manager != null,
            .fractional_scale = null,
            .custom_resolution = config.resolution,
            .render_scale = render_scale,
        });
        self.destination_width = initial.destination_width;
        self.destination_height = initial.destination_height;
        self.width = initial.buffer_width;
        self.height = initial.buffer_height;
        self.scale = @intCast(initial.buffer_scale);

        self.wl_surface = try compositor.createSurface();
        errdefer self.wl_surface.destroy();
        if (!dismiss_on_input) {
            const input_region = try compositor.createRegion();
            defer input_region.destroy();
            self.wl_surface.setInputRegion(input_region);
        }

        self.wl_egl_window = try wl.EglWindow.create(self.wl_surface, @intCast(self.width), @intCast(self.height));
        errdefer self.wl_egl_window.destroy();

        self.egl_surface = egl.eglCreatePlatformWindowSurface(
            self.gl_display.egl_display,
            self.gl_display.egl_config,
            @ptrCast(self.wl_egl_window),
            null,
        ) orelse switch (try outputEglError()) {
            egl.EGL_BAD_MATCH => return error.MismatchedConfig,
            egl.EGL_BAD_CONFIG => return error.InvalidConfig,
            egl.EGL_BAD_NATIVE_WINDOW => return error.InvalidNativeWindow,
            else => return error.FailedToCreateSurface,
        };
        errdefer _ = egl.eglDestroySurface(self.gl_display.egl_display, self.egl_surface);

        self.wlr_surface = try layer_shell.getLayerSurface(self.wl_surface, output.output, config.layer.toWlr(), "papertoy");

        errdefer self.wlr_surface.destroy();

        self.wlr_surface.setListener(*WlrSurface, listener, self);
        // Layer-shell v1 represents exclusive keyboard focus as a raw uint.
        if (dismiss_on_input) self.wlr_surface.setKeyboardInteractivity(1);

        // We want to ignore any exclusive zones set by other surfaces.
        self.wlr_surface.setExclusiveZone(-1);
        // Let the compositor size the fullscreen layer independently of the buffer.
        self.wlr_surface.setSize(0, 0);
        self.wl_surface.setBufferScale(initial.buffer_scale);

        // Anchor to all 4 sides to fill the screen.
        self.wlr_surface.setAnchor(.{ .top = true, .bottom = true, .left = true, .right = true });

        if (fractional_scale_manager) |manager| {
            self.fractional_scale = try FractionalScale.create(allocator, manager, self.wl_surface);
        }
        errdefer if (self.fractional_scale) |scale| scale.destroy(allocator);
        if (needs_viewport) {
            self.viewport = try viewporter.?.getViewport(self.wl_surface);
        }

        // Empty initial commit requests the first layer configure.
        self.wl_surface.commit();

        return self;
    }

    /// Deinitialize the wlroots surface.
    pub fn deinit(self: *WlrSurface) void {
        // With no papers left, no other context may become current for a long time.
        // Release EGL's current-surface reference before destroying the native window.
        if (egl.eglGetCurrentContext() == self.gl_context.egl_context) {
            _ = egl.eglMakeCurrent(self.gl_display.egl_display, egl.EGL_NO_SURFACE, egl.EGL_NO_SURFACE, egl.EGL_NO_CONTEXT);
        }
        _ = egl.eglDestroySurface(self.gl_display.egl_display, self.egl_surface);
        if (self.fractional_scale) |scale| scale.destroy(self.allocator);
        if (self.viewport) |viewport| viewport.destroy();
        self.wlr_surface.destroy();
        self.wl_egl_window.destroy();
        self.wl_surface.destroy();
        self.gl_context.deinit();
        self.allocator.destroy(self);
    }

    /// Make the EGL context current.
    fn makeCurrent(self: *WlrSurface) !void {
        if (egl.eglMakeCurrent(self.gl_display.egl_display, self.egl_surface, self.egl_surface, self.gl_context.egl_context) != egl.EGL_TRUE) {
            switch (try outputEglError()) {
                egl.EGL_BAD_ACCESS => return error.EglThreadError,
                egl.EGL_BAD_SURFACE => return error.InvalidEglSurface,
                egl.EGL_BAD_MATCH => return error.MismatchedContextOrSurfaces,
                egl.EGL_BAD_NATIVE_WINDOW => return error.EglWindowInvalid,
                egl.EGL_BAD_CONTEXT => return error.InvalidEglContext,
                egl.EGL_BAD_ALLOC => return error.OutOfMemory,
                else => return error.EglUnknownError,
            }
        }
    }

    /// Swap the EGL buffers.
    fn swapBuffers(self: *WlrSurface) !void {
        if (egl.eglSwapBuffers(self.gl_display.egl_display, self.egl_surface) != egl.EGL_TRUE) {
            switch (try outputEglError()) {
                egl.EGL_BAD_SURFACE => return error.PresentInvalidSurface,
                else => return error.EglUnknownError,
            }
        }
    }

    /// Paper's own callback paces animation. Avoid a second, driver-owned
    /// callback that could block a transaction or resume swap while occluded.
    fn useClientFramePacing(self: *WlrSurface) bool {
        const display = self.gl_display.egl_display;
        var minimum: egl.EGLint = undefined;
        if (egl.eglGetConfigAttrib(display, self.gl_display.egl_config, egl.EGL_MIN_SWAP_INTERVAL, &minimum) != egl.EGL_TRUE or minimum != 0) return false;
        return egl.eglSwapInterval(display, 0) == egl.EGL_TRUE;
    }

    /// Create a callback object that will be called when it is an appropriate time to render a new
    /// frame.
    fn requestAnimationFrame(self: *WlrSurface) !*wl.Callback {
        return self.wl_surface.frame();
    }

    fn hasConfiguration(self: *const WlrSurface) bool {
        const config = self.pending_config orelse return false;
        const scale_dirty = if (self.fractional_scale) |fs| fs.dirty else false;
        return config.serial != null or scale_dirty or self.output_revision != self.output.revision;
    }

    // Keep the logical size for metadata-only changes, not the consumed serial.
    fn takeConfiguration(self: *WlrSurface) ?LayerConfig {
        if (!self.hasConfiguration()) return null;
        const config = self.pending_config.?;
        self.pending_config.?.serial = null;
        self.output_revision = self.output.revision;
        if (self.fractional_scale) |fs| fs.dirty = false;
        return config;
    }

    /// Apply pending changes and report whether the pixel dimensions changed.
    pub fn handleConfiguration(self: *WlrSurface) !bool {
        const config = self.takeConfiguration() orelse return false;
        if (config.serial) |serial| self.wlr_surface.ackConfigure(serial);

        const fractional_scale_ready = if (self.fractional_scale) |fs|
            if (fs.ready) fs.preferred_scale else null
        else
            null;
        const configured = computeSurfaceConfiguration(.{
            .configure_width = config.width,
            .configure_height = config.height,
            .output_width = self.output.width,
            .output_height = self.output.height,
            .output_scale = self.output.scale,
            .output_transform = self.output.transform,
            .has_fractional_scale = self.fractional_scale != null,
            .fractional_scale = fractional_scale_ready,
            .custom_resolution = self.custom_resolution,
            .render_scale = self.render_scale,
        });

        const width_changed = self.width != configured.buffer_width;
        const height_changed = self.height != configured.buffer_height;
        // We also need to check if destination size changed, or scale changed.
        const dest_width_changed = self.destination_width != configured.destination_width;
        const dest_height_changed = self.destination_height != configured.destination_height;
        const scale_changed = self.scale != configured.buffer_scale;

        // Set the destination even if the first configure matches our initial guess.
        // With no source rectangle, the viewport uses the whole buffer.
        if (self.viewport) |viewport| {
            if (config.serial != null or dest_width_changed or dest_height_changed)
                viewport.setDestination(@intCast(configured.destination_width), @intCast(configured.destination_height));
        }

        if (!width_changed and !height_changed and !dest_width_changed and !dest_height_changed and !scale_changed) return false;

        self.width = configured.buffer_width;
        self.height = configured.buffer_height;
        self.destination_width = configured.destination_width;
        self.destination_height = configured.destination_height;
        self.scale = @intCast(configured.buffer_scale);

        self.wl_surface.setBufferScale(configured.buffer_scale);
        if (width_changed or height_changed)
            self.wl_egl_window.resize(@intCast(self.width), @intCast(self.height), 0, 0);

        std.log.debug("Surface configured: Buffer={}x{}, Logical={}x{}, Scale={}", .{ self.width, self.height, self.destination_width, self.destination_height, configured.buffer_scale });

        return width_changed or height_changed;
    }

    /// Handle a wlroots surface event.
    fn listener(wlr_surface: *zwlr.LayerSurfaceV1, event: zwlr.LayerSurfaceV1.Event, self: *WlrSurface) void {
        _ = wlr_surface;

        switch (event) {
            .configure => |configure| {
                self.pending_config = .{
                    .serial = configure.serial,
                    .width = configure.width,
                    .height = configure.height,
                };
            },
            .closed => {
                self.closed = true;
            },
        }
    }
};

const SurfaceConfigurationInput = struct {
    configure_width: u32,
    configure_height: u32,
    output_width: u32,
    output_height: u32,
    output_scale: u32,
    output_transform: wl.Output.Transform,
    has_fractional_scale: bool,
    fractional_scale: ?u32,
    custom_resolution: ?Resolution,
    render_scale: f64 = 1.0,
};

const SurfaceConfiguration = struct {
    buffer_width: u32,
    buffer_height: u32,
    destination_width: u32,
    destination_height: u32,
    buffer_scale: i32,
};

const SurfaceAxis = struct { logical: u32, native: u32 };

fn surfaceAxis(configured: u32, physical: u32, scale_120: u64, uses_viewport: bool) SurfaceAxis {
    const logical: u32 = if (configured != 0) configured else @intCast(@max(1, @as(u64, physical) * 120 / scale_120));
    // Only a viewport can preserve leftover mode pixels. Otherwise Wayland
    // requires an integer multiple of buffer_scale even on unspecified axes.
    return .{
        .logical = logical,
        .native = if (configured == 0 and uses_viewport) physical else @intCast(logical * scale_120 / 120),
    };
}

fn computeSurfaceConfiguration(input: SurfaceConfigurationInput) SurfaceConfiguration {
    const rotated = switch (input.output_transform) {
        .@"90", .@"270", .flipped_90, .flipped_270 => true,
        else => false,
    };
    const preferred = if (input.has_fractional_scale) input.fractional_scale else null;
    const scale_120: u64 = preferred orelse @as(u64, input.output_scale) * 120;
    const uses_viewport = input.custom_resolution != null or input.has_fractional_scale or input.render_scale < 1.0;
    const width = surfaceAxis(input.configure_width, if (rotated) input.output_height else input.output_width, scale_120, uses_viewport);
    const height = surfaceAxis(input.configure_height, if (rotated) input.output_width else input.output_height, scale_120, uses_viewport);
    return .{
        .buffer_width = if (input.custom_resolution) |r| r.width else renderDimension(width.native, input.render_scale),
        .buffer_height = if (input.custom_resolution) |r| r.height else renderDimension(height.native, input.render_scale),
        .destination_width = width.logical,
        .destination_height = height.logical,
        .buffer_scale = if (uses_viewport) 1 else @intCast(input.output_scale),
    };
}

const renderDimension = @import("pipeline.zig").renderDimension;

/// A fractional scale object, getting the fractional scale for a Wayland surface.
/// The surface must live at least as long as the fractional scale object.
const FractionalScale = struct {
    /// The Wayland fractional scale object.
    fractional_scale: *wp.FractionalScaleV1,

    /// The preferred scale, set by the `preferred_scale` event, in 120ths.
    preferred_scale: u32 = undefined,
    /// Whether an initial `preferred_scale` event has been received.
    ready: bool = false,
    dirty: bool = false,

    /// Create a new fractional scale object.
    pub fn create(allocator: Allocator, manager: *wp.FractionalScaleManagerV1, surface: *wl.Surface) !*FractionalScale {
        const self = try allocator.create(FractionalScale);
        errdefer allocator.destroy(self);

        self.* = .{ .fractional_scale = try manager.getFractionalScale(surface) };
        self.fractional_scale.setListener(*FractionalScale, listener, self);

        return self;
    }

    /// Destroy the fractional scale object and free its resources.
    pub fn destroy(self: *FractionalScale, allocator: Allocator) void {
        self.fractional_scale.destroy();
        allocator.destroy(self);
    }

    /// The listener callback. This should be passed to `wp.FractionalScaleV1.setListener`.
    fn listener(fractional_scale: *wp.FractionalScaleV1, event: wp.FractionalScaleV1.Event, self: *FractionalScale) void {
        _ = fractional_scale;

        switch (event) {
            .preferred_scale => |preferred_scale| {
                if (!self.ready or self.preferred_scale != preferred_scale.scale) self.dirty = true;
                self.preferred_scale = preferred_scale.scale;
                self.ready = true;
            },
        }
    }
};

test "preferred scale reuses layer dimensions without acknowledging its serial again" {
    var out = Output{ .allocator = std.testing.allocator, .output = undefined, .global_name = 1, .id = 1 };
    var fs = FractionalScale{ .fractional_scale = undefined };
    var surface: WlrSurface = undefined;
    surface.output = &out;
    surface.output_revision = out.revision;
    surface.fractional_scale = &fs;
    surface.pending_config = null;
    FractionalScale.listener(undefined, .{ .preferred_scale = .{ .scale = 120 } }, &fs);
    try std.testing.expect(surface.takeConfiguration() == null);
    WlrSurface.listener(undefined, .{ .configure = .{ .serial = 7, .width = 800, .height = 600 } }, &surface);
    try std.testing.expectEqual(7, surface.takeConfiguration().?.serial.?);
    try std.testing.expect(surface.takeConfiguration() == null);
    FractionalScale.listener(undefined, .{ .preferred_scale = .{ .scale = 150 } }, &fs);
    const change = surface.takeConfiguration().?;
    try std.testing.expectEqual(800, change.width);
    try std.testing.expectEqual(600, change.height);
    try std.testing.expect(change.serial == null);
    try std.testing.expect(surface.takeConfiguration() == null);
}

const Resolution = struct {
    width: u32,
    height: u32,
};

test "computeSurfaceConfiguration defaults partial zero axes from transformed output" {
    const configured = computeSurfaceConfiguration(.{
        .configure_width = 0,
        .configure_height = 720,
        .output_width = 3440,
        .output_height = 1440,
        .output_scale = 1,
        .output_transform = .@"270",
        .has_fractional_scale = false,
        .fractional_scale = null,
        .custom_resolution = null,
    });

    try std.testing.expectEqual(@as(u32, 1440), configured.destination_width);
    try std.testing.expectEqual(@as(u32, 720), configured.destination_height);
    try std.testing.expectEqual(@as(u32, 1440), configured.buffer_width);
    try std.testing.expectEqual(@as(u32, 720), configured.buffer_height);
    try std.testing.expectEqual(@as(i32, 1), configured.buffer_scale);
}

test "computeSurfaceConfiguration applies integer output scale without fractional scale" {
    const configured = computeSurfaceConfiguration(.{
        .configure_width = 1000,
        .configure_height = 500,
        .output_width = 2000,
        .output_height = 1000,
        .output_scale = 2,
        .output_transform = .normal,
        .has_fractional_scale = false,
        .fractional_scale = null,
        .custom_resolution = null,
    });

    try std.testing.expectEqual(@as(u32, 1000), configured.destination_width);
    try std.testing.expectEqual(@as(u32, 500), configured.destination_height);
    try std.testing.expectEqual(@as(u32, 2000), configured.buffer_width);
    try std.testing.expectEqual(@as(u32, 1000), configured.buffer_height);
    try std.testing.expectEqual(@as(i32, 2), configured.buffer_scale);
}

test "computeSurfaceConfiguration applies fractional scale with buffer scale one" {
    const configured = computeSurfaceConfiguration(.{
        .configure_width = 1000,
        .configure_height = 500,
        .output_width = 2000,
        .output_height = 1000,
        .output_scale = 2,
        .output_transform = .normal,
        .has_fractional_scale = true,
        .fractional_scale = 150,
        .custom_resolution = null,
    });

    try std.testing.expectEqual(@as(u32, 1000), configured.destination_width);
    try std.testing.expectEqual(@as(u32, 500), configured.destination_height);
    try std.testing.expectEqual(@as(u32, 1250), configured.buffer_width);
    try std.testing.expectEqual(@as(u32, 625), configured.buffer_height);
    try std.testing.expectEqual(@as(i32, 1), configured.buffer_scale);
}

test "zero configure axes preserve physical pixels at fractional and integer scales" {
    var input = SurfaceConfigurationInput{
        .configure_width = 0,
        .configure_height = 0,
        .output_width = 3840,
        .output_height = 2160,
        .output_scale = 2,
        .output_transform = .normal,
        .has_fractional_scale = true,
        .fractional_scale = 150,
        .custom_resolution = null,
        .render_scale = 0.5,
    };
    for ([_][3]u32{ .{ 150, 3072, 1728 }, .{ 180, 2560, 1440 }, .{ 0, 1920, 1080 } }) |row| {
        input.has_fractional_scale = row[0] != 0;
        input.fractional_scale = if (row[0] == 0) null else row[0];
        const result = computeSurfaceConfiguration(input);
        try std.testing.expectEqual(1920, result.buffer_width);
        try std.testing.expectEqual(1080, result.buffer_height);
        try std.testing.expectEqual(row[1], result.destination_width);
        try std.testing.expectEqual(row[2], result.destination_height);
    }
}

test "rotated partial configure uses physical mode only on the unspecified axis" {
    var input = SurfaceConfigurationInput{
        .configure_width = 0,
        .configure_height = 800,
        .output_width = 3840,
        .output_height = 2160,
        .output_scale = 2,
        .output_transform = .@"90",
        .has_fractional_scale = true,
        .fractional_scale = 150,
        .custom_resolution = null,
        .render_scale = 0.5,
    };
    const portrait = computeSurfaceConfiguration(input);
    try std.testing.expectEqual(1080, portrait.buffer_width);
    try std.testing.expectEqual(500, portrait.buffer_height);
    try std.testing.expectEqual(1728, portrait.destination_width);
    try std.testing.expectEqual(800, portrait.destination_height);

    input.output_transform = .@"270";
    input.configure_width = 800;
    input.configure_height = 0;
    input.fractional_scale = 180;
    input.output_width = 3844; // A logical round trip would lose one physical pixel.
    const fractional = computeSurfaceConfiguration(input);
    try std.testing.expectEqual(600, fractional.buffer_width);
    try std.testing.expectEqual(1922, fractional.buffer_height);
    try std.testing.expectEqual(800, fractional.destination_width);
    try std.testing.expectEqual(2562, fractional.destination_height);

    input.has_fractional_scale = false;
    input.fractional_scale = null;
    const integer = computeSurfaceConfiguration(input);
    try std.testing.expectEqual(800, integer.buffer_width);
    try std.testing.expectEqual(1922, integer.buffer_height);
    try std.testing.expectEqual(800, integer.destination_width);
    try std.testing.expectEqual(1922, integer.destination_height);
}

test "integer buffers align odd fallback axes unless a viewport handles sizing" {
    var input = SurfaceConfigurationInput{
        .configure_width = 0,
        .configure_height = 0,
        .output_width = 1365,
        .output_height = 768,
        .output_scale = 2,
        .output_transform = .normal,
        .has_fractional_scale = false,
        .fractional_scale = null,
        .custom_resolution = null,
    };
    const initial = computeSurfaceConfiguration(input);
    try std.testing.expectEqual(2, initial.buffer_scale);
    try std.testing.expectEqual(682, initial.destination_width);
    try std.testing.expectEqual(1364, initial.buffer_width);
    try std.testing.expectEqual(768, initial.buffer_height);

    input.configure_height = 301;
    const partial = computeSurfaceConfiguration(input);
    try std.testing.expectEqual(1364, partial.buffer_width);
    try std.testing.expectEqual(602, partial.buffer_height);

    input.configure_width = 301;
    input.configure_height = 0;
    for ([_]wl.Output.Transform{ .@"90", .@"270" }) |transform| {
        input.output_transform = transform;
        input.has_fractional_scale = false;
        const rotated = computeSurfaceConfiguration(input);
        try std.testing.expectEqual(602, rotated.buffer_width);
        try std.testing.expectEqual(1364, rotated.buffer_height);
        try std.testing.expectEqual(682, rotated.destination_height);

        input.has_fractional_scale = true;
        const viewport = computeSurfaceConfiguration(input);
        try std.testing.expectEqual(1, viewport.buffer_scale);
        try std.testing.expectEqual(1365, viewport.buffer_height);
    }
}

test "decimal render factors tolerate one ULP below an even boundary" {
    try std.testing.expectEqual(1008, renderDimension(1440, try parseRenderScale("0.7")));
    try std.testing.expectEqual(928, renderDimension(1600, try parseRenderScale("0.58")));
    try std.testing.expectEqual(960, renderDimension(1920, try parseRenderScale("0.49999999999999994")));
    try std.testing.expectEqual(1006, renderDimension(1440, 0.699999999));
    try std.testing.expectEqual(0.5, try parseRenderScale("5e-1"));
}

test "relative render dimensions round down to pairs only below native" {
    for ([_][4]u32{
        .{ 3840, 2160, 1920, 1080 },
        .{ 2560, 1440, 1280, 720 },
        .{ 1920, 1080, 960, 540 },
        .{ 1919, 1079, 958, 538 },
        .{ 3, 2, 2, 2 },
    }) |row| {
        try std.testing.expectEqual(row[2], renderDimension(row[0], 0.5));
        try std.testing.expectEqual(row[3], renderDimension(row[1], 0.5));
        try std.testing.expectEqual(row[0], renderDimension(row[0], 1.0));
    }
    try std.testing.expectEqual(0, renderDimension(0, 0.25));
    try std.testing.expectEqual(1, renderDimension(1, 0.25));
    try std.testing.expectEqual(2, renderDimension(7, 0.25));
}

test "relative sizing follows backing scale, transform and logical destination" {
    var input = SurfaceConfigurationInput{
        .configure_width = 0,
        .configure_height = 0,
        .output_width = 3840,
        .output_height = 2160,
        .output_scale = 2,
        .output_transform = .@"90",
        .has_fractional_scale = false,
        .fractional_scale = null,
        .custom_resolution = null,
        .render_scale = 0.75,
    };
    const rotated = computeSurfaceConfiguration(input);
    try std.testing.expectEqual(1620, rotated.buffer_width);
    try std.testing.expectEqual(2880, rotated.buffer_height);
    try std.testing.expectEqual(1080, rotated.destination_width);
    try std.testing.expectEqual(1920, rotated.destination_height);
    try std.testing.expectEqual(1, rotated.buffer_scale);
    input.has_fractional_scale = true;
    try std.testing.expectEqualDeep(rotated, computeSurfaceConfiguration(input));
    input.has_fractional_scale = false;
    input.render_scale = 1.0;
    const native = computeSurfaceConfiguration(input);
    try std.testing.expectEqual(2160, native.buffer_width);
    try std.testing.expectEqual(2, native.buffer_scale);

    input.configure_width = 1535;
    input.configure_height = 863;
    input.has_fractional_scale = true;
    input.fractional_scale = 150;
    input.render_scale = 0.5;
    const fractional = computeSurfaceConfiguration(input);
    try std.testing.expectEqual(958, fractional.buffer_width);
    try std.testing.expectEqual(538, fractional.buffer_height);
    try std.testing.expectEqual(1535, fractional.destination_width);
    try std.testing.expectEqual(863, fractional.destination_height);
    try std.testing.expectEqual(1, fractional.buffer_scale);
    input.fractional_scale = 180;
    try std.testing.expectEqual(1150, computeSurfaceConfiguration(input).buffer_width);
}

test "custom render resolution keeps the compositor's fullscreen destination" {
    for ([_]?u32{ null, 120, 150 }) |fractional_scale| {
        const configured = computeSurfaceConfiguration(.{
            .configure_width = 1920,
            .configure_height = 1080,
            .output_width = 3840,
            .output_height = 2160,
            .output_scale = if (fractional_scale == @as(?u32, 120)) 1 else 2,
            .output_transform = .normal,
            .has_fractional_scale = fractional_scale != null,
            .fractional_scale = fractional_scale,
            .custom_resolution = .{ .width = 801, .height = 601 },
        });

        try std.testing.expectEqual(@as(u32, 1920), configured.destination_width);
        try std.testing.expectEqual(@as(u32, 1080), configured.destination_height);
        try std.testing.expectEqual(@as(u32, 801), configured.buffer_width);
        try std.testing.expectEqual(@as(u32, 601), configured.buffer_height);
        try std.testing.expectEqual(@as(i32, 1), configured.buffer_scale);
    }
}

const Layer = enum {
    background,
    bottom,
    top,
    overlay,

    pub fn toWlr(self: Layer) zwlr.LayerShellV1.Layer {
        return switch (self) {
            .background => .background,
            .bottom => .bottom,
            .top => .top,
            .overlay => .overlay,
        };
    }
};

const OutputConfig = struct {
    id: ?[]const u8 = null,
    resolution: ?Resolution = null,
    render_scale: ?f64 = null,
    frame_rate: ?u32 = null,
    layer: Layer = .background,
};

// Global storage for output configurations parsed from CLI
var global_output_configs = std.ArrayListUnmanaged(OutputConfig){};

const OutputConfigCLI = struct {
    pub fn parse(str: []const u8) !OutputConfigCLI {
        const allocator = std.heap.c_allocator;
        const config = try parseOutputConfigString(allocator, str);
        errdefer if (config.id) |id| allocator.free(id);
        try global_output_configs.append(allocator, config);
        return .{};
    }
};

var cli_channels = channels.empty;
const ChannelCLI = struct {
    pub fn parse(str: []const u8) !ChannelCLI {
        try channels.add(&cli_channels, str);
        return .{};
    }
};

fn validateChannels(opts: Options, is_managed: bool) !void {
    if (opts.common != null and (is_managed or opts.pipeline != null or opts.demo)) return error.StandaloneCommon;
    if (!channels.hasAny(cli_channels)) return;
    if (is_managed) {
        if (!opts.@"audio-reactive") return error.ManagedChannels;
        for (cli_channels) |spec| if (spec.source != .none and spec.source != .audio)
            return error.ManagedChannels;
    }
    if (opts.pipeline != null) return error.PipelineChannels;
    if (opts.demo) return error.DemoChannels;
    for (cli_channels) |spec| if (spec.source == .buffer) return error.BufferRequiresPipeline;
}

// A render override is not an output selector. Split only the size and fps
// fields: the remaining bytes are the exact connector name, never an alias.
var render_overrides = std.ArrayListUnmanaged(OutputConfig){};
const RenderOverrideCLI = struct {
    pub fn parse(str: []const u8) !RenderOverrideCLI {
        const size_end = std.mem.indexOfScalar(u8, str, ':') orelse return error.InvalidRenderOverride;
        const cap_end = std.mem.indexOfScalarPos(u8, str, size_end + 1, ':') orelse return error.InvalidRenderOverride;
        const size = str[0..size_end];
        const cap = str[size_end + 1 .. cap_end];
        const name = str[cap_end + 1 ..];
        if (name.len == 0 or (size.len == 0 and cap.len == 0)) return error.InvalidRenderOverride;
        const fps = if (cap.len != 0) try std.fmt.parseInt(u32, cap, 10) else null;
        if (fps == 0) return error.FrameRateMustBePositive;
        const prefix = "render-scale=";
        const relative = std.mem.startsWith(u8, size, prefix);
        const resolution = if (size.len != 0 and !relative) try parseResolution(size) else null;
        const factor = if (relative) try parseRenderScale(size[prefix.len..]) else null;
        const a = std.heap.c_allocator;
        const id = try a.dupe(u8, name);
        errdefer a.free(id);
        try render_overrides.append(a, .{ .id = id, .resolution = resolution, .render_scale = factor, .frame_rate = fps });
        return .{};
    }
};

const Options = struct {
    backend: ?[]const u8 = null,
    @"feed-dir": ?[]const u8 = null,
    @"window-id": ?[]const u8 = null,
    demo: bool = false,
    pipeline: ?[]const u8 = null,
    bundle: ?[]const u8 = null,
    @"managed-bundle": ?[]const u8 = null,
    channel: ChannelCLI = .{},
    common: ?[]const u8 = null,
    output: OutputConfigCLI = .{}, // Dummy field to trigger parsing
    @"all-displays": bool = false, // Explicit only on the private managed interface.
    @"audio-recipe": ?[]const u8 = null,
    @"audio-recipe-strength": ?f64 = null,
    @"render-override": RenderOverrideCLI = .{},
    @"frame-rate": ?u32 = null,
    @"render-frames": ?[]const u8 = null,
    @"audio-wav": ?[]const u8 = null,
    duration: ?f64 = null,
    @"raw-rgba": bool = false,
    resolution: ?[]const u8 = null,
    @"render-scale": ?[]const u8 = null,
    opacity: ?f32 = null,
    brightness: ?[]const u8 = null,
    @"audio-reactive": bool = false,
    @"beat-clock": ?BeatClockPort = null,
    @"no-audio": bool = false,
    screensaver: bool = false,
    @"dismiss-on-input": bool = false,
    @"internal-quiet-profile": ?[:0]const u8 = null,
    @"internal-quiet-baseline": ?[]const u8 = null,
    @"audio-target": ?[]const u8 = null,
    @"audio-app": ?[]const u8 = null,
    @"audio-capture": ?[]const u8 = null,
    @"audio-time-reactive": bool = false,
    @"audio-time-strength": ?f64 = null,
    @"audio-visual-reactive": bool = false,
    @"audio-visual-strength": ?f64 = null,
    @"audio-visual-style": ?[]const u8 = null,
    @"audio-debug": bool = false,
    @"audio-overlay": bool = false,
    @"list-effects": bool = false,
    @"list-recipes": bool = false,
    @"list-styles": bool = false,
    help: bool = false,
};

const Backend = enum { auto, wayland, x11 };

const BeatClockPort = struct {
    value: u16,

    pub fn parse(text: []const u8) !BeatClockPort {
        for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidBeatClockPort;
        const port = std.fmt.parseInt(u16, text, 10) catch return error.InvalidBeatClockPort;
        if (port < 1024) return error.InvalidBeatClockPort;
        return .{ .value = port };
    }
};

// zig-args options have either zero or one required value. Supply an inline
// default for the bare --beat-clock form without consuming a shader path.
fn CliIterator(comptime Item: type) type {
    return struct {
        remaining: []const Item,
        raw: bool = false,
        required_value: bool = false,

        fn asSlice(item: Item) [:0]const u8 {
            return if (Item == [:0]const u8) item else std.mem.span(item);
        }

        pub fn next(self: *@This()) ?[:0]const u8 {
            if (self.remaining.len == 0) return null;
            const item = asSlice(self.remaining[0]);
            self.remaining = self.remaining[1..];
            if (self.raw) return item;
            if (self.required_value) {
                self.required_value = false;
                return item;
            }
            if (std.mem.eql(u8, item, "--")) self.raw = true;
            if (!std.mem.startsWith(u8, item, "--") or std.mem.indexOfScalar(u8, item, '=') != null) return item;
            if (std.mem.eql(u8, item, "--beat-clock")) {
                const candidate = if (self.remaining.len > 0) asSlice(self.remaining[0]) else "";
                const digits = if (std.mem.startsWith(u8, candidate, "-") or std.mem.startsWith(u8, candidate, "+")) candidate[1..] else candidate;
                if (digits.len == 0 or std.mem.indexOfNone(u8, digits, "0123456789") != null)
                    return std.fmt.comptimePrint("--beat-clock={d}", .{beat_clock.default_port});
            }
            inline for (std.meta.fields(Options)) |field| {
                if (field.type != bool and std.mem.eql(u8, item[2..], field.name)) self.required_value = true;
            }
            return item;
        }
    };
}

fn parseWindowId(text: []const u8) !u32 {
    const hex = std.ascii.startsWithIgnoreCase(text, "0x");
    const digits = if (hex) text[2..] else text;
    if (digits.len == 0) return error.InvalidWindowId;
    for (digits) |digit| {
        if (!(if (hex) std.ascii.isHex(digit) else std.ascii.isDigit(digit))) return error.InvalidWindowId;
    }
    const xid = std.fmt.parseInt(u32, digits, if (hex) 16 else 10) catch return error.InvalidWindowId;
    if (xid == 0) return error.InvalidWindowId;
    return xid;
}

fn resolveBackend(request: Backend, window: ?u32, wayland_display: []const u8, wayland_socket: []const u8, display: []const u8) !Backend {
    if (window != null) return if (request == .wayland) error.WindowRequiresX11 else .x11;
    if (request != .auto) return request;
    if (wayland_display.len != 0 or wayland_socket.len != 0) return .wayland;
    if (display.len != 0) return .x11;
    return error.NoDisplay;
}

test "backend selection honors explicit requests, existing XIDs and Wayland precedence" {
    try std.testing.expectEqual(.wayland, try resolveBackend(.auto, null, "wayland-1", "", ":1"));
    try std.testing.expectEqual(.wayland, try resolveBackend(.auto, null, "", "7", ":1"));
    try std.testing.expectEqual(.x11, try resolveBackend(.auto, null, "", "", ":1"));
    try std.testing.expectEqual(.x11, try resolveBackend(.x11, null, "wayland-1", "", ""));
    try std.testing.expectEqual(.wayland, try resolveBackend(.wayland, null, "", "", ":1"));
    try std.testing.expectEqual(.x11, try resolveBackend(.auto, 1, "wayland-1", "", ":1"));
    try std.testing.expectError(error.WindowRequiresX11, resolveBackend(.wayland, 1, "", "", ":1"));
    try std.testing.expectError(error.NoDisplay, resolveBackend(.auto, null, "", "", ""));
}

test "window ID accepts only positive decimal or hexadecimal uint32" {
    try std.testing.expectEqual(42, try parseWindowId("42"));
    try std.testing.expectEqual(42, try parseWindowId("0X2a"));
    try std.testing.expectEqual(0xffffffff, try parseWindowId("0xffffffff"));
    for ([_][]const u8{ "0", "0x0", "", "0x", "4294967296", "0x100000000", "0xgg", "0b1", "1_2", "-1", "+1", " 1", "1 " }) |bad|
        try std.testing.expectError(error.InvalidWindowId, parseWindowId(bad));
}

const ListMode = enum {
    effects,
    recipes,
    styles,

    fn flag(self: ListMode) []const u8 {
        return switch (self) {
            .effects => "--list-effects",
            .recipes => "--list-recipes",
            .styles => "--list-styles",
        };
    }
};

const ListResolution = union(enum) {
    none,
    mode: ListMode,
    conflict: []const u8,
};

fn resolveListMode(opts: Options, positionals: []const []const u8, has_outputs: bool, has_overrides: bool, has_channels: bool) ListResolution {
    const count: usize = @as(usize, @intFromBool(opts.@"list-effects")) +
        @as(usize, @intFromBool(opts.@"list-recipes")) +
        @as(usize, @intFromBool(opts.@"list-styles"));
    if (count == 0) return .none;
    if (count == 3) return .{ .conflict = "cannot combine --list-effects, --list-recipes, and --list-styles" };
    if (count == 2) {
        if (opts.@"list-effects" and opts.@"list-recipes") return .{ .conflict = "cannot combine --list-effects with --list-recipes" };
        if (opts.@"list-effects" and opts.@"list-styles") return .{ .conflict = "cannot combine --list-effects with --list-styles" };
        return .{ .conflict = "cannot combine --list-recipes with --list-styles" };
    }
    const mode: ListMode = if (opts.@"list-effects") .effects else if (opts.@"list-recipes") .recipes else .styles;
    if (opts.@"render-frames" != null or opts.@"audio-wav" != null or opts.duration != null or opts.@"raw-rgba") {
        return .{ .conflict = switch (mode) {
            .effects => "--list-effects cannot be combined with --render-frames, --audio-wav, --duration or --raw-rgba",
            .recipes => "--list-recipes cannot be combined with --render-frames, --audio-wav, --duration or --raw-rgba",
            .styles => "--list-styles cannot be combined with --render-frames, --audio-wav, --duration or --raw-rgba",
        } };
    }
    const has_other_options = positionals.len != 0 or has_outputs or has_overrides or has_channels or
        opts.backend != null or opts.@"feed-dir" != null or opts.@"window-id" != null or opts.demo or opts.pipeline != null or
        opts.bundle != null or opts.@"managed-bundle" != null or opts.common != null or opts.@"all-displays" or
        opts.@"audio-recipe" != null or opts.@"audio-recipe-strength" != null or opts.@"frame-rate" != null or
        opts.resolution != null or opts.@"render-scale" != null or opts.opacity != null or opts.brightness != null or
        opts.@"audio-reactive" or opts.@"beat-clock" != null or opts.@"no-audio" or opts.screensaver or
        opts.@"dismiss-on-input" or opts.@"internal-quiet-profile" != null or opts.@"internal-quiet-baseline" != null or
        opts.@"audio-target" != null or opts.@"audio-app" != null or opts.@"audio-capture" != null or opts.@"audio-time-reactive" or
        opts.@"audio-time-strength" != null or opts.@"audio-visual-reactive" or opts.@"audio-visual-strength" != null or
        opts.@"audio-visual-style" != null or opts.@"audio-debug" or opts.@"audio-overlay";
    if (has_other_options) {
        return .{ .conflict = switch (mode) {
            .effects => "--list-effects cannot be combined with other options or shader inputs",
            .recipes => "--list-recipes cannot be combined with other options or shader inputs",
            .styles => "--list-styles cannot be combined with other options or shader inputs",
        } };
    }
    return .{ .mode = mode };
}

fn resolveFrameOptions(opts: Options, is_managed: bool, has_outputs: bool, has_overrides: bool) !?render_frames.Options {
    if ((opts.@"list-effects" or opts.@"list-recipes" or opts.@"list-styles") and
        (opts.@"render-frames" != null or opts.@"audio-wav" != null or opts.duration != null or opts.@"raw-rgba"))
        return error.ListEffectsWithOfflineFlags;
    const dimensions = opts.@"render-frames" orelse {
        if (opts.@"audio-wav" != null or opts.duration != null or opts.@"raw-rgba") return error.OfflineFlagsRequireRenderFrames;
        return null;
    };
    if (is_managed or opts.backend != null or opts.@"feed-dir" != null or opts.@"window-id" != null or opts.@"managed-bundle" != null or opts.@"all-displays" or has_outputs or has_overrides or
        opts.resolution != null or opts.@"render-scale" != null or opts.screensaver or opts.@"dismiss-on-input" or
        opts.@"internal-quiet-profile" != null or opts.@"internal-quiet-baseline" != null or opts.pipeline != null or opts.demo or
        opts.@"beat-clock" != null or opts.@"audio-target" != null or opts.@"audio-app" != null or opts.@"audio-capture" != null or opts.@"audio-debug" or opts.@"audio-overlay") return error.LiveFlagsWithRenderFrames;
    if (opts.duration == null and opts.@"audio-wav" == null) return error.MissingFrameDuration;
    const size = parseResolution(dimensions) catch return error.InvalidFrameSize;
    if (size.width < 16 or size.height < 16 or @max(size.width, size.height) > 7680 or @min(size.width, size.height) > 4320)
        return error.InvalidFrameSize;
    const fps = opts.@"frame-rate" orelse 60;
    if (fps < 1 or fps > 240) return error.InvalidOfflineFrameRate;
    return .{
        .size = .{ .width = size.width, .height = size.height },
        .fps = fps,
        .duration_frames = if (opts.duration) |duration| try render_frames.durationFrames(duration, fps) else null,
        .audio_wav = opts.@"audio-wav",
        .raw = opts.@"raw-rgba",
    };
}

test "list-effects, list-recipes, and list-styles reject conflicts and name the actual flag" {
    try std.testing.expectEqual(ListResolution{ .mode = .effects }, resolveListMode(.{ .@"list-effects" = true }, &.{}, false, false, false));
    try std.testing.expectEqual(ListResolution{ .mode = .recipes }, resolveListMode(.{ .@"list-recipes" = true }, &.{}, false, false, false));
    try std.testing.expectEqual(ListResolution{ .mode = .styles }, resolveListMode(.{ .@"list-styles" = true }, &.{}, false, false, false));
    try std.testing.expectEqual(ListResolution.none, resolveListMode(.{}, &.{}, false, false, false));

    const conflict_cases = [_]struct {
        opts: Options,
        pos: []const []const u8 = &.{},
        needles: []const []const u8,
    }{
        .{ .opts = .{ .@"list-recipes" = true, .@"list-styles" = true }, .needles = &.{ "--list-recipes", "--list-styles" } },
        .{ .opts = .{ .@"list-styles" = true, .@"list-effects" = true }, .needles = &.{ "--list-effects", "--list-styles" } },
        .{ .opts = .{ .@"list-effects" = true, .@"list-recipes" = true }, .needles = &.{ "--list-effects", "--list-recipes" } },
        .{ .opts = .{ .@"list-effects" = true, .@"list-recipes" = true, .@"list-styles" = true }, .needles = &.{ "--list-effects", "--list-recipes", "--list-styles" } },
        .{ .opts = .{ .@"list-recipes" = true, .demo = true }, .needles = &.{"--list-recipes"} },
        .{ .opts = .{ .@"list-recipes" = true, .@"feed-dir" = "feed" }, .needles = &.{"--list-recipes"} },
        .{ .opts = .{ .@"list-styles" = true, .@"raw-rgba" = true }, .needles = &.{ "--list-styles", "--raw-rgba" } },
        .{ .opts = .{ .@"list-recipes" = true, .@"render-frames" = "16x16", .duration = 1 }, .needles = &.{ "--list-recipes", "--render-frames" } },
        .{ .opts = .{ .@"list-effects" = true, .@"audio-wav" = "missing.wav" }, .needles = &.{ "--list-effects", "--audio-wav" } },
        .{ .opts = .{ .@"list-recipes" = true }, .pos = &.{"shader.glsl"}, .needles = &.{"--list-recipes"} },
        .{ .opts = .{ .@"list-styles" = true, .@"audio-reactive" = true }, .needles = &.{"--list-styles"} },
    };
    for (conflict_cases) |case| {
        const res = resolveListMode(case.opts, case.pos, false, false, false);
        try std.testing.expect(res == .conflict);
        for (case.needles) |needle| {
            try std.testing.expect(std.mem.indexOf(u8, res.conflict, needle) != null);
        }
    }
    try std.testing.expect(resolveListMode(.{ .@"list-recipes" = true }, &.{}, true, false, false) == .conflict);
    try std.testing.expect(resolveListMode(.{ .@"list-styles" = true }, &.{}, false, true, false) == .conflict);
    try std.testing.expect(resolveListMode(.{ .@"list-effects" = true }, &.{}, false, false, true) == .conflict);

    try std.testing.expect((try resolveFrameOptions(.{ .@"list-effects" = true }, false, false, false)) == null);
    try std.testing.expect((try resolveFrameOptions(.{ .@"list-recipes" = true }, false, false, false)) == null);
    try std.testing.expect((try resolveFrameOptions(.{ .@"list-styles" = true }, false, false, false)) == null);
    for ([_]Options{
        .{ .@"list-effects" = true, .@"render-frames" = "16x16", .duration = 1 },
        .{ .@"list-effects" = true, .@"audio-wav" = "missing.wav" },
        .{ .@"list-effects" = true, .duration = 1 },
        .{ .@"list-effects" = true, .@"raw-rgba" = true },
        .{ .@"list-recipes" = true, .@"render-frames" = "16x16", .duration = 1 },
        .{ .@"list-styles" = true, .@"raw-rgba" = true },
    }) |opts| try std.testing.expectError(error.ListEffectsWithOfflineFlags, resolveFrameOptions(opts, false, false, false));
}

test "render-frames CLI enforces offline mode, source of duration and frame bounds" {
    const base: Options = .{ .@"render-frames" = "4320x7680", .duration = 0.01 };
    const render = (try resolveFrameOptions(base, false, false, false)).?;
    try std.testing.expectEqual(60, render.fps);
    try std.testing.expectEqual(1, render.duration_frames.?);
    try std.testing.expect((try resolveFrameOptions(.{}, false, false, false)) == null);
    try std.testing.expectError(error.OfflineFlagsRequireRenderFrames, resolveFrameOptions(.{ .@"raw-rgba" = true }, false, false, false));
    try std.testing.expectError(error.LiveFlagsWithRenderFrames, resolveFrameOptions(base, true, false, false));
    try std.testing.expectError(error.LiveFlagsWithRenderFrames, resolveFrameOptions(base, false, true, false));
    try std.testing.expectError(error.LiveFlagsWithRenderFrames, resolveFrameOptions(base, false, false, true));
    try std.testing.expectError(error.LiveFlagsWithRenderFrames, resolveFrameOptions(.{ .@"render-frames" = "16x16", .screensaver = true }, false, false, false));
    try std.testing.expectError(error.LiveFlagsWithRenderFrames, resolveFrameOptions(.{ .@"render-frames" = "16x16", .backend = "x11" }, false, false, false));
    try std.testing.expectError(error.LiveFlagsWithRenderFrames, resolveFrameOptions(.{ .@"render-frames" = "16x16", .@"feed-dir" = "feed" }, false, false, false));
    try std.testing.expectError(error.LiveFlagsWithRenderFrames, resolveFrameOptions(.{ .@"render-frames" = "16x16", .@"window-id" = "1" }, false, false, false));
    try std.testing.expectError(error.MissingFrameDuration, resolveFrameOptions(.{ .@"render-frames" = "16x16" }, false, false, false));
    for ([_][]const u8{ "15x16", "7681x4320", "4321x4321", "320", "320x180x1" }) |bad|
        try std.testing.expectError(error.InvalidFrameSize, resolveFrameOptions(.{ .@"render-frames" = bad, .duration = 1 }, false, false, false));
    for ([_]u32{ 0, 241 }) |bad|
        try std.testing.expectError(error.InvalidOfflineFrameRate, resolveFrameOptions(.{ .@"render-frames" = "16x16", .duration = 1, .@"frame-rate" = bad }, false, false, false));
    for ([_]f64{ 0, -1, std.math.inf(f64), std.math.nan(f64) }) |bad|
        try std.testing.expectError(error.InvalidFrameDuration, resolveFrameOptions(.{ .@"render-frames" = "16x16", .duration = bad }, false, false, false));
}

// zig-args also accepts --boolean=value. This opt-in has no value spelling.
// Skip operands just as the parser does so a filename is not mistaken for it.
fn hasScreensaverValue(argv: []const [*:0]const u8) bool {
    var skip = false;
    for (argv) |arg_z| {
        if (skip) {
            skip = false;
            continue;
        }
        const arg = std.mem.span(arg_z);
        if (std.mem.eql(u8, arg, "--")) break;
        if (std.mem.startsWith(u8, arg, "--screensaver=")) return true;
        inline for (@typeInfo(Options).@"struct".fields) |field| {
            if (field.type != bool and std.mem.eql(u8, arg, "--" ++ field.name)) skip = true;
        }
    }
    return false;
}

fn validScreensaver(is_managed: bool, no_audio: bool, outputs: []const OutputConfig) bool {
    if (is_managed or !no_audio or outputs.len == 0) return false;
    for (outputs) |output| if (output.id == null or output.layer != .overlay) return false;
    return true;
}

test "screensaver is a bare opt-in on explicit standalone silent overlays only" {
    const overlays: []const OutputConfig = &.{ .{ .id = "one", .layer = .overlay }, .{ .id = "two", .layer = .overlay } };
    try std.testing.expect(validScreensaver(false, true, overlays));
    try std.testing.expect(!validScreensaver(true, true, overlays));
    try std.testing.expect(!validScreensaver(false, false, overlays));
    try std.testing.expect(!validScreensaver(false, true, &.{}));
    try std.testing.expect(!validScreensaver(false, true, &.{ overlays[0], .{ .id = "two" } }));
    try std.testing.expect(!hasScreensaverValue(&.{"--screensaver"}));
    try std.testing.expect(hasScreensaverValue(&.{"--screensaver="}));
    try std.testing.expect(hasScreensaverValue(&.{"--screensaver=true"}));
    try std.testing.expect(!hasScreensaverValue(&.{ "--pipeline", "--screensaver=true" }));
    try std.testing.expect(!hasScreensaverValue(&.{ "--", "--screensaver=true" }));
}

const RenderInput = union(enum) { demo, pipeline: []const u8, shader: []const u8, bundle: []const u8 };

const CliAudio = struct {
    capture: bool,
    mode: CaptureMode,
    time: TimeModulation,
    visual: VisualModulation,
    recipe: ?PostProcessConfig = null,
};

fn resolveCliAudio(opts: Options, input: RenderInput, is_managed: bool) !CliAudio {
    const time = opts.@"audio-time-strength" orelse 1.35;
    const visual = opts.@"audio-visual-strength" orelse 1.0;
    if (!validStrength(time, 10)) return error.InvalidTimeStrength;
    if (!validStrength(visual, 10)) return error.InvalidVisualStrength;
    if (opts.@"audio-recipe-strength") |value| {
        if (!validStrength(value, 1)) return error.InvalidRecipeStrength;
        if (opts.@"audio-recipe" == null) return error.MissingRecipe;
    }
    const modulation = opts.@"audio-time-reactive" or opts.@"audio-visual-reactive";
    const use_clock = opts.@"beat-clock" != null;
    const mode = try parseCaptureMode(opts.@"audio-capture" orelse "sink");
    if (opts.@"audio-app") |name| {
        if (!pipewire_app.validName(name)) return error.InvalidAudioAppName;
        if (opts.screensaver) return error.ScreensaverAudio;
        if (mode != .sink or opts.@"audio-target" != null) return error.ConflictingAudioAppOptions;
        if (!opts.@"audio-reactive") return error.AudioAppRequiresAudioReactive;
    }
    if (mode == .both and opts.@"audio-target" != null) return error.AmbiguousAudioTarget;
    if (opts.screensaver and (opts.@"audio-capture" != null or opts.@"audio-reactive" or opts.@"audio-target" != null))
        return error.ScreensaverAudio;
    if (is_managed and (opts.@"audio-overlay" or opts.@"audio-target" != null or
        (opts.@"audio-capture" != null and !opts.@"audio-reactive") or
        opts.@"audio-debug" or
        (modulation and !opts.@"audio-reactive" and !opts.@"no-audio" and !use_clock))) return error.InvalidManagedAudio;
    if (opts.@"audio-visual-style" != null and
        ((opts.@"no-audio" and !use_clock) or !opts.@"audio-visual-reactive")) return error.InactiveStyle;

    var result = CliAudio{
        .mode = mode,
        .capture = !opts.@"no-audio" and !opts.screensaver and (opts.@"audio-reactive" or
            (!use_clock and !is_managed and input != .bundle and !channels.hasAudio(cli_channels) and (input == .demo or modulation or opts.@"audio-overlay"))),
        .time = .{ .enabled = opts.@"audio-time-reactive", .strength = @floatCast(time) },
        .visual = .{
            .enabled = opts.@"audio-visual-reactive",
            .strength = @floatCast(visual),
            .style = if (opts.@"audio-visual-style") |style| VisualStyle.parse(style) orelse return error.InvalidStyle else .blend,
        },
    };
    if (opts.@"audio-recipe") |id| {
        if ((input != .shader and input != .bundle) or
            (!use_clock and (!opts.@"audio-reactive" or opts.@"no-audio"))) return error.InvalidRecipe;
        const effect = effects.PostProcessEffect.parseRecipeId(id) orelse return error.InvalidRecipe;
        result.recipe = .{
            .effect = effect,
            .strength = if (opts.@"audio-recipe-strength") |value| @floatCast(value) else std.math.clamp(effect.defaultStrength(), 0, 1),
        };
    }
    return result;
}

fn testCliAudio(args: []const [:0]const u8, managed_mode: bool) !CliAudio {
    var iter = CliIterator([:0]const u8){ .remaining = args };
    const parsed = try zig_args.parse(Options, &iter, std.testing.allocator, .silent);
    defer parsed.deinit();
    try validateChannels(parsed.options, managed_mode);
    const input: RenderInput = if (parsed.options.bundle) |path| .{ .bundle = path } else .{ .shader = "test.glsl" };
    return resolveCliAudio(parsed.options, input, managed_mode);
}

test "app playback is opt-in and works with the managed desktop capture spelling" {
    for ([_]bool{ false, true }) |managed_mode| {
        for ([_][:0]const u8{ "sink", "desktop" }) |mode| {
            const cli = try testCliAudio(&.{ "--audio-app", "App A", "--audio-reactive", "--audio-capture", mode }, managed_mode);
            try std.testing.expect(cli.capture and cli.mode == .sink);
        }
        try std.testing.expect(!(try testCliAudio(&.{ "--audio-reactive", "--audio-app", "App A", "--no-audio" }, managed_mode)).capture);
        try std.testing.expectError(error.AudioAppRequiresAudioReactive, testCliAudio(&.{ "--audio-app", "App A" }, managed_mode));
        for ([_][:0]const u8{ "", "\n", "\r", "\x00", "\x7f", "x" ** 129 }) |bad| {
            try std.testing.expectError(error.InvalidAudioAppName, testCliAudio(&.{ "--audio-reactive", "--audio-app", bad }, managed_mode));
        }
        for ([_][:0]const u8{ "both", "source" }) |mode| {
            try std.testing.expectError(error.ConflictingAudioAppOptions, testCliAudio(&.{ "--audio-reactive", "--audio-app", "App A", "--audio-capture", mode }, managed_mode));
        }
        try std.testing.expectError(error.InvalidCaptureMode, testCliAudio(&.{ "--audio-reactive", "--audio-app", "App A", "--audio-capture", "mic" }, managed_mode));
        try std.testing.expectError(error.ConflictingAudioAppOptions, testCliAudio(&.{ "--audio-reactive", "--audio-app", "App A", "--audio-target", "pin" }, managed_mode));
        try std.testing.expectError(error.ScreensaverAudio, testCliAudio(&.{ "--audio-reactive", "--audio-app", "App A", "--screensaver" }, managed_mode));
        try std.testing.expectError(error.EncounteredUnknownArgument, testCliAudio(&.{ "--audio-reactive", "--audio-app", "App A", "--audio-test" }, managed_mode));
    }
    try std.testing.expectError(error.LiveFlagsWithRenderFrames, resolveFrameOptions(.{ .@"render-frames" = "16x16", .@"audio-app" = "App A", .duration = 1 }, false, false, false));
}

test "beat-clock CLI preserves shader positionals and validates optional ports" {
    for ([_]struct { args: []const [:0]const u8, port: ?u16, shader: []const u8 }{
        .{ .args = &.{ "--beat-clock", "shader.glsl" }, .port = 41920, .shader = "shader.glsl" },
        .{ .args = &.{ "shader.glsl", "--beat-clock" }, .port = 41920, .shader = "shader.glsl" },
        .{ .args = &.{ "shader.glsl", "--beat-clock", "1024" }, .port = 1024, .shader = "shader.glsl" },
        .{ .args = &.{ "--beat-clock=65535", "123.glsl" }, .port = 65535, .shader = "123.glsl" },
        .{ .args = &.{ "--", "--beat-clock" }, .port = null, .shader = "--beat-clock" },
        .{ .args = &.{ "--common", "--beat-clock", "shader.glsl" }, .port = null, .shader = "shader.glsl" },
    }) |case| {
        var iter = CliIterator([:0]const u8){ .remaining = case.args };
        const parsed = try zig_args.parse(Options, &iter, std.testing.allocator, .silent);
        defer parsed.deinit();
        try std.testing.expectEqual(case.port, if (parsed.options.@"beat-clock") |p| p.value else null);
        try std.testing.expectEqual(@as(usize, 1), parsed.positionals.len);
        try std.testing.expectEqualStrings(case.shader, parsed.positionals[0]);
    }
    for ([_][]const [:0]const u8{ &.{ "--beat-clock", "0" }, &.{ "--beat-clock", "-124" }, &.{ "--beat-clock", "65536" }, &.{"--beat-clock=abc"}, &.{"--beat-clock="} }) |bad| {
        var iter = CliIterator([:0]const u8){ .remaining = bad };
        try std.testing.expectError(error.InvalidBeatClockPort, zig_args.parse(Options, &iter, std.testing.allocator, .silent));
    }
}

test "beat-clock is live only and never implicitly enables capture" {
    const opts: Options = .{ .@"beat-clock" = .{ .value = 41920 }, .@"render-frames" = "16x16", .duration = 1 };
    try std.testing.expectError(error.LiveFlagsWithRenderFrames, resolveFrameOptions(opts, false, false, false));
    for ([_]RenderInput{ .demo, .{ .shader = "s.glsl" }, .{ .pipeline = "p.toml" }, .{ .bundle = "b.ptbundle" } }) |input| {
        try std.testing.expect(!(try resolveCliAudio(.{ .@"beat-clock" = .{ .value = 41920 }, .@"audio-time-reactive" = true }, input, false)).capture);
    }
    try std.testing.expect((try testCliAudio(&.{ "--beat-clock", "--audio-reactive" }, false)).capture);
    try std.testing.expect(!(try testCliAudio(&.{ "--beat-clock", "--audio-reactive", "--no-audio" }, false)).capture);
    try std.testing.expect(!(try testCliAudio(&.{ "--beat-clock", "--audio-time-reactive" }, true)).capture);
    try std.testing.expect((try testCliAudio(&.{ "--beat-clock", "--no-audio", "--audio-recipe", "soft-glow" }, false)).recipe != null);
}

test "audio channels require explicit capture permission" {
    defer cli_channels = channels.empty;
    const args = [_][:0]const u8{ "--channel", "0=audio" };
    try std.testing.expect(!(try testCliAudio(&args, false)).capture);
    cli_channels = channels.empty;
    try std.testing.expect((try testCliAudio(&(.{"--audio-reactive"} ++ args), false)).capture);
    cli_channels = channels.empty;
    try std.testing.expect(!(try testCliAudio(&(.{ "--no-audio", "--audio-reactive" } ++ args), false)).capture);
    cli_channels = channels.empty;
    try std.testing.expect(!(try testCliAudio(&(args ++ .{ "--audio-overlay", "--audio-time-reactive" }), false)).capture);
    cli_channels = channels.empty;
    try std.testing.expectError(error.ManagedChannels, testCliAudio(&args, true));
    cli_channels = channels.empty;
    try std.testing.expect((try testCliAudio(&(.{ "--audio-reactive", "--audio-capture", "both" } ++ args), true)).capture);
    cli_channels = channels.empty;
    try std.testing.expectError(error.ManagedChannels, testCliAudio(&(.{ "--audio-reactive", "--channel", "1=noise-gray-256" } ++ args), true));
}

test "CLI channels collect distinct slots and require standalone shaders" {
    defer cli_channels = channels.empty;
    try std.testing.expectError(error.BufferRequiresPipeline, testCliAudio(&.{ "--channel", "0=buffer:A" }, false));
    cli_channels = channels.empty;
    try std.testing.expectError(error.StandaloneCommon, testCliAudio(&.{ "--common", "x" }, true));
    const args = [_][:0]const u8{ "--channel", "0=noise-rgba-256", "--channel", "2=noise-gray-256" };
    _ = try testCliAudio(&(args ++ .{ "--audio-reactive", "--audio-recipe", "soft-glow" }), false);
    try std.testing.expectEqual(channels.NoiseKind.rgba_256, cli_channels[0].source.noise);
    try std.testing.expectEqual(channels.NoiseKind.gray_256, cli_channels[2].source.noise);
    cli_channels = channels.empty;
    try std.testing.expectError(error.DuplicateChannelSlot, testCliAudio(&(args ++ .{ "--channel", "0=noise-rgba-64" }), false));
    cli_channels = channels.empty;
    try std.testing.expectError(error.ManagedChannels, testCliAudio(&args, true));
    cli_channels = channels.empty;
    try std.testing.expectError(error.PipelineChannels, testCliAudio(&(args ++ .{ "--pipeline", "p.toml" }), false));
    cli_channels = channels.empty;
    try std.testing.expectError(error.DemoChannels, testCliAudio(&(args ++ .{"--demo"}), false));
    cli_channels = channels.empty;
    try std.testing.expectError(error.ManagedChannels, testCliAudio(&.{ "--channel", "0=file=missing,local.png" }, true));
}

test "CLI audio strengths tune only explicitly selected responses" {
    for ([_]bool{ false, true }) |mode| {
        const plain = try testCliAudio(&.{"--audio-reactive"}, mode);
        try std.testing.expect(plain.capture and !plain.time.enabled and !plain.visual.enabled and plain.recipe == null);
        try std.testing.expectEqual(@as(f32, 1.35), plain.time.strength);
        try std.testing.expectEqual(@as(f32, 1), plain.visual.strength);
        const idle = try testCliAudio(&.{ "--audio-time-strength", "0", "--audio-visual-strength", "0" }, mode);
        try std.testing.expect(!idle.capture and !idle.time.enabled and !idle.visual.enabled);
        try std.testing.expectEqual(@as(f32, 0), idle.time.strength);
        try std.testing.expectEqual(@as(f32, 0), idle.visual.strength);
        const active = try testCliAudio(&.{ "--audio-reactive", "--audio-time-reactive", "--audio-time-strength", "2.5", "--audio-visual-reactive", "--audio-visual-strength", "1.75" }, mode);
        try std.testing.expect(active.capture and active.time.enabled and active.visual.enabled and active.recipe == null);
        try std.testing.expectEqual(@as(f32, 2.5), active.time.strength);
        try std.testing.expectEqual(@as(f32, 1.75), active.visual.strength);
    }
    try std.testing.expectError(error.InvalidManagedAudio, testCliAudio(&.{"--audio-time-reactive"}, true));
    try std.testing.expect((try testCliAudio(&.{"--audio-time-reactive"}, false)).capture);
}

test "capture direction is explicit and never overrides no-audio" {
    for ([_]bool{ false, true }) |managed_mode| {
        try std.testing.expectEqual(CaptureMode.sink, (try testCliAudio(&.{"--audio-reactive"}, managed_mode)).mode);
        inline for (.{ CaptureMode.sink, CaptureMode.source, CaptureMode.both }) |mode| {
            const args = [_][:0]const u8{ "--audio-reactive", "--audio-capture", @tagName(mode) };
            const enabled = try testCliAudio(&args, managed_mode);
            try std.testing.expect(enabled.capture and enabled.mode == mode);
            try std.testing.expect(!(try testCliAudio(&(.{"--no-audio"} ++ args), managed_mode)).capture);
            if (managed_mode) try std.testing.expectError(error.InvalidManagedAudio, testCliAudio(args[1..], true));
        }
        try std.testing.expectError(error.InvalidCaptureMode, testCliAudio(&.{ "--audio-reactive", "--audio-capture", "mic" }, managed_mode));
        try std.testing.expectError(error.AmbiguousAudioTarget, testCliAudio(&.{ "--audio-capture", "both", "--audio-target", "pin" }, managed_mode));
    }
    try std.testing.expectError(error.ScreensaverAudio, testCliAudio(&.{ "--screensaver", "--no-audio", "--audio-capture", "both" }, false));
    inline for (.{ "--audio-debug", "--audio-overlay" }) |flag|
        try std.testing.expectError(error.InvalidManagedAudio, testCliAudio(&.{ "--audio-reactive", flag }, true));
    try std.testing.expectError(error.InvalidManagedAudio, testCliAudio(&.{ "--audio-reactive", "--audio-target", "pin" }, true));
}

test "managed shader and bundle accept each recipe and visual style" {
    inline for (.{ .{}, .{ "--bundle", "test.ptbundle" } }) |input| {
        for (effects.postProcessEffectInfos()) |info| {
            // CLI parser takes sentinel-terminated arguments.
            const id = try std.testing.allocator.dupeZ(u8, info.effect.recipeId());
            defer std.testing.allocator.free(id);
            const recipe = (try testCliAudio(&(.{ "--audio-reactive", "--audio-recipe", id } ++ input), true)).recipe.?;
            try std.testing.expectEqual(info.effect, recipe.effect.?);
            try std.testing.expectEqual(std.math.clamp(info.strength.default, 0, 1), recipe.strength);
        }
        inline for (std.meta.tags(VisualStyle)) |style| {
            const result = try testCliAudio(&(.{ "--audio-reactive", "--audio-visual-reactive", "--audio-visual-style", @tagName(style) } ++ input), true);
            try std.testing.expect(result.capture and result.visual.enabled);
            try std.testing.expectEqual(style, result.visual.style);
        }
        try std.testing.expectError(error.InvalidManagedAudio, testCliAudio(&(.{"--audio-visual-reactive"} ++ input), true));
        try std.testing.expectError(error.InvalidManagedAudio, testCliAudio(&(.{ "--audio-visual-reactive", "--audio-visual-style", "heat" } ++ input), true));
    }
    try std.testing.expectError(error.InactiveStyle, testCliAudio(&.{ "--audio-visual-style", "blend" }, true));
    try std.testing.expectError(error.InactiveStyle, testCliAudio(&.{ "--no-audio", "--audio-visual-reactive", "--audio-visual-style", "blend" }, true));
    for ([_]bool{ false, true }) |is_managed| {
        try std.testing.expectError(error.InactiveStyle, testCliAudio(&.{ "--audio-reactive", "--audio-visual-style", "heat" }, is_managed));
        inline for (std.meta.tags(VisualStyle)) |style| {
            const result = try testCliAudio(&.{ "--audio-reactive", "--audio-visual-reactive", "--audio-visual-style", @tagName(style) }, is_managed);
            try std.testing.expect(result.capture and result.visual.enabled and result.visual.style == style);
        }
    }
    try std.testing.expectError(error.InvalidStyle, testCliAudio(&.{ "--audio-reactive", "--audio-visual-reactive", "--audio-visual-style", "invalid" }, true));
}

test "CLI Soft Glow scales energy and brightness without changing shader uniforms" {
    const payload = @import("audio.zig").UniformPayload.fromSnapshot(.{ .energy = 0.5, .brightness = 0.25 });
    const silence = @import("audio.zig").UniformPayload.fromSnapshot(.{});
    for ([_]bool{ false, true }) |mode| {
        const base = &[_][:0]const u8{ "--audio-reactive", "--audio-recipe", "soft-glow" };
        const configs = [_]CliAudio{
            try testCliAudio(base ++ .{ "--audio-recipe-strength", "0" }, mode),
            try testCliAudio(base, mode),
            try testCliAudio(base ++ .{ "--audio-recipe-strength", "1" }, mode),
        };
        for (configs, [_]f32{ 0, 0.70, 1 }) |config, expected| {
            try std.testing.expect(config.capture and !config.time.enabled and !config.visual.enabled);
            const pass = config.recipe.?;
            try std.testing.expect(pass.effect == .glow_grade);
            try std.testing.expectEqual(expected, pass.strength);
            const scaled = payload.withEffectStrength(pass.strength);
            try std.testing.expectEqual(expected * 0.5, scaled.energy());
            try std.testing.expectEqual(expected * 0.25, scaled.brightness());
            try std.testing.expectEqualDeep(silence, silence.withEffectStrength(pass.strength));
        }
    }
}

test "CLI rejects invalid strengths and conflicting recipes in either mode" {
    for ([_]bool{ false, true }) |mode| {
        const maximum = try testCliAudio(&.{ "--audio-reactive", "--audio-time-strength", "10", "--audio-visual-strength", "10" }, mode);
        try std.testing.expectEqual(@as(f32, 10), maximum.time.strength);
        try std.testing.expectEqual(@as(f32, 10), maximum.visual.strength);
        for ([_][:0]const u8{ "-0.1", "-0", "-1e-50", "-1e-999", "10.00000001", "3.4e38", "nan", "inf", "-inf", "1e999" }) |bad| {
            try std.testing.expectError(error.InvalidTimeStrength, testCliAudio(&.{ "--audio-time-strength", bad }, mode));
            try std.testing.expectError(error.InvalidVisualStrength, testCliAudio(&.{ "--audio-visual-strength", bad }, mode));
            try std.testing.expectError(error.InvalidRecipeStrength, testCliAudio(&.{ "--audio-reactive", "--audio-recipe", "soft-glow", "--audio-recipe-strength", bad }, mode));
        }
        try std.testing.expectError(error.InvalidRecipeStrength, testCliAudio(&.{ "--audio-reactive", "--audio-recipe", "soft-glow", "--audio-recipe-strength", "1.00000001" }, mode));
        try std.testing.expectError(error.MissingRecipe, testCliAudio(&.{ "--audio-recipe-strength", "0.5" }, mode));
        try std.testing.expectError(error.InvalidRecipe, testCliAudio(&.{ "--audio-recipe", "soft-glow" }, mode));
        try std.testing.expectError(error.InvalidRecipe, testCliAudio(&.{ "--no-audio", "--audio-reactive", "--audio-recipe", "soft-glow" }, mode));
    }
}

test "no-audio suppresses capture and returns silence despite modulation" {
    for ([_]bool{ false, true }) |mode| {
        const off = try testCliAudio(&.{ "--no-audio", "--audio-reactive", "--audio-time-reactive", "--audio-visual-reactive", "--audio-time-strength", "2", "--audio-visual-strength", "3" }, mode);
        try std.testing.expect(!off.capture);
        var analyzer = AudioAnalyzer.init(std.testing.allocator, .{ .enabled = off.capture });
        defer analyzer.deinit();
        try std.testing.expect(analyzer.supervisor == null);
        try std.testing.expectEqualDeep(@import("audio.zig").Snapshot{}, analyzer.snapshot());
    }
}

fn selectInput(demo: bool, pipeline: ?[]const u8, positionals: []const []const u8) !RenderInput {
    if (demo) {
        if (pipeline != null or positionals.len != 0) return error.ConflictingDemo;
        return .demo;
    }
    if (pipeline) |path| {
        if (positionals.len != 0) return error.ConflictingPipeline;
        return .{ .pipeline = path };
    }
    if (positionals.len != 1) return error.ExpectedShader;
    return .{ .shader = positionals[0] };
}

test "selectInput accepts exactly one of demo, pipeline, or shader" {
    try std.testing.expect((try selectInput(true, null, &.{})) == .demo);
    try std.testing.expectEqualStrings("p.toml", (try selectInput(false, "p.toml", &.{})).pipeline);
    try std.testing.expectEqualStrings("s.glsl", (try selectInput(false, null, &.{"s.glsl"})).shader);
    try std.testing.expectError(error.ConflictingDemo, selectInput(true, "p.toml", &.{}));
    try std.testing.expectError(error.ConflictingDemo, selectInput(true, null, &.{"s.glsl"}));
    try std.testing.expectError(error.ConflictingPipeline, selectInput(false, "p.toml", &.{"s.glsl"}));
    try std.testing.expectError(error.ExpectedShader, selectInput(false, null, &.{}));
    try std.testing.expectError(error.ExpectedShader, selectInput(false, null, &.{ "a", "b" }));
}

fn parseRenderScale(s: []const u8) !f64 {
    // parseFloat also accepts Zig literals with separators and hex notation.
    if (std.mem.indexOfNone(u8, s, "0123456789.eE+-") != null) return error.InvalidRenderScale;
    const factor = std.fmt.parseFloat(f64, s) catch return error.InvalidRenderScale;
    if (!std.math.isFinite(factor) or factor < 0.25 or factor > 1.0) return error.InvalidRenderScale;
    return factor;
}

fn parseDefaultSize(options: Options) !OutputConfig {
    if (options.@"render-scale") |s| {
        if (options.resolution != null) return error.ConflictingRenderSize;
        return .{ .render_scale = try parseRenderScale(s) };
    }
    return .{ .resolution = if (options.resolution) |s| try parseResolution(s) else null };
}

fn parseResolution(s: []const u8) !Resolution {
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    var it = std.mem.splitScalar(u8, trimmed, 'x');
    const width_str = it.next() orelse return error.InvalidResolutionFormat;
    const height_str = it.next() orelse return error.InvalidResolutionFormat;
    if (it.next() != null) return error.InvalidResolutionFormat;

    const width = std.fmt.parseInt(u32, width_str, 10) catch |err| switch (err) {
        error.InvalidCharacter => return error.InvalidResolutionValue,
        error.Overflow => return error.ResolutionOverflow,
    };
    const height = std.fmt.parseInt(u32, height_str, 10) catch |err| switch (err) {
        error.InvalidCharacter => return error.InvalidResolutionValue,
        error.Overflow => return error.ResolutionOverflow,
    };
    if (width == 0 or height == 0) return error.ResolutionMustBePositive;
    return .{ .width = width, .height = height };
}

fn parseOutputConfigString(allocator: Allocator, s: []const u8) !OutputConfig {
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    if (trimmed.len == 0) return error.OutputIdRequired;

    if (std.mem.indexOfScalar(u8, trimmed, '=') == null) {
        if (std.mem.indexOfScalar(u8, trimmed, ',') != null) return error.InvalidOutputConfig;
        return .{ .id = try allocator.dupe(u8, trimmed) };
    }

    var config: OutputConfig = .{};
    var seen_layer = false;
    errdefer if (config.id) |id| allocator.free(id);

    var it = std.mem.splitScalar(u8, trimmed, ',');
    while (it.next()) |raw_pair| {
        const pair = std.mem.trim(u8, raw_pair, " \t\r\n");
        if (pair.len == 0) return error.InvalidOutputConfig;

        var pair_it = std.mem.splitScalar(u8, pair, '=');
        const key = std.mem.trim(u8, pair_it.next() orelse return error.InvalidOutputConfig, " \t\r\n");
        const value = std.mem.trim(u8, pair_it.next() orelse return error.InvalidOutputConfig, " \t\r\n");
        if (pair_it.next() != null) return error.InvalidOutputConfig;

        if (std.mem.eql(u8, key, "id")) {
            if (value.len == 0) return error.OutputIdRequired;
            if (config.id != null) return error.DuplicateOutputId;
            config.id = try allocator.dupe(u8, value);
        } else if (std.mem.eql(u8, key, "resolution")) {
            if (config.resolution != null) return error.DuplicateResolution;
            config.resolution = try parseResolution(value);
        } else if (std.mem.eql(u8, key, "render-scale")) {
            if (config.render_scale != null) return error.DuplicateRenderScale;
            config.render_scale = try parseRenderScale(value);
        } else if (std.mem.eql(u8, key, "frame-rate")) {
            if (config.frame_rate != null) return error.DuplicateFrameRate;
            config.frame_rate = std.fmt.parseInt(u32, value, 10) catch |err| switch (err) {
                error.InvalidCharacter => return error.InvalidFrameRateValue,
                error.Overflow => return error.FrameRateOverflow,
            };
            if (config.frame_rate.? == 0) return error.FrameRateMustBePositive;
        } else if (std.mem.eql(u8, key, "layer")) {
            if (seen_layer) return error.DuplicateLayer;
            seen_layer = true;
            config.layer = std.meta.stringToEnum(Layer, value) orelse return error.UnknownLayer;
        } else {
            return error.UnknownOutputConfigKey;
        }
    }

    if (config.id == null) return error.OutputIdRequired;
    if (config.resolution != null and config.render_scale != null) return error.ConflictingRenderSize;
    return config;
}

fn applyOutputConfigDefaults(config: *OutputConfig, defaults: OutputConfig) void {
    if (config.resolution == null and config.render_scale == null) {
        config.resolution = defaults.resolution;
        config.render_scale = defaults.render_scale;
    }
    if (config.frame_rate == null) config.frame_rate = defaults.frame_rate;
}

fn findDuplicateOutputConfig(configs: []const OutputConfig) ?[]const u8 {
    for (configs, 0..) |config, i| {
        const id = config.id.?;
        for (configs[i + 1 ..]) |other| {
            if (std.mem.eql(u8, id, other.id.?)) return id;
        }
    }
    return null;
}

const OutputPolicy = struct {
    /// Empty means *all* outputs, not a snapshot of the startup names.
    explicit: []const OutputConfig,
    overrides: []const OutputConfig = &.{},
    defaults: OutputConfig,

    pub fn configFor(self: OutputPolicy, name: []const u8) ?OutputConfig {
        const all = self.explicit.len == 0;
        for (if (all) self.overrides else self.explicit) |sparse| {
            if (!std.mem.eql(u8, sparse.id.?, name)) continue;
            var config = sparse;
            applyOutputConfigDefaults(&config, self.defaults);
            return config;
        }
        return if (all) self.defaults else null;
    }
};

test "parseResolution parses trimmed positive dimensions" {
    const resolution = try parseResolution(" 1920x1080 ");
    try std.testing.expectEqual(@as(u32, 1920), resolution.width);
    try std.testing.expectEqual(@as(u32, 1080), resolution.height);
}

test "parseResolution rejects malformed or zero dimensions" {
    try std.testing.expectError(error.InvalidResolutionFormat, parseResolution("1920"));
    try std.testing.expectError(error.InvalidResolutionFormat, parseResolution("1920x1080x60"));
    try std.testing.expectError(error.InvalidResolutionValue, parseResolution("widex1080"));
    try std.testing.expectError(error.ResolutionMustBePositive, parseResolution("0x1080"));
    try std.testing.expectError(error.ResolutionMustBePositive, parseResolution("1920x0"));
}

test "parseOutputConfigString accepts explicit config and legacy output shorthand" {
    const allocator = std.testing.allocator;

    const explicit = try parseOutputConfigString(allocator, "id=DP-1,resolution=1920x1080,frame-rate=60");
    defer allocator.free(explicit.id.?);
    try std.testing.expectEqualStrings("DP-1", explicit.id.?);
    try std.testing.expectEqual(@as(u32, 1920), explicit.resolution.?.width);
    try std.testing.expectEqual(@as(u32, 1080), explicit.resolution.?.height);
    try std.testing.expectEqual(@as(u32, 60), explicit.frame_rate.?);

    const shorthand = try parseOutputConfigString(allocator, " HDMI-A-1 ");
    defer allocator.free(shorthand.id.?);
    try std.testing.expectEqualStrings("HDMI-A-1", shorthand.id.?);
    try std.testing.expectEqual(@as(?Resolution, null), shorthand.resolution);
    try std.testing.expectEqual(@as(?u32, null), shorthand.frame_rate);
}

test "parseOutputConfigString accepts and validates layer" {
    const allocator = std.testing.allocator;

    const with_layer = try parseOutputConfigString(allocator, "id=DP-1,layer=overlay");
    defer allocator.free(with_layer.id.?);
    try std.testing.expectEqual(Layer.overlay, with_layer.layer);

    const def = try parseOutputConfigString(allocator, "id=DP-1");
    defer allocator.free(def.id.?);
    try std.testing.expectEqual(Layer.background, def.layer);

    try std.testing.expectError(error.DuplicateLayer, parseOutputConfigString(allocator, "id=DP-1,layer=top,layer=overlay"));
    try std.testing.expectError(error.UnknownLayer, parseOutputConfigString(allocator, "id=DP-1,layer=sideways"));
}

test "parseOutputConfigString rejects ambiguous and duplicate fields" {
    const allocator = std.testing.allocator;

    try std.testing.expectError(error.OutputIdRequired, parseOutputConfigString(allocator, ""));
    try std.testing.expectError(error.OutputIdRequired, parseOutputConfigString(allocator, "resolution=1920x1080"));
    try std.testing.expectError(error.InvalidOutputConfig, parseOutputConfigString(allocator, "DP-1,HDMI-A-1"));
    try std.testing.expectError(error.DuplicateOutputId, parseOutputConfigString(allocator, "id=DP-1,id=HDMI-A-1"));
    try std.testing.expectError(error.DuplicateResolution, parseOutputConfigString(allocator, "id=DP-1,resolution=1920x1080,resolution=1280x720"));
    try std.testing.expectError(error.DuplicateFrameRate, parseOutputConfigString(allocator, "id=DP-1,frame-rate=60,frame-rate=30"));
    try std.testing.expectError(error.FrameRateMustBePositive, parseOutputConfigString(allocator, "id=DP-1,frame-rate=0"));
    try std.testing.expectError(error.ResolutionMustBePositive, parseOutputConfigString(allocator, "id=DP-1,resolution=0x1080"));
}

test "global and output render-scale accept only finite factors in range" {
    const a = std.testing.allocator;
    inline for (.{ "0.25", "0.5", "0.75", "1.0" }, 1..) |text, i| {
        const expected: f64 = @as(f64, @floatFromInt(i)) / 4;
        const defaults = try parseDefaultSize(.{ .@"render-scale" = text });
        try std.testing.expectEqual(expected, defaults.render_scale.?);
        const output = try parseOutputConfigString(a, "id=DP-1,render-scale=" ++ text ++ ",frame-rate=30");
        defer a.free(output.id.?);
        try std.testing.expectEqual(expected, output.render_scale.?);
        try std.testing.expectEqual(30, output.frame_rate.?);
    }
    inline for (.{ "", "-1", "0.0", "0.1", "0.24999", "1.0001", "1.5", "nan", "inf", "-Inf", "1e500", "0.5px", "0.5.0", "0.5_", "abc" }) |text| {
        try std.testing.expectError(error.InvalidRenderScale, parseDefaultSize(.{ .@"render-scale" = text }));
        try std.testing.expectError(error.InvalidRenderScale, parseOutputConfigString(a, "id=DP-1,render-scale=" ++ text));
    }
}

test "same scope render size conflicts include explicit native scale" {
    try std.testing.expectError(error.ConflictingRenderSize, parseDefaultSize(.{ .resolution = "800x600", .@"render-scale" = "1.0" }));
    const a = std.testing.allocator;
    try std.testing.expectError(error.ConflictingRenderSize, parseOutputConfigString(a, "id=A,resolution=800x600,render-scale=0.5"));
    try std.testing.expectError(error.ConflictingRenderSize, parseOutputConfigString(a, "render-scale=1,id=A,resolution=800x600"));
    try std.testing.expectError(error.DuplicateRenderScale, parseOutputConfigString(a, "id=A,render-scale=1,render-scale=0.5"));
}

test "output size replaces either global size without losing frame rate defaults" {
    const a = std.testing.allocator;
    const fixed = try parseOutputConfigString(a, "id=A,resolution=800x600");
    defer a.free(fixed.id.?);
    const relative = try parseOutputConfigString(a, "id=B,render-scale=0.75");
    defer a.free(relative.id.?);
    var policy = OutputPolicy{ .explicit = &.{ fixed, relative, .{ .id = "C" } }, .defaults = .{ .render_scale = 0.5, .frame_rate = 30 } };
    const first = policy.configFor("A").?;
    try std.testing.expectEqual(800, first.resolution.?.width);
    try std.testing.expect(first.render_scale == null);
    try std.testing.expectEqual(30, first.frame_rate.?);
    try std.testing.expectEqual(0.5, policy.configFor("C").?.render_scale.?);
    policy.defaults = .{ .resolution = fixed.resolution };
    const second = policy.configFor("B").?;
    try std.testing.expectEqual(0.75, second.render_scale.?);
    try std.testing.expect(second.resolution == null);
}

test "managed size field accepts relative or absolute size and preserves connector suffix" {
    const a = std.heap.c_allocator;
    defer {
        for (render_overrides.items) |config| a.free(config.id.?);
        render_overrides.deinit(a);
        render_overrides = .{};
    }
    _ = try RenderOverrideCLI.parse("render-scale=0.5:30:DP:1");
    _ = try RenderOverrideCLI.parse("800x600::DP-2");
    _ = try RenderOverrideCLI.parse(":20:DP-3");
    try std.testing.expectError(error.InvalidRenderScale, RenderOverrideCLI.parse("render-scale=nan::X"));
    const policy = OutputPolicy{ .explicit = &.{}, .overrides = render_overrides.items, .defaults = .{ .resolution = .{ .width = 640, .height = 480 } } };
    const config = policy.configFor("DP:1").?;
    try std.testing.expectEqual(0.5, config.render_scale.?);
    try std.testing.expect(config.resolution == null);
    try std.testing.expectEqual(30, config.frame_rate.?);
    try std.testing.expectEqual(800, policy.configFor("DP-2").?.resolution.?.width);
    try std.testing.expectEqual(640, policy.configFor("DP-3").?.resolution.?.width);
}

test "applyOutputConfigDefaults only fills missing values" {
    var config: OutputConfig = .{
        .id = "DP-1",
        .resolution = .{ .width = 1280, .height = 720 },
        .frame_rate = null,
    };

    applyOutputConfigDefaults(&config, .{ .resolution = .{ .width = 1920, .height = 1080 }, .frame_rate = 30 });
    try std.testing.expectEqual(@as(u32, 1280), config.resolution.?.width);
    try std.testing.expectEqual(@as(u32, 720), config.resolution.?.height);
    try std.testing.expectEqual(@as(u32, 30), config.frame_rate.?);
}

test "findDuplicateOutputConfig detects repeated output ids" {
    const configs = [_]OutputConfig{
        .{ .id = "DP-1" },
        .{ .id = "HDMI-A-1" },
        .{ .id = "DP-1" },
    };
    try std.testing.expectEqualStrings("DP-1", findDuplicateOutputConfig(&configs).?);

    const unique_configs = [_]OutputConfig{
        .{ .id = "DP-1" },
        .{ .id = "HDMI-A-1" },
    };
    try std.testing.expectEqual(@as(?[]const u8, null), findDuplicateOutputConfig(&unique_configs));
}

pub fn printUsage() !void {
    var buffer: [64]u8 = undefined;
    const stderr = std.debug.lockStderrWriter(&buffer);
    defer std.debug.unlockStderrWriter();

    try stderr.writeAll(
        \\Usage: papertoy [options] SHADER_FILE
        \\   or: papertoy --validate-glsl < SHADER_FILE (surfaceless; no playback)
        \\   or: papertoy --render-frames WxH [--frame-rate FPS] [--raw-rgba]
        \\                   [--audio-wav FILE] [--duration SECONDS] SHADER_FILE | --bundle FILE
        \\   or: papertoy [options] --pipeline PIPELINE_FILE
        \\   or: papertoy [options] --bundle FILE.ptbundle
        \\   or: papertoy [options] --demo
        \\
        \\Run a Shadertoy-compatible shader as an animated wallpaper on Wayland or X11.
        \\
        \\Arguments:
        \\  SHADER_FILE       The path to the shader file to render. This should be a GLSL
        \\                    fragment shader that is compatible with the Shadertoy API.
        \\Options:
        \\  --backend <name>  auto (default), wayland, or x11; auto prefers Wayland
        \\  --feed-dir <path> Publish a 640x360 Sitka wallpaper feed to <path>/<output>/feed.shm (Wayland only)
        \\  --window-id <XID> Render into an existing X11 window (decimal or 0x hex)
        \\                    Cannot be used with output selection, screensaver, or managed mode.
        \\  --demo            Render the bundled audio-reactive wallpaper (captures playback by default)
        \\  --pipeline <file> Use a TOML pipeline file instead of a direct shader path
        \\  --common <path>   Prepend shared GLSL to a standalone shader
        \\  --channel <spec>  Repeat for slots 0..3: 0=noise-rgba-256[,filter=linear,wrap=repeat,vflip=false]
        \\                    Sources: noise-rgba-256, noise-gray-256, noise-rgba-64, audio, path.png or file=path
        \\                    Audio defaults to clamp and requires --audio-reactive for capture
        \\  --output <config>  Configure individual outputs. Can be specified multiple times.
        \\                     Format: "id=<name>[,resolution=<WxH>|render-scale=<factor>][,frame-rate=<fps>][,layer=<layer>]"
        \\                     Compatibility shorthand: --output <name>
        \\                     Wayland layers: background, bottom, top, overlay (default: background)
        \\                     Example: --output "id=DP-1,frame-rate=60,layer=overlay"
        \\                     If not specified, renders on all available outputs.
        \\  --frame-rate <fps> Set a default frame rate for selected outputs (default: native)
        \\  --opacity <f>       Multiply final shader alpha by this value (0.0-1.0, default: 1.0)
        \\  --brightness <n>    Final wallpaper RGB percentage (0-100, default: 100); alpha unchanged
        \\  --resolution <WxH> Set a default render size in pixels; the result fills the output
        \\  --render-scale <factor> Render at 0.25 to 1.0 of native dimensions instead of --resolution
        \\  --audio-reactive   Enable audio-reactive shader inputs from PipeWire
        \\  --no-audio         Never open audio capture (overrides demo, pipeline and audio flags)
        \\  --beat-clock [PORT]  Sync shader pulses via UDP on 127.0.0.1 (default port 41920)
        \\                      Add --audio-reactive to also capture live spectral bands
        \\  --screensaver      Run a silent standalone fullscreen overlay. Wayland requires
        \\                     --no-audio and explicit layer=overlay outputs.
        \\  --dismiss-on-input Exit a screensaver on input after a 500 ms grace period
        \\
        \\  --audio-capture <mode> sink/desktop (playback, default), source (input), or both (mix)
        \\  --audio-app <name> With --audio-reactive, capture only this playback app; wait silently if absent
        \\  --audio-target <n> Set one PipeWire node name or serial (not with both)
        \\  --audio-time-reactive  Modulate iTime using audio energy for unmodified shaders
        \\  --audio-time-strength <f> Time strength from 0 to 10 (default: 1.35)
        \\  --audio-visual-reactive  Apply generic audio-driven coordinate and color modulation
        \\  --audio-visual-strength <f> Visual strength from 0 to 10 (default: 1.0)
        \\  --audio-recipe <id> Add one beat filter to a shader or bundle with --audio-reactive
        \\                     soft-glow, pulse-zoom, heat-shift, impact-flash, shock-ring
        \\                     prism-bloom, bass-ripple, kaleido-pulse, film-grain, radial-blur
        \\                     vignette-pulse, scanline-sync, chroma-split, zoom-twist
        \\                     velvet-pulse, horizon-sway
        \\  --audio-recipe-strength <f> Strength from 0 to 1 (default varies by recipe)
        \\  --audio-visual-style <s> Requires --audio-visual-reactive (default: blend)
    ++ "\n                     " ++ VisualStyle.names ++ "\n" ++
        \\  --audio-debug      Print live audio analyzer values to the terminal
        \\  --audio-overlay    Show Bass, Mid, Treble, Energy, kick dot, and beat-clock lock badge (standalone)
        \\  --render-frames WxH  Export RGBA8 frames without a display server or PipeWire (default: 60 fps)
        \\  --audio-wav FILE     Sync to mono/stereo PCM16 or float32 WAV
        \\  --duration SECONDS  Override WAV duration; required for silent export
        \\  --raw-rgba          Omit the frame stream's header (e.g. for ffmpeg)
        \\  --list-effects     List built-in postprocess effects and exit
        \\  --list-recipes     List beat recipes as tab-separated id, name, description and exit
        \\  --list-styles      List visual styles as tab-separated id, name, description and exit
        \\  --help             Show this help message
        \\
    );
}

pub fn writeRecipes(writer: anytype) !void {
    for (RenderParams.recipes, 0..) |maybe_effect, id| {
        const name = if (maybe_effect) |effect| effect.recipeId() else "shader-only";
        const desc = if (maybe_effect) |effect| effect.summary() else "no beat post-process filter; render base shader only";
        try writer.print("{d}\t{s}\t{s}\n", .{ id, name, desc });
    }
}

pub fn writeStyles(writer: anytype) !void {
    for (RenderParams.styles, 0..) |style, id| {
        try writer.print("{d}\t{s}\t{s}\n", .{ id, @tagName(style), style.description() });
    }
}

pub fn printRecipes() !void {
    var writer_buf: [512]u8 = undefined;
    var stdout = std.fs.File.stdout().writer(&writer_buf);
    try writeRecipes(&stdout.interface);
    try stdout.interface.flush();
}

pub fn printStyles() !void {
    var writer_buf: [512]u8 = undefined;
    var stdout = std.fs.File.stdout().writer(&writer_buf);
    try writeStyles(&stdout.interface);
    try stdout.interface.flush();
}

test "list-recipes and list-styles emit sorted tab-separated id, name, and description lines" {
    var recipe_buf: std.ArrayList(u8) = .empty;
    defer recipe_buf.deinit(std.testing.allocator);
    try writeRecipes(recipe_buf.writer(std.testing.allocator));
    var recipe_lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, recipe_buf.items, "\n"), '\n');
    var expected_recipe_id: usize = 0;
    while (recipe_lines.next()) |line| : (expected_recipe_id += 1) {
        var cols = std.mem.splitScalar(u8, line, '\t');
        const id_str = cols.next() orelse return error.TestUnexpectedResult;
        const name = cols.next() orelse return error.TestUnexpectedResult;
        const desc = cols.next() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(?[]const u8, null), cols.next());
        try std.testing.expectEqual(expected_recipe_id, try std.fmt.parseInt(usize, id_str, 10));
        try std.testing.expect(desc.len > 0);
        if (RenderParams.recipes[expected_recipe_id]) |effect| {
            try std.testing.expectEqualStrings(effect.recipeId(), name);
        } else {
            try std.testing.expectEqualStrings("shader-only", name);
        }
    }
    try std.testing.expectEqual(RenderParams.recipes.len, expected_recipe_id);
    try std.testing.expectEqual(@as(usize, 17), expected_recipe_id);
    try std.testing.expect(std.mem.indexOf(u8, recipe_buf.items, "15\tvelvet-pulse\t") != null);
    try std.testing.expect(std.mem.indexOf(u8, recipe_buf.items, "16\thorizon-sway\t") != null);

    var style_buf: std.ArrayList(u8) = .empty;
    defer style_buf.deinit(std.testing.allocator);
    try writeStyles(style_buf.writer(std.testing.allocator));
    var style_lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, style_buf.items, "\n"), '\n');
    var expected_style_id: usize = 0;
    while (style_lines.next()) |line| : (expected_style_id += 1) {
        var cols = std.mem.splitScalar(u8, line, '\t');
        const id_str = cols.next() orelse return error.TestUnexpectedResult;
        const name = cols.next() orelse return error.TestUnexpectedResult;
        const desc = cols.next() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(?[]const u8, null), cols.next());
        try std.testing.expectEqual(expected_style_id, try std.fmt.parseInt(usize, id_str, 10));
        try std.testing.expectEqualStrings(@tagName(RenderParams.styles[expected_style_id]), name);
        try std.testing.expect(desc.len > 0);
    }
    try std.testing.expectEqual(RenderParams.styles.len, expected_style_id);
    try std.testing.expectEqual(@as(usize, 9), expected_style_id);

    // Verify CLI flag parsing sets the boolean flags cleanly without positionals.
    for ([_]struct { flag: [:0]const u8, recipes: bool, styles: bool }{
        .{ .flag = "--list-recipes", .recipes = true, .styles = false },
        .{ .flag = "--list-styles", .recipes = false, .styles = true },
    }) |case| {
        var iter = CliIterator([:0]const u8){ .remaining = &.{case.flag} };
        const parsed = try zig_args.parse(Options, &iter, std.testing.allocator, .silent);
        defer parsed.deinit();
        try std.testing.expectEqual(case.recipes, parsed.options.@"list-recipes");
        try std.testing.expectEqual(case.styles, parsed.options.@"list-styles");
        try std.testing.expectEqual(@as(usize, 0), parsed.positionals.len);
    }
}

pub fn printEffects() !void {
    var writer_buf: [256]u8 = undefined;
    var stdout = std.fs.File.stdout().writer(&writer_buf);

    try stdout.interface.writeAll(
        \\Built-in postprocess effects:
        \\
    );
    for (effects.postProcessEffectInfos()) |info| {
        try stdout.interface.print(
            \\  {s} (recipe: {s})
            \\    {s}
            \\    drivers: {s}
            \\    use: {s}
            \\    strength: default {d:.2}, useful {d:.2}-{d:.2}
            \\
        , .{
            info.effect.configName(),
            info.effect.recipeId(),
            info.summary,
            info.drivers,
            info.good_use,
            info.strength.default,
            info.strength.useful_min,
            info.strength.useful_max,
        });
    }
    try stdout.interface.flush();
}

fn handleArgsError(err: zig_args.Error) !void {
    if (std.mem.eql(u8, err.option, "--beat-clock")) {
        std.log.err("--beat-clock requires a decimal port from 1024 to 65535 (or omit the port for 41920)", .{});
        return;
    }
    if (std.mem.eql(u8, err.option, "--channel")) {
        switch (err.kind) {
            .invalid_value => |value| {
                var slots = cli_channels;
                channels.add(&slots, value) catch |reason| {
                    std.log.err("invalid --channel '{s}': {s}; use each slot 0..3 once, e.g. 0=noise-rgba-256", .{ value, @errorName(reason) });
                    return;
                };
            },
            else => {},
        }
    }
    if (logOutputConfigArgsError(err)) {
        try printUsage();
        return;
    }

    std.log.err("failed parsing command line arguments: {f}", .{err});
    try printUsage();
}

fn logOutputConfigArgsError(err: zig_args.Error) bool {
    if (std.mem.eql(u8, err.option, "--render-override")) {
        switch (err.kind) {
            .invalid_value => |value| {
                std.log.err("invalid --render-override '{s}': expected [WxH|render-scale=<factor>]:[fps]:name; {s}", .{ value, outputConfigErrorMessage(error.InvalidRenderScale) });
                return true;
            },
            else => return false,
        }
    }
    if (!std.mem.eql(u8, err.option, "--output")) return false;

    switch (err.kind) {
        .invalid_value => |value| {
            const reparsed = parseOutputConfigString(std.heap.c_allocator, value) catch |parse_err| {
                std.log.err("invalid --output '{s}': {s}", .{ value, outputConfigErrorMessage(parse_err) });
                return true;
            };
            if (reparsed.id) |id| std.heap.c_allocator.free(id);
            return false;
        },
        else => return false,
    }
}

fn outputConfigErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidOutputConfig => "use --output <name> or --output \"id=<name>[,resolution=<WxH>|render-scale=<factor>][,frame-rate=<fps>][,layer=<layer>]\"",
        error.OutputIdRequired => "expected an output name or id=<name>",
        error.DuplicateFrameRate => "frame-rate was specified more than once",
        error.DuplicateLayer => "layer was specified more than once",
        error.DuplicateOutputId => "id was specified more than once",
        error.DuplicateResolution => "resolution was specified more than once",
        error.DuplicateRenderScale => "render-scale was specified more than once",
        error.InvalidRenderScale => "render-scale must be a finite number from 0.25 to 1.0",
        error.ConflictingRenderSize => "cannot combine resolution and render-scale at the same scope",
        error.InvalidResolutionFormat => "resolution must be in WxH form",
        error.InvalidResolutionValue => "resolution width and height must be integers",
        error.ResolutionOverflow => "resolution is too large",
        error.ResolutionMustBePositive => "resolution width and height must be positive",
        error.UnknownOutputConfigKey => "supported keys are id, resolution, render-scale, frame-rate, and layer",
        error.UnknownLayer => "layer must be one of: background, bottom, top, overlay",
        error.FrameRateOverflow => "frame-rate is too large",
        error.FrameRateMustBePositive => "frame-rate must be positive",
        else => "failed to parse output configuration",
    };
}

fn parseCaptureMode(mode: []const u8) !CaptureMode {
    if (std.mem.eql(u8, mode, "sink") or std.mem.eql(u8, mode, "desktop")) return .sink;
    if (std.mem.eql(u8, mode, "source")) return .source;
    if (std.mem.eql(u8, mode, "both")) return .both;
    return error.InvalidCaptureMode;
}

fn logPipelineParseError(pipeline_path: []const u8, diagnostic: *const PipelineParseDiagnostic, err: anyerror) void {
    if (diagnostic.message) |message| {
        if (diagnostic.line > 0) {
            std.log.err("{s}:{}: {s}", .{ pipeline_path, diagnostic.line, message });
        } else {
            std.log.err("{s}: {s}", .{ pipeline_path, message });
        }
    } else {
        std.log.err("failed to parse pipeline file {s}: {}", .{ pipeline_path, err });
    }
}

const FramePacing = struct {
    callback: *wl.Callback,
    target_frame_interval_ns: ?u64 = null,
    next_frame_time: u64 = 0,
    overlay_gate: screensaver.Gate = .{},
    resize_suspended: bool = false,

    fn configured(self: *const FramePacing, surface: *const WlrSurface) bool {
        // A failed resize consumed the last callback without swapping. Only
        // a fresh configure can wake this paper; no timer or busy retry.
        return if (self.resize_suspended) surface.hasConfiguration() else surface.pending_config != null;
    }

    fn due(self: *FramePacing, now_ns: u64, smallest_sleep: *?u64, render_frame: *bool, first: bool, covered: bool) bool {
        // Do not consume a callback or advance a deadline while covered. A
        // compositor may not have delivered a callback for the hidden surface.
        const decision = self.overlay_gate.step(covered, first);
        if (decision == .pause) return false;
        const forced = first or self.resize_suspended or decision == .refresh;
        if (!forced and !render_frame.*) return false;
        if (self.target_frame_interval_ns) |interval| {
            if (!forced and now_ns < self.next_frame_time) {
                const delay = self.next_frame_time - now_ns;
                smallest_sleep.* = @min(smallest_sleep.* orelse delay, delay);
                return false;
            }
            self.next_frame_time = now_ns + interval;
        }
        render_frame.* = false;
        return true;
    }
};

const Paper = struct {
    /// The allocator used for this paper's resources.
    allocator: Allocator,
    /// The Wayland surface associated with this paper.
    surface: *WlrSurface,
    /// The shader pipeline being rendered.
    pipeline: PipelineRunner,
    /// Context-local candidate during preparation; previous shader after activation.
    spare: ?*Shader = null,
    spare_runner: ?PipelineRunner = null,
    /// Global shader attributes (e.g. time, resolution).
    global_attributes: GlobalAttributes,
    audio_hud: ?overlay.Hud,
    clock_status: beat_clock.ClockStatus = .{},
    /// Whether a new frame should be rendered. True when a frame callback is received (vsync).
    render_frame: bool = false,
    /// Frame callback plus optional frame-rate cap for this surface.
    frame_pacing: FramePacing,
    presented: bool = false,
    overlay_observer: ?screensaver.File = null,
    overlay_claim: ?screensaver.File = null,
    // Kept during a make-before-break handoff, until we acquire the feed.
    pending_feed_dir: ?[]const u8,
    feed_retry: ?std.time.Timer = null,
    feed: ?feed_capture.Capture = null,

    fn startIfSelected(papers: *std.ArrayListUnmanaged(*Paper), allocator: Allocator, gl_display: *GLDisplay, registry: *const RegistryListener, output: *Output, policy: OutputPolicy, settings: WallpaperSettings) !void {
        const config = (try reservePaper(papers, allocator, output, policy)) orelse return;
        papers.appendAssumeCapacity(try create(allocator, gl_display, registry, output, config, settings));
    }

    pub fn create(
        allocator: Allocator,
        gl_display: *GLDisplay,
        registry: *const RegistryListener,
        output: *Output,
        config: OutputConfig,
        settings: WallpaperSettings,
    ) !*Paper {
        const self = try allocator.create(Paper);
        errdefer allocator.destroy(self);

        self.allocator = allocator;

        self.spare = null;
        self.spare_runner = null;
        self.presented = false;
        self.overlay_observer = null;
        self.overlay_claim = null;
        self.pending_feed_dir = settings.feed_dir;
        self.feed_retry = null;
        self.feed = null;
        self.surface = try WlrSurface.createEgl(
            allocator,
            gl_display,
            registry.compositor.?,
            registry.layer_shell_v1.?,
            registry.fractional_scale_manager_v1,
            registry.viewporter_v1,
            output,
            config,
            settings.dismiss_on_input,
        );

        errdefer self.surface.deinit();

        try self.surface.makeCurrent();

        self.global_attributes = GlobalAttributes.init();
        errdefer self.global_attributes.deinit();
        self.global_attributes.bind();

        var pipeline_configured = try PipelineConfig.withPostprocessPasses(
            settings.source,
            .{ .width = self.surface.width, .height = self.surface.height },
            config.frame_rate orelse output.refresh_rate,
            settings.time_modulation,
            settings.visual_modulation,
            settings.passes,
        );
        pipeline_configured.passes[0].channels = settings.channels;
        pipeline_configured.common_source = settings.common_source;
        pipeline_configured.buffers = settings.buffers;
        self.pipeline = try PipelineRunner.create(allocator, pipeline_configured, settings.opacity, settings.gain);

        errdefer self.pipeline.destroy(allocator);
        self.audio_hud = if (settings.audio_overlay) try .init() else null;
        self.clock_status = .{};

        self.render_frame = false;
        self.frame_pacing = .{
            .callback = try self.surface.requestAnimationFrame(),
            .target_frame_interval_ns = if (config.frame_rate) |fps| @as(u64, std.time.ns_per_s) / fps else null,
        };
        self.frame_pacing.callback.setListener(*bool, setRenderFrame, &self.render_frame);

        if (!settings.claim_overlay and config.layer == .background) {
            if (settings.handoff) |handoff| {
                if (handoff.open(output.global_name)) |observer| {
                    if (observer.claimed() != null and self.surface.useClientFramePacing()) {
                        self.overlay_observer = observer;
                    } else observer.close();
                }
            }
        }

        if (config.frame_rate) |fps| {
            std.log.info("Rendering on output: {s} (resolution: {}x{}, frame-rate: {})", .{ output.name.?, self.surface.width, self.surface.height, fps });
        } else {
            std.log.info("Rendering on output: {s} (resolution: {}x{}, frame-rate: native)", .{ output.name.?, self.surface.width, self.surface.height });
        }
        return self;
    }

    pub fn destroy(self: *Paper) void {
        if (self.overlay_observer) |observer| observer.close();
        self.frame_pacing.callback.destroy();
        // Each paper owns an unshared context. Let EGL release all of its GL
        // objects; a retired window may not bind, and a peer may be current.
        if (self.feed) |*capture| capture.freeStorage();
        self.pipeline.freeStorage(self.allocator);
        if (self.spare) |spare| self.allocator.destroy(spare);
        if (self.spare_runner) |*runner| runner.freeStorage(self.allocator);
        self.surface.deinit();
        self.releaseOverlay();
        self.allocator.destroy(self);
    }

    fn releaseOverlay(self: *Paper) void {
        if (self.overlay_claim) |claim| claim.close();
        self.overlay_claim = null;
    }

    fn claimOverlayAfterSwap(self: *Paper, session: screensaver.Session, display: *wl.Display, papers: []const *Paper) void {
        const claim = session.open(self.surface.output.global_name) orelse return;
        // Sync orders the first EGL commit before the claim. It confirms
        // earlier close/removal events, not that the buffer reached the display.
        const fenced = display.roundtrip() == .SUCCESS;
        for (papers) |paper| {
            if (paper.shouldStop()) paper.releaseOverlay();
        }
        if (fenced and !self.shouldStop() and claim.claim()) {
            self.overlay_claim = claim;
        } else claim.close();
    }

    fn overlayClaimed(self: *Paper) bool {
        const observer = self.overlay_observer orelse return false;
        if (observer.claimed()) |active| return active;
        observer.close();
        self.overlay_observer = null;
        return false;
    }

    fn frameDue(self: *Paper, now_ns: u64, smallest_sleep: *?u64) bool {
        // No first buffer until we can acknowledge this layer's configure.
        if (!self.frame_pacing.configured(self.surface)) return false;
        return self.frame_pacing.due(now_ns, smallest_sleep, &self.render_frame, !self.presented, self.overlayClaimed());
    }

    pub fn drawFrame(self: *Paper, snapshot: @import("audio.zig").Snapshot, image: *const @import("audio.zig").TextureSnapshot) !void {
        try self.surface.makeCurrent();
        const size = self.pipeline.base_pass.resolution;
        if (try self.surface.handleConfiguration() or self.frame_pacing.resize_suspended or
            size.width != self.surface.width or size.height != self.surface.height)
        {
            self.pipeline.resize(.{ .width = self.surface.width, .height = self.surface.height }) catch |err| switch (err) {
                error.FeedbackBudgetExceeded, error.FeedbackTextureTooLarge, error.TargetAllocationFailed, error.FramebufferIncomplete, error.FeedbackMipmapFailed => {
                    self.frame_pacing.resize_suspended = true;
                    std.log.warn("suspending wallpaper on {s} until the next configuration: {s}", .{ self.surface.output.name.?, @errorName(err) });
                    return error.ResizeSuspended;
                },
            };
            self.frame_pacing.resize_suspended = false;
        }
        try self.drawConfigured(snapshot, image);
    }

    // The owning context is current and the runner fits this destination.
    // A full-runner swap must not attempt another fallible resize.
    pub fn drawConfigured(self: *Paper, snapshot: @import("audio.zig").Snapshot, image: *const @import("audio.zig").TextureSnapshot) !void {
        std.debug.assert(self.pipeline.base_pass.resolution.width == self.surface.width and
            self.pipeline.base_pass.resolution.height == self.surface.height);
        gl.viewport(0, 0, self.surface.width, self.surface.height);
        // An explicit FPS cap takes precedence over live output metadata.
        if (self.frame_pacing.target_frame_interval_ns == null and self.surface.output.ready)
            self.pipeline.base_pass.frame_rate = self.surface.output.refresh_rate;
        self.global_attributes.bind();
        try self.pipeline.render(snapshot, image);
        if (self.audio_hud) |*hud| hud.render(snapshot, self.clock_status, self.pipeline.base_pass.resolution, self.pipeline.gain);

        // Keep a valid callback for destroy() even if allocating its successor fails.
        const callback = try self.surface.requestAnimationFrame();
        self.frame_pacing.callback.destroy();
        self.frame_pacing.callback = callback;
        callback.setListener(*bool, setRenderFrame, &self.render_frame);
        self.tryStartFeed();
        if (self.feed) |*capture| capture.readBack(self.surface.width, self.surface.height) catch |err| self.disableFeed(err);
        try self.surface.swapBuffers();
        self.presented = true;
        if (self.feed) |*capture| capture.publishAfterSwap() catch |err| self.disableFeed(err);
    }

    fn tryStartFeed(self: *Paper) void {
        const path = self.pending_feed_dir orelse return;
        if (self.feed_retry) |*retry| if (retry.read() < 200 * std.time.ns_per_ms) return;
        self.feed = feed_capture.Capture.init(self.allocator, path, self.surface.output.name.?) catch |err| {
            if (err != error.WouldBlock) return self.disableFeed(err);
            // The previous renderer may still own the feed when this one
            // sends READY. Retry on draws, without blocking wallpaper swaps.
            if (self.feed_retry) |*retry| {
                retry.reset();
            } else {
                self.feed_retry = std.time.Timer.start() catch |timer_err| return self.disableFeed(timer_err);
            }
            return;
        };
        self.pending_feed_dir = null;
        self.feed_retry = null;
    }

    fn disableFeed(self: *Paper, err: anyerror) void {
        std.log.warn("disabling Sitka wallpaper feed on {s}: {s}", .{ self.surface.output.name.?, @errorName(err) });
        self.pending_feed_dir = null;
        self.feed_retry = null;
        if (self.feed) |*capture| capture.deinitCurrent();
        self.feed = null;
    }

    pub fn target(self: *const Paper) usize {
        return @intFromPtr(self.surface.output);
    }

    pub fn makeCurrent(self: *Paper) !void {
        try self.surface.makeCurrent();
    }

    pub fn applyConfiguration(self: *Paper) !bool {
        return self.surface.handleConfiguration();
    }

    pub fn renderSize(self: *const Paper) @import("shader.zig").Resolution {
        return .{ .width = self.surface.width, .height = self.surface.height };
    }

    pub fn resizeSuspended(self: *const Paper) bool {
        return self.frame_pacing.resize_suspended;
    }

    pub fn exchange(self: *Paper) void {
        // An apply or rollback changes the displayed source, but its first
        // successful swap is what advances the feed generation.
        if (self.feed) |*capture| capture.writer.markContentChanged();
        if (self.spare_runner) |*runner| {
            std.mem.swap(PipelineRunner, &self.pipeline, runner);
            // Suspension belongs to the runner, not the trial. A previously
            // suspended graph must rebuild even if the output returned to
            // its original dimensions while that graph was parked.
            self.frame_pacing.resize_suspended = if (self.pipeline.graph) |g| g.invalid else false;
            return;
        }
        const old = self.pipeline.base_pass;
        self.pipeline.base_pass = self.spare.?;
        self.pipeline.base_pass.resolution = old.resolution;
        self.spare = old;
    }

    pub fn shouldStop(self: *const Paper) bool {
        return self.surface.closed or self.surface.output.removed;
    }
};

test "suspended resize waits for a fresh configuration then retries without a callback" {
    var output = Output{ .allocator = std.testing.allocator, .output = undefined, .global_name = 1, .id = 1 };
    var surface: WlrSurface = undefined;
    surface.output = &output;
    surface.output_revision = output.revision;
    surface.fractional_scale = null;
    surface.pending_config = .{ .serial = null, .width = 3072, .height = 3072 };
    var pacing = FramePacing{ .callback = undefined, .resize_suspended = true };
    var callback = false;
    var delay: ?u64 = null;
    try std.testing.expect(!pacing.configured(&surface));
    WlrSurface.listener(undefined, .{ .configure = .{ .serial = 8, .width = 640, .height = 480 } }, &surface);
    try std.testing.expect(pacing.configured(&surface));
    try std.testing.expect(pacing.due(1, &delay, &callback, false, false));
    try std.testing.expectEqual(8, surface.takeConfiguration().?.serial.?);
    try std.testing.expect(!pacing.configured(&surface));
    output.revision += 1;
    try std.testing.expect(pacing.configured(&surface));
    pacing.resize_suspended = false;
    try std.testing.expect(!pacing.due(2, &delay, &callback, false, false));
    try std.testing.expectEqual(null, delay);
}

test "covered pacing preserves callback and deadline, then draws without a callback" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session = screensaver.Session{ .dir = tmp.dir.fd, .socket = .{ .dev = 2, .ino = 3 } };
    const observer = session.open(1) orelse return error.NoObserver;
    defer observer.close();
    var render_frame = true;
    var pacing: FramePacing = .{ .callback = undefined, .target_frame_interval_ns = 100 };
    var sleep: ?u64 = null;
    {
        const claim = session.open(1) orelse return error.NoClaim;
        defer claim.close();
        try std.testing.expect(claim.claim());
        try std.testing.expect(pacing.due(10, &sleep, &render_frame, true, observer.claimed().?));
        render_frame = true;
        try std.testing.expect(!pacing.due(20, &sleep, &render_frame, false, observer.claimed().?));
        try std.testing.expect(render_frame);
        try std.testing.expectEqual(110, pacing.next_frame_time);
        try std.testing.expectEqual(null, sleep);
        render_frame = false;
    }
    try std.testing.expect(pacing.due(30, &sleep, &render_frame, false, observer.claimed().?));
    try std.testing.expectEqual(130, pacing.next_frame_time);
    try std.testing.expect(!pacing.due(40, &sleep, &render_frame, false, false));
    render_frame = true;
    try std.testing.expect(!pacing.due(50, &sleep, &render_frame, false, false));
    try std.testing.expectEqual(@as(?u64, 80), sleep);
    try std.testing.expect(pacing.due(130, &sleep, &render_frame, false, false));
}

/// One decision for the renderer, not one trial per surface. Snapshots retain
/// actual registry records (not reusable connector names/proxy IDs). Check them
/// before pruning. While frozen, no newcomer can acquire a layer or a shader.
const ManagedSet = @import("managed_set.zig").ManagedSet;
const WaylandTargets = struct {
    fn includes(group: *const ManagedSet, named: ?*Output, out: *Output) bool {
        if (group.targets.items.len != 0) return std.mem.indexOfScalar(usize, group.targets.items, @intFromPtr(out)) != null;
        return named == null or named == out;
    }

    fn lost(group: *const ManagedSet, named: ?*Output, registry: *const RegistryListener) bool {
        if (named) |out| return out.removed;
        for (group.targets.items) |key| {
            const out: *Output = @ptrFromInt(key);
            if (out.removed) return true;
        }
        for (registry.outputs.items) |out| if (!out.removed) return false;
        return true;
    }

    // A configure and a successful first swap are required for each global,
    // including a newly announced wl_output still waiting for its metadata.
    fn allStarted(group: *const ManagedSet, named: ?*Output, registry: *const RegistryListener, papers: []const *Paper) bool {
        var count: usize = 0;
        for (registry.outputs.items) |out| {
            if (!out.removed and includes(group, named, out)) count += 1;
        }
        if (count == 0 or count != papers.len) return false;
        for (papers) |paper| {
            if (paper.shouldStop()) return false;
            // PT2 and negotiated PT1 can replace a suspended runner without
            // a new configure. Never skip the first swap of a new output.
            if (group.ready and (group.graph != null or group.params_enabled) and paper.presented and paper.frame_pacing.resize_suspended) continue;
            if (paper.frame_pacing.resize_suspended or paper.pipeline.frame() == 0) return false;
        }
        return true;
    }
};

fn pruneStoppedPapers(papers: *std.ArrayListUnmanaged(*Paper)) void {
    var i: usize = 0;
    while (i < papers.items.len) {
        const paper = papers.items[i];
        if (!paper.shouldStop()) {
            i += 1;
            continue;
        }

        const output = paper.surface.output;
        if (paper.surface.closed) {
            std.log.info("surface for output {s} was closed; stopping wallpaper", .{output.name orelse "unknown"});
        } else {
            std.log.info("output {s} was removed; stopping wallpaper", .{output.name orelse "unknown"});
        }

        paper.destroy();
        _ = papers.orderedRemove(i);
    }
}

/// Shared startup resources outlive every paper, including replacements.
const WallpaperSettings = struct {
    common_source: ?[]const u8 = null,
    buffers: ?*const pipeline_config.Buffers = null,
    channels: channels.Channels,
    opacity: f32,
    gain: f32,
    source: []const u8,
    time_modulation: TimeModulation,
    visual_modulation: VisualModulation,
    passes: []const PostProcessConfig,
    handoff: ?screensaver.Session,
    claim_overlay: bool,
    audio_overlay: bool = false,
    dismiss_on_input: bool = false,
    feed_dir: ?[]const u8 = null,
};

fn reservePaper(papers: anytype, allocator: Allocator, output: *Output, policy: OutputPolicy) !?OutputConfig {
    if (!output.ready or output.wallpaper_attempted) return null;
    const config = policy.configFor(output.name.?) orelse return null;
    output.wallpaper_attempted = true;
    try papers.ensureUnusedCapacity(allocator, 1);
    return config;
}

test "a list allocation failure consumes only this output global's attempt" {
    var slots: std.ArrayListUnmanaged(*anyopaque) = .empty;
    var output: Output = .{ .allocator = std.testing.allocator, .output = undefined, .id = 1, .global_name = 1, .ready = true, .name = "test" };
    const policy: OutputPolicy = .{ .explicit = &.{}, .defaults = .{} };
    const allocator = std.testing.failing_allocator;
    try std.testing.expectError(error.OutOfMemory, reservePaper(&slots, allocator, &output, policy));
    try std.testing.expectEqual(null, try reservePaper(&slots, allocator, &output, policy));
    try std.testing.expectEqual(0, slots.items.len);

    var replacement: Output = .{ .allocator = std.testing.allocator, .output = undefined, .id = 1, .global_name = 2, .ready = true, .name = "test" };
    defer slots.deinit(std.testing.allocator);
    try std.testing.expect((try reservePaper(&slots, std.testing.allocator, &replacement, policy)) != null);
}

var terminating = std.atomic.Value(bool).init(false);

fn requestTermination(_: c_int) callconv(.c) void {
    terminating.store(true, .monotonic);
}

pub fn main() !u8 {
    const allocator = std.heap.c_allocator;
    // A separate, exact invocation, before managed pipes, audio or Wayland.
    if (std.os.argv.len > 1) {
        const validator = @import("validator.zig");
        const argv = std.os.argv[1..];
        const arg = std.mem.span(argv[0]);
        if (std.mem.eql(u8, arg, "--preview-live-glsl")) return validator.runLive(.live, argv[1..]);
        if (std.mem.eql(u8, arg, "--preview-live-gpu-glsl")) return validator.runLive(.live_gpu, argv[1..]);
        for (argv) |raw| {
            const token = std.mem.span(raw);
            if (std.mem.startsWith(u8, token, "--preview-test-beat") or std.mem.startsWith(u8, token, "--preview-meter")) return 3;
        }
        const bundled = argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "--bundle");
        const params = argv[if (bundled) @as(usize, 2) else 1..];
        if (std.mem.eql(u8, arg, "--export-still-glsl") or std.mem.eql(u8, arg, "--export-still")) {
            const last = params.len == 3 and !bundled and std.mem.eql(u8, std.mem.span(params[2]), "--bundle");
            if (params.len != 2 and !last) return 3;
            return validator.runStill(std.mem.span(params[0]), std.mem.span(params[1]), bundled or last);
        }
        if (params.len == 0) {
            if (std.mem.eql(u8, arg, "--validate-glsl")) return validator.run(.validate, bundled);
            if (std.mem.eql(u8, arg, "--preview-glsl") or std.mem.eql(u8, arg, "--preview-still")) return validator.run(.preview, bundled);
            if (std.mem.eql(u8, arg, "--preview-live")) return validator.run(.live, bundled);
        }
    }

    if (hasScreensaverValue(std.os.argv[1..])) {
        std.log.err("use the bare --screensaver flag, without a value", .{});
        return 1;
    }

    var cli = CliIterator([*:0]const u8){ .remaining = std.os.argv[1..] };
    const options = zig_args.parse(Options, &cli, allocator, .{ .forward = handleArgsError }) catch |err| switch (err) {
        error.OutOfMemory => @panic("OOM"),
        error.WriteFailed => return 1, // Nothing we can do about this.
        error.InvalidArguments => return 1, // `handleArgsError` will have handled this.
        else => |e| {
            std.log.err("failed parsing command line arguments: {}", .{e});
            try printUsage();
            return 1;
        },
    };
    defer options.deinit();

    const dismiss_on_input = options.options.@"dismiss-on-input";
    if (dismiss_on_input and !options.options.screensaver) {
        std.log.err("--dismiss-on-input requires --screensaver", .{});
        return 1;
    }
    const is_managed = std.mem.eql(u8, std.posix.getenv("PAPERTOY_MANAGED") orelse "", "1");
    if (options.options.help) {
        if (resolveListMode(options.options, &.{}, false, false, false) != .none) {
            const flag = if (options.options.@"list-effects") "--list-effects" else if (options.options.@"list-recipes") "--list-recipes" else "--list-styles";
            std.log.err("{s} cannot be combined with --help", .{flag});
            return 1;
        }
        try printUsage();
        return 0;
    }
    switch (resolveListMode(options.options, options.positionals, global_output_configs.items.len != 0, render_overrides.items.len != 0, channels.hasAny(cli_channels))) {
        .none => {},
        .conflict => |msg| {
            std.log.err("{s}", .{msg});
            return 1;
        },
        .mode => |mode| {
            switch (mode) {
                .effects => try printEffects(),
                .recipes => try printRecipes(),
                .styles => try printStyles(),
            }
            return 0;
        },
    }
    const frame_options = resolveFrameOptions(options.options, is_managed, global_output_configs.items.len != 0, render_overrides.items.len != 0) catch |err| {
        std.log.err("{s}", .{switch (err) {
            error.ListEffectsWithOfflineFlags => "--list-effects cannot be combined with --render-frames, --audio-wav, --duration or --raw-rgba",
            error.OfflineFlagsRequireRenderFrames => "--audio-wav, --duration and --raw-rgba require --render-frames",
            error.LiveFlagsWithRenderFrames => "--render-frames requires a shader or bundle and cannot be used with live or managed options",
            error.MissingFrameDuration => "--render-frames needs --audio-wav or --duration",
            error.InvalidFrameSize => "--render-frames needs WxH between 16x16 and 7680x4320 (or 4320x7680 in portrait)",
            error.InvalidOfflineFrameRate => "--frame-rate must be between 1 and 240 for --render-frames",
            error.InvalidFrameDuration => "--duration must be finite, positive and fit in 2147483647 frames",
        }});
        return 1;
    };
    const private_path = options.options.@"managed-bundle";
    const bundle_path = options.options.bundle orelse private_path;
    const input: RenderInput = if (bundle_path) |path| blk: {
        if ((private_path != null and (!is_managed or options.options.bundle != null)) or
            options.options.pipeline != null or options.options.demo or options.options.common != null or
            options.positionals.len != 0 or channels.hasAny(cli_channels))
        {
            std.log.err("use --bundle FILE alone as input; --managed-bundle requires managed mode", .{});
            return 1;
        }
        break :blk .{ .bundle = path };
    } else selectInput(options.options.demo, options.options.pipeline, options.positionals) catch |err| {
        switch (err) {
            error.ConflictingDemo => std.log.err("cannot combine --demo with SHADER_FILE or --pipeline", .{}),
            error.ConflictingPipeline => std.log.err("cannot pass SHADER_FILE when --pipeline is used", .{}),
            error.ExpectedShader => std.log.err("pass one SHADER_FILE, --pipeline PIPELINE_FILE, or --demo", .{}),
        }
        try printUsage();
        return 1;
    };

    const version: managed.Version = if (input == .bundle) .bundle else .glsl;
    validateChannels(options.options, is_managed) catch |err| {
        std.log.err("{s}", .{switch (err) {
            error.ManagedChannels => "managed --channel requires audio slots and --audio-reactive",
            error.BufferRequiresPipeline => "buffer channels require --pipeline with [[buffers]] definitions",
            error.StandaloneCommon => "--common requires a standalone shader; use [pipeline].common in pipeline files",
            error.PipelineChannels => "cannot combine --channel with --pipeline; set channels on the base pass instead",
            error.DemoChannels => "cannot combine --channel with --demo; pass a shader file instead",
        }});
        return 1;
    };
    const all_displays = options.options.@"all-displays";
    const claim_overlay = options.options.screensaver;
    const window = if (options.options.@"window-id") |text| parseWindowId(text) catch {
        std.log.err("--window-id requires a nonzero decimal or hexadecimal X11 window ID", .{});
        return 1;
    } else null;
    if (window != null and (global_output_configs.items.len != 0 or all_displays or claim_overlay or is_managed)) {
        std.log.err("--window-id cannot be combined with --output, --all-displays, --screensaver, or managed mode", .{});
        return 1;
    }
    if (claim_overlay and is_managed) {
        std.log.err("--screensaver requires standalone rendering", .{});
        return 1;
    }
    const audio = resolveCliAudio(options.options, input, is_managed) catch |err| {
        std.log.err("{s}", .{switch (err) {
            error.InvalidTimeStrength => "--audio-time-strength must be a finite number from 0 to 10",
            error.InvalidVisualStrength => "--audio-visual-strength must be a finite number from 0 to 10",
            error.InvalidRecipeStrength => "--audio-recipe-strength must be a finite number from 0 to 1",
            error.MissingRecipe => "--audio-recipe-strength requires --audio-recipe",
            error.InvalidRecipe => "--audio-recipe requires a built-in recipe ID, a shader or bundle, and either --beat-clock or enabled --audio-reactive",
            error.InvalidCaptureMode => "--audio-capture requires sink (or desktop), source or both",
            error.InvalidAudioAppName => "--audio-app requires a name of 1 to 128 bytes without ASCII control characters",
            error.ConflictingAudioAppOptions => "--audio-app cannot be combined with --audio-target or capture of a source or both",
            error.AudioAppRequiresAudioReactive => "--audio-app requires --audio-reactive",
            error.AmbiguousAudioTarget => "--audio-target selects one device and cannot be used with --audio-capture both",
            error.ScreensaverAudio => "--screensaver cannot request audio capture",
            error.InvalidManagedAudio => "managed mode requires --audio-reactive for capture and --audio-reactive or --beat-clock for modulation; audio target, debug and overlay are unavailable",
            error.InactiveStyle => "--audio-visual-style requires --audio-visual-reactive and audio capture not disabled unless --beat-clock is used",
            error.InvalidStyle => "audio visual style must be one of: " ++ VisualStyle.names,
        }});
        return 1;
    };
    defer {
        for (render_overrides.items) |config| allocator.free(config.id.?);
        render_overrides.deinit(allocator);
    }
    if (render_overrides.items.len != 0 and !(is_managed and all_displays)) {
        std.log.err("--render-override requires managed --all-displays", .{});
        return 1;
    }
    if (findDuplicateOutputConfig(render_overrides.items)) |id| {
        std.log.err("duplicate --render-override for {s}", .{id});
        return 1;
    }
    if (all_displays and !is_managed) {
        std.log.err("--all-displays requires managed mode (standalone already selects all outputs by default)", .{});
        return 1;
    }
    if (is_managed) {
        const valid_selection = global_output_configs.items.len == @intFromBool(!all_displays);
        if ((input != .shader and input != .bundle) or !valid_selection) {
            std.log.err("managed mode requires a plain shader or bundle and either --all-displays or one named --output", .{});
            return 1;
        }
        try managed.validatePipes();
    }

    if (input == .pipeline) {
        if ((options.options.@"audio-reactive" and options.options.@"beat-clock" == null) or
            options.options.@"audio-target" != null or
            options.options.@"audio-app" != null or
            options.options.@"audio-capture" != null or
            options.options.@"audio-time-reactive" or
            options.options.@"audio-time-strength" != null or
            options.options.@"audio-visual-reactive" or
            options.options.@"audio-visual-strength" != null or
            options.options.@"audio-visual-style" != null)
        {
            std.log.err("audio and modulation flags cannot be combined with --pipeline in this version", .{});
            return 1;
        }
    }

    var defaults = parseDefaultSize(options.options) catch |err| {
        std.log.err("invalid render size: {s}", .{outputConfigErrorMessage(err)});
        return 1;
    };

    defaults.frame_rate = if (options.options.@"frame-rate") |frame_rate| frame_rate: {
        if (frame_rate == 0) {
            std.log.err("frame rate must be positive, got 0", .{});
            return 1;
        }
        break :frame_rate frame_rate;
    } else null;
    const opacity = options.options.opacity orelse 1.0;
    const brightness = parseBrightness(options.options.brightness orelse "100") catch {
        std.log.err("brightness must be a whole percentage from 0 to 100", .{});
        return 1;
    };
    if (!isValidOpacity(opacity)) {
        std.log.err("opacity must be a finite value between 0 and 1, got {d}", .{opacity});
        return 1;
    }

    if (frame_options) |frame_opts| {
        const frame_input: render_frames.Input = switch (input) {
            .shader => |path| .{ .standalone = .{ .path = path, .common = options.options.common, .slots = cli_channels } },
            .bundle => |path| .{ .bundle = path },
            else => unreachable, // Rejected by resolveFrameOptions.
        };
        render_frames.run(frame_opts, frame_input, .{
            .brightness = brightness,
            .time = audio.time,
            .visual = audio.visual,
            .recipe = if (audio.recipe) |pass| pass.effect else null,
            .strength = if (audio.recipe) |pass| pass.strength else 1,
        }, opacity, options.options.@"no-audio") catch |err| switch (err) {
            error.BrokenPipe => return 0,
            else => {
                std.log.err("frame export failed: {s}", .{@errorName(err)});
                return 1;
            },
        };
        return 0;
    }

    const request = std.meta.stringToEnum(Backend, options.options.backend orelse "auto") orelse {
        std.log.err("--backend must be auto, wayland, or x11", .{});
        return 1;
    };
    const backend = resolveBackend(request, window, std.posix.getenv("WAYLAND_DISPLAY") orelse "", std.posix.getenv("WAYLAND_SOCKET") orelse "", std.posix.getenv("DISPLAY") orelse "") catch |err| {
        std.log.err("{s}", .{switch (err) {
            error.WindowRequiresX11 => "--window-id cannot be used with --backend wayland",
            error.NoDisplay => "no live display available: set WAYLAND_DISPLAY, WAYLAND_SOCKET, or DISPLAY",
        }});
        return 1;
    };
    if (claim_overlay) switch (backend) {
        .wayland => if (!validScreensaver(is_managed, options.options.@"no-audio", global_output_configs.items)) {
            std.log.err("Wayland --screensaver requires standalone --no-audio rendering and explicit --output entries all using layer=overlay", .{});
            return 1;
        },
        .x11 => {},
        .auto => unreachable,
    };
    var dismiss_input: ?DismissInput = if (backend == .wayland and dismiss_on_input) .{ .timer = try std.time.Timer.start() } else null;

    // TODO: Investigate all try uses below and make them return a user-friendly error.

    // Only the packaged launcher supplies both private arguments. Use its
    // original snapshot, not a new baseline from after the exec gap.
    const quiet_path = options.options.@"internal-quiet-profile";
    const quiet_baseline = options.options.@"internal-quiet-baseline";
    const quiet: ?QuietWatch = if (quiet_path != null or quiet_baseline != null) blk: {
        if (!claim_overlay or quiet_path == null or quiet_baseline == null) return error.InvalidQuietLaunch;
        const watch = QuietWatch.fromLaunch(quiet_path.?, quiet_baseline.?) orelse return 0;
        if (watch.changed()) return 0;
        break :blk watch;
    } else null;
    var next_quiet_check_ns: u64 = 0;

    var group = ManagedSet{
        .allocator = allocator,
        .params_enabled = std.mem.eql(u8, std.posix.getenv("PAPERTOY_MANAGED_PARAMS") orelse "", "1"),
        .audio_enabled = audio.capture,
        .params = .{
            .brightness = brightness,
            .time = audio.time,
            .visual = audio.visual,
            .recipe = if (audio.recipe) |pass| pass.effect else null,
            .strength = if (audio.recipe) |pass| pass.strength else 1,
        },
    };
    defer group.deinit();
    if (bundle_path) |path| {
        group.confirmed = bundle.readFile(allocator, path) catch |err| {
            std.log.err("cannot read bundle {s}: {s}", .{ path, @errorName(err) });
            return 1;
        };
        group.graph = bundle.parse(allocator, group.confirmed.?) catch |err| {
            std.log.err("invalid bundle {s}: {s}", .{ path, @errorName(err) });
            return 1;
        };
    }
    var handoff = if (backend == .wayland and (is_managed or claim_overlay)) screensaver.Session.beforeConnect() else null;
    defer if (handoff) |session| session.close();
    const wl_display = if (backend == .wayland) wl.Display.connect(null) catch |err| {
        std.log.err("could not connect to Wayland: {s}", .{@errorName(err)});
        return 1;
    } else null;
    defer if (wl_display) |display| {
        _ = display.flush();
        display.disconnect();
    };
    if (wl_display) |display| {
        if (handoff) |session| {
            if (!session.matchesPeer(display.getFd())) {
                session.close();
                handoff = null;
            }
        }
    }
    var x_display = if (backend == .x11) x11.Connection.open(window) catch |err| {
        std.log.err("could not initialize X11: {s}", .{@errorName(err)});
        return 1;
    } else null;
    defer if (x_display) |*display| display.close();
    const registry = if (wl_display) |display| try display.getRegistry() else null;
    defer if (registry) |reg| reg.destroy();

    var registry_listener: RegistryListener = .{
        .allocator = allocator,
        .compositor = null,
        .layer_shell_v1 = null,
        .fractional_scale_manager_v1 = null,
        .viewporter_v1 = null,
        .outputs = .{},
        .dismiss_input = if (dismiss_input) |*dismiss| dismiss else null,
    };
    defer registry_listener.deinit();

    if (wl_display) |display| {
        registry.?.setListener(*RegistryListener, RegistryListener.listener, &registry_listener);
        // Discover globals, then receive the initial metadata from our wl_output binds.
        if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;
        if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;

        if (registry_listener.compositor == null) return error.NoWlCompositor;
        if (registry_listener.layer_shell_v1 == null) return error.NoWlrLayerShellV1;
    }

    var pipeline_file_config: ?PipelineFileConfig = null;
    defer if (pipeline_file_config) |*config| config.deinit(allocator);
    var pipeline_parse_diagnostic: PipelineParseDiagnostic = .{};
    defer pipeline_parse_diagnostic.deinit(allocator);

    const effective_shader_path: ?[]const u8 = switch (input) {
        .demo, .bundle => null,
        .shader => |path| path,
        .pipeline => |pipeline_path| blk: {
            pipeline_file_config = loadPipelineFileConfigWithDiagnostic(allocator, pipeline_path, &pipeline_parse_diagnostic) catch |err| switch (err) {
                error.FileNotFound => {
                    std.log.err("pipeline file not found: {s}", .{pipeline_path});
                    return 1;
                },
                error.FileTooBig => {
                    std.log.err("pipeline file is too large: {s}", .{pipeline_path});
                    return 1;
                },
                error.MissingBaseShader, error.MissingPassEffect, error.MissingEnvironmentVariable, error.MissingPassPath, error.InvalidPipelineSection, error.InvalidPipelineSyntax, error.InvalidPipelineKey, error.InvalidPipelineValue => {
                    logPipelineParseError(pipeline_path, &pipeline_parse_diagnostic, err);
                    return 1;
                },
                else => |e| {
                    std.log.err("failed to load pipeline file {s}: {}", .{ pipeline_path, e });
                    return 1;
                },
            };
            break :blk pipeline_file_config.?.base_path;
        },
    };

    const file_source = if (effective_shader_path) |path| std.fs.cwd().readFileAlloc(allocator, path, max_shader_file_size) catch |err| switch (err) {
        error.FileNotFound => {
            std.log.err("shader file not found: {s}", .{path});
            return 1;
        },
        error.FileTooBig => {
            std.log.err("shader file is too large: {s}", .{path});
            return 1;
        },
        else => |e| {
            std.log.err("failed to read shader file: {}", .{e});
            return 1;
        },
    } else null;
    defer if (file_source) |source| allocator.free(source);
    const shader_source = file_source orelse @embedFile("tidelines.glsl");
    const common_path = if (pipeline_file_config) |*config| config.common_path else options.options.common;
    const common_source = if (common_path) |path| std.fs.cwd().readFileAlloc(allocator, path, max_shader_file_size) catch |err| {
        std.log.err("failed to read Common {s}: {s}", .{ path, @errorName(err) });
        return 1;
    } else null;
    defer if (common_source) |source| allocator.free(source);

    var remaining_png_bytes: usize = channels.Prepared.image_budget;
    if (pipeline_file_config) |*config| {
        for (&config.buffers) |*entry| if (entry.*) |*b| {
            b.source = std.fs.cwd().readFileAlloc(allocator, b.path, max_shader_file_size) catch |err| {
                std.log.err("failed to read buffer {s}: {s}", .{ b.path, @errorName(err) });
                return 1;
            };
            var failed: usize = undefined;
            const ready = channels.Prepared.initWithinBudget(allocator, b.channels, &failed, &remaining_png_bytes) catch |err| {
                std.log.err("failed to load {s} iChannel{d}: {s}", .{ b.path, failed, @errorName(err) });
                return 1;
            };
            b.channels = ready.slots;
        };
        for (config.postprocess_passes[0..config.post_count]) |*pass| {
            const path = pass.path orelse continue;
            pass.source = std.fs.cwd().readFileAlloc(allocator, path, max_shader_file_size) catch |err| switch (err) {
                error.FileNotFound => {
                    std.log.err("postprocess shader file not found: {s}", .{path});
                    return 1;
                },
                error.FileTooBig => {
                    std.log.err("postprocess shader file is too large: {s}", .{path});
                    return 1;
                },
                else => |e| {
                    std.log.err("failed to read postprocess shader file {s}: {}", .{ path, e });
                    return 1;
                },
            };
        }
    }

    defer {
        for (global_output_configs.items) |output_config| {
            if (output_config.id) |id| allocator.free(id);
        }
        global_output_configs.deinit(allocator);
    }

    const requested = if (pipeline_file_config) |config| config.channels else cli_channels;
    var failed_slot: usize = undefined;
    var prepared = channels.Prepared.initWithinBudget(allocator, requested, &failed_slot, &remaining_png_bytes) catch |err| {
        std.log.err("failed to load PNG for iChannel{d} '{s}': {s}", .{ failed_slot, requested[failed_slot].source.image.path, @errorName(err) });
        return 1;
    };
    defer prepared.deinit(allocator);
    const slots = prepared.slots;
    var clock_receiver = if (options.options.@"beat-clock") |port| beat_clock.Receiver.init(port.value) catch |err| {
        std.log.err("cannot bind beat clock to 127.0.0.1:{d}: {s}", .{ port.value, @errorName(err) });
        return 1;
    } else null;
    defer if (clock_receiver) |receiver| receiver.deinit();
    const clock = if (clock_receiver) |*receiver| receiver else null;
    // The clock must never grant access to a pipeline's configured source.
    // In clock mode, --audio-reactive opts in to the usual pipeline policy.
    const capture_enabled = if (pipeline_file_config) |config|
        config.captureEnabled(options.options.@"no-audio" or claim_overlay or
            (clock != null and !options.options.@"audio-reactive"), options.options.@"audio-overlay")
    else
        audio.capture;
    const capture_mode = if (pipeline_file_config) |config| config.audio_capture_mode else audio.mode;
    group.slots = cli_channels;
    var reader = managed.Reader.negotiate(
        version,
        group.params_enabled,
        is_managed and std.mem.eql(u8, std.posix.getenv("PAPERTOY_MANAGED_METER") orelse "", "1"),
        is_managed and std.mem.eql(u8, std.posix.getenv("PAPERTOY_MANAGED_BEAT_CLOCK") orelse "", "1"),
        capture_enabled,
        capture_mode,
    );
    defer reader.reset(allocator);
    var meter: managed.Meter = .{};
    const feed_dir = if (backend == .wayland) options.options.@"feed-dir" else null;
    if (backend == .x11 and options.options.@"feed-dir" != null) std.log.warn("--feed-dir is only supported on Wayland; ignoring it", .{});
    // Let the render loop unwind, reap recorders, and mark feeds offline.
    // Bound its poll when no output is active.
    const termination_action: std.posix.Sigaction = .{
        .handler = .{ .handler = requestTermination },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    if (capture_enabled or clock != null or backend == .x11 or feed_dir != null) std.posix.sigaction(std.posix.SIG.TERM, &termination_action, null);
    if (feed_dir != null) std.posix.sigaction(std.posix.SIG.INT, &termination_action, null);
    var audio_analyzer = AudioAnalyzer.init(allocator, .{
        .texture_requested = if (group.graph) |*b| b.audio else if (pipeline_file_config) |*config| config.hasAudioChannel() else channels.hasAudio(slots),
        .enabled = capture_enabled,
        .target = if (pipeline_file_config) |config| config.audio_target else options.options.@"audio-target",
        .app = options.options.@"audio-app",
        .capture_mode = capture_mode,
        .track_snapshot_time = reader.meter,
    });
    defer audio_analyzer.deinit();

    const effective_postprocess_passes: []const PostProcessConfig = if (pipeline_file_config) |*config|
        config.activePostprocessPasses()
    else if (audio.recipe) |*pass| @as(*const [1]PostProcessConfig, pass) else &.{};

    const policy = OutputPolicy{
        .explicit = global_output_configs.items,
        .overrides = render_overrides.items,
        .defaults = defaults,
    };
    if (findDuplicateOutputConfig(policy.explicit)) |id| {
        std.log.err("duplicate output id in --output config: {s}", .{id});
        return 1;
    }

    var settings = WallpaperSettings{
        .channels = slots,
        .common_source = common_source,
        .buffers = if (pipeline_file_config) |*config| if (config.buffer_count > 0) &config.buffers else null else null,
        .opacity = opacity,
        .gain = @as(f32, @floatFromInt(brightness)) / 100.0,
        .source = shader_source,
        .time_modulation = if (pipeline_file_config) |config| config.time_modulation else audio.time,
        .visual_modulation = if (pipeline_file_config) |config| config.visual_modulation else audio.visual,
        .passes = effective_postprocess_passes,
        .handoff = handoff,
        .claim_overlay = claim_overlay,
        .audio_overlay = options.options.@"audio-overlay",
        .dismiss_on_input = dismiss_on_input,
        .feed_dir = feed_dir,
    };
    if (x_display) |*connection| return x11.run(connection, policy, settings, &group, &reader, &meter, version, &audio_analyzer, clock, is_managed, quiet, &terminating, if (options.options.@"audio-debug") &logAudioDebug else null) catch |err| {
        std.log.err("X11 rendering failed: {s}", .{@errorName(err)});
        return 1;
    };
    const display = wl_display.?;
    var gl_display = try GLDisplay.init(display);
    defer gl_display.deinit();

    var papers = std.ArrayListUnmanaged(*Paper){};
    defer {
        for (papers.items) |paper| paper.destroy();
        papers.deinit(allocator);
    }

    var named: ?*Output = null;
    for (policy.explicit) |output_config| {
        const output_id = output_config.id.?;
        for (registry_listener.outputs.items) |output| {
            if (!output.removed and output.ready and std.mem.eql(u8, output.name.?, output_id)) {
                if (is_managed) named = output;
                break;
            }
        } else {
            std.log.err("output with name '{s}' not found", .{output_id});
            if (is_managed) {
                try managed.reply(version, 0, .waiting_for_output);
                return 3;
            }
            std.log.info("available outputs:", .{});
            for (registry_listener.outputs.items) |out| {
                if (out.removed or !out.ready) continue;
                std.log.info("- {s} ({}x{}, {}Hz)", .{
                    out.name orelse "unknown",
                    out.width,
                    out.height,
                    out.refresh_rate,
                });
            }
            return 1;
        }
    }

    if (is_managed) {
        if (all_displays and registry_listener.missed_output) return error.ManagedOutputBindFailed;
        for (registry_listener.outputs.items) |out| {
            if (!out.removed and (named == null or named == out)) try group.targets.append(allocator, @intFromPtr(out));
        }
        if (group.targets.items.len == 0) {
            try managed.reply(version, 0, .waiting_for_output);
            return 3;
        }
    }
    var startup = true;
    var shader_validated = false;

    var next_audio_debug_ns: u64 = 0;

    while (!terminating.load(.monotonic)) {
        // Always dispatch pending events first.
        const dispatched = display.dispatchPending();
        if (dispatched != .SUCCESS) return error.DispatchFailed;
        if (dismiss_input) |dismiss| if (dismiss.requested) break;

        if (quiet) |watch| {
            const now = try std.time.Instant.now();
            const now_ns = now.since(std.mem.zeroes(std.time.Instant));
            if (now_ns >= next_quiet_check_ns) {
                if (watch.changed()) return 0;
                next_quiet_check_ns = now_ns + screensaver.recheck_ms * std.time.ns_per_ms;
            }
        }

        if (is_managed) {
            if (all_displays and registry_listener.missed_output) return error.ManagedOutputBindFailed;
            if (WaylandTargets.lost(&group, named, &registry_listener)) return managed.lostOutput(version);
            for (papers.items) |p| {
                if (p.surface.closed and !p.surface.output.removed) {
                    if (try lostAtFence(display, &group, named, &registry_listener, papers.items)) return managed.lostOutput(version);
                    break;
                }
            }
        }
        var recipe: [1]PostProcessConfig = undefined;
        group.configure(&settings, shader_source, &recipe, is_managed);
        pruneStoppedPapers(&papers);
        registry_listener.pruneRemovedOutputs();
        for (registry_listener.outputs.items) |output| {
            if (is_managed and !WaylandTargets.includes(&group, named, output)) continue;
            if (all_displays and output.invalid_done) return error.ManagedInvalidOutputMetadata;
            Paper.startIfSelected(&papers, allocator, &gl_display, &registry_listener, output, policy, settings) catch |err| {
                if (is_managed) {
                    if (try lostAtFence(display, &group, named, &registry_listener, papers.items)) return managed.lostOutput(version);
                    return err;
                }
                if (startup or isDisplayFailure(err)) return err;
                // No output at launch can defer validation of the shared source.
                if (!shader_validated and (err == error.ShaderFailedToCompile or err == error.ProgramFailedToLink)) return err;
                std.log.err("cannot start wallpaper on {s}: {}", .{ output.name.?, err });
            };
            if (papers.items.len != 0) shader_validated = true;
        }
        startup = false;

        const now = try std.time.Instant.now();
        const now_ns = now.since(std.mem.zeroes(std.time.Instant));

        const audio_update = try beat_clock.updateAudioWithClock(clock, &audio_analyzer);
        const audio_snapshot = audio_update.snapshot;
        if (options.options.@"audio-debug" and now_ns >= next_audio_debug_ns) {
            logAudioDebug(&audio_analyzer, audio_snapshot);
            next_audio_debug_ns = now_ns + std.time.ns_per_s;
        }

        var smallest_frame_cap_sleep_time: ?u64 = null;
        var has_observers = false;
        var rendered = false;
        var i: usize = 0;
        while (i < papers.items.len) {
            const paper = papers.items[i];
            // A post-swap fence may have retired this output during this pass.
            if (paper.shouldStop()) {
                i += 1;
                continue;
            }
            if (paper.frameDue(now_ns, &smallest_frame_cap_sleep_time)) {
                paper.clock_status = audio_update.clock;
                const first = !paper.presented;
                // Keep rendering the old state, but defer any pending size
                // change until the reservation has been installed or dropped.
                const draw = if (group.paramsPending()) blk: {
                    try paper.surface.makeCurrent();
                    break :blk paper.drawConfigured(audio_snapshot, &audio_analyzer.image);
                } else paper.drawFrame(audio_snapshot, &audio_analyzer.image);
                draw catch |err| {
                    if (err == error.ResizeSuspended) {
                        i += 1;
                        continue;
                    }
                    if (is_managed) {
                        if (try lostAtFence(display, &group, named, &registry_listener, papers.items)) return managed.lostOutput(version);
                        if (paper.surface.output.removed) {
                            _ = papers.orderedRemove(i);
                            paper.destroy();
                            continue;
                        }
                        return err;
                    }
                    if (isDisplayFailure(err)) return err;
                    std.log.err("stopping wallpaper on {s}: {}", .{ paper.surface.output.name.?, err });
                    _ = papers.orderedRemove(i);
                    paper.destroy();
                    continue;
                };
                rendered = true;
                if (first and claim_overlay) {
                    if (handoff) |session| {
                        paper.claimOverlayAfterSwap(session, display, papers.items);
                    }
                }
            }
            has_observers = has_observers or paper.overlay_observer != null;
            i += 1;
        }

        const watch_overlay = quiet != null or (claim_overlay and handoff != null);
        const timeout = frameTimeout(rendered, smallest_frame_cap_sleep_time, has_observers or watch_overlay or capture_enabled or clock != null or feed_dir != null);
        if (is_managed) {
            if (!group.ready and WaylandTargets.allStarted(&group, named, &registry_listener, papers.items)) {
                if (try lostAtFence(display, &group, named, &registry_listener, papers.items)) return managed.lostOutput(version);
                try reader.sendReady();
                group.ready = true;
                group.targets.clearRetainingCapacity();
            }
            const accept = !group.ready or group.trial != null or WaylandTargets.allStarted(&group, named, &registry_listener, papers.items);
            const fence = WaylandFence{ .display = display, .group = &group, .named = named, .registry = &registry_listener, .papers = papers.items };
            if (try waitForEvents(display, timeout, accept)) switch (try group.readControl(&reader, &meter, version, papers.items, &audio_analyzer, clock, accept, fence)) {
                .eof => return 0,
                .lost => return managed.lostOutput(version),
                .keep => {},
            };
        } else {
            _ = try waitForEvents(display, timeout, null);
        }
    }

    return 0;
}

const QuietWatch = struct {
    path: [:0]const u8,
    // Inherited from the launcher and held until exit, including when it has
    // been unlinked. A later OFF file cannot reuse the observed device/inode.
    baseline: ?struct { fd: std.posix.fd_t, stat: std.posix.Stat },

    fn validState(info: std.posix.Stat) bool {
        return std.posix.S.ISREG(info.mode) and info.uid == std.posix.geteuid() and
            info.mode & 0o077 == 0 and info.nlink <= 1 and info.size == 4;
    }

    fn isOff(fd: std.posix.fd_t) bool {
        var bytes: [5]u8 = undefined;
        const len = std.posix.pread(fd, &bytes, 0) catch return false;
        return std.mem.eql(u8, bytes[0..len], "off\n");
    }

    fn fromLaunch(path: [:0]const u8, baseline: []const u8) ?QuietWatch {
        if (!std.fs.path.isAbsolute(path)) return null;
        if (std.mem.eql(u8, baseline, "absent")) return .{ .path = path, .baseline = null };
        const fd = std.fmt.parseInt(std.posix.fd_t, baseline, 10) catch return null;
        if (fd <= std.posix.STDERR_FILENO) return null;
        // The std fstat wrapper assumes an invalid FD is unreachable.
        if (std.posix.system.fcntl(fd, std.posix.F.GETFD) < 0) return null;
        const info = std.posix.fstat(fd) catch return null;
        if (!validState(info) or !isOff(fd)) return null;
        return .{ .path = path, .baseline = .{ .fd = fd, .stat = info } };
    }

    pub fn changed(self: QuietWatch) bool {
        // Reopen the configured path: a profile may first appear while a
        // fallback is running. Refuse unreadable/unsafe state, never follow
        // a symlink in place of the profile directory or state file.
        const dir = std.posix.openZ(self.path, .{
            .ACCMODE = .RDONLY,
            .CLOEXEC = true,
            .DIRECTORY = true,
            .NOFOLLOW = true,
        }, 0) catch |err| return err != error.FileNotFound or self.baseline != null;
        defer std.posix.close(dir);
        const info = std.posix.fstat(dir) catch return true;
        if (info.uid != std.posix.geteuid() or info.mode & 0o077 != 0) return true;
        const current = std.posix.fstatatZ(dir, "quiet-mode", std.posix.AT.SYMLINK_NOFOLLOW) catch |err|
            return err != error.FileNotFound or self.baseline != null;
        const baseline = self.baseline orelse return true;
        return !validState(current) or current.dev != baseline.stat.dev or
            current.ino != baseline.stat.ino or !isOff(baseline.fd);
    }
};

fn frameTimeout(rendered: bool, sleep_ns: ?u64, bounded: bool) i32 {
    if (rendered) return 0;
    if (sleep_ns) |ns| {
        const ms: i32 = @intCast(std.math.divCeil(u64, ns, std.time.ns_per_ms) catch unreachable);
        return if (bounded) @min(ms, screensaver.recheck_ms) else ms;
    }
    return if (bounded) screensaver.recheck_ms else -1;
}

test "standalone frame timeout rounds up only positive delays" {
    try std.testing.expectEqual(1, frameTimeout(false, 1, false));
    try std.testing.expectEqual(1, frameTimeout(false, 500 * std.time.ns_per_us, false));
    try std.testing.expectEqual(0, frameTimeout(false, 0, false));
    try std.testing.expectEqual(-1, frameTimeout(false, null, false));
}

test "uncapped callbacks do not consume another output's capped deadline" {
    var capped = FramePacing{ .callback = undefined, .target_frame_interval_ns = 10_000_000, .next_frame_time = 5_000_000 };
    var uncapped = FramePacing{ .callback = undefined };
    var ready = true;
    var other_ready = true;
    var delay: ?u64 = null;
    try std.testing.expect(!capped.due(0, &delay, &ready, false, false));
    try std.testing.expect(uncapped.due(0, &delay, &other_ready, false, false));
    try std.testing.expectEqual(0, frameTimeout(true, delay, false));
    delay = null;
    try std.testing.expect(!uncapped.due(1, &delay, &other_ready, false, false));
    try std.testing.expect(!capped.due(1, &delay, &ready, false, false));
    try std.testing.expectEqual(5, frameTimeout(false, delay, false));
    try std.testing.expect(capped.due(5_000_000, &delay, &ready, false, false));
}

test "handoff rechecks a stalled compositor without delaying sooner frames or control" {
    try std.testing.expectEqual(screensaver.recheck_ms, frameTimeout(false, null, true));
    try std.testing.expectEqual(screensaver.recheck_ms, frameTimeout(false, std.time.ns_per_s, true));
    try std.testing.expectEqual(2, frameTimeout(false, std.time.ns_per_ms + 1, true));
    try std.testing.expectEqual(0, frameTimeout(true, null, true));
    try std.testing.expectEqual(-1, frameTimeout(false, null, false));
}

/// Order an admission decision after the swap on this connection. The sync
/// dispatches earlier registry/layer events; it is not presentation feedback
/// and cannot predict a removal after this boundary. Never fence ordinary frames.
const WaylandFence = struct {
    display: *wl.Display,
    group: *const ManagedSet,
    named: ?*Output,
    registry: *const RegistryListener,
    papers: []const *Paper,

    pub fn snapshotTargets(self: WaylandFence, allocator: Allocator, targets: *@import("managed_set.zig").Targets) !void {
        try targets.ensureTotalCapacity(allocator, self.papers.len);
        for (self.papers) |paper| targets.appendAssumeCapacity(paper.target());
    }

    pub fn lost(self: WaylandFence) !bool {
        return lostAtFence(self.display, self.group, self.named, self.registry, self.papers);
    }
};

fn lostAtFence(display: *wl.Display, group: *const ManagedSet, named: ?*Output, registry: *const RegistryListener, papers: []const *Paper) !bool {
    if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;
    if (named == null and registry.missed_output) return error.ManagedOutputBindFailed;
    if (WaylandTargets.lost(group, named, registry)) return true;
    for (papers) |p| {
        if (p.surface.output.removed) continue;
        if (p.surface.closed) return error.ManagedLayerClosed;
        if (named == null and p.surface.output.invalid_done) return error.ManagedInvalidOutputMetadata;
    }
    return false;
}

/// Flush and read Wayland with a timeout. In managed mode also watch the
/// control pipe, without blocking in dispatch while it has pending work.
fn waitForEvents(display: *wl.Display, timeout: i32, accept: ?bool) !bool {
    if (!display.prepareRead()) return false;
    var prepared = true;
    defer if (prepared) display.cancelRead();
    var fds = [_]std.posix.pollfd{
        .{ .fd = display.getFd(), .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = std.posix.STDIN_FILENO, .events = if (accept orelse false) std.posix.POLL.IN else 0, .revents = 0 },
    };
    switch (display.flush()) {
        .SUCCESS => {},
        .AGAIN => fds[0].events |= std.posix.POLL.OUT,
        else => return error.DisplayFlushFailed,
    }
    _ = try std.posix.poll(fds[0..(if (accept == null) @as(usize, 1) else 2)], timeout);
    if (fds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL) != 0) return error.DispatchFailed;
    if (fds[0].revents & std.posix.POLL.IN != 0) {
        prepared = false;
        if (display.readEvents() != .SUCCESS) return error.DispatchFailed;
        // Process a possible output loss/configure before handling control.
        return false;
    }
    return fds[1].revents != 0;
}

fn setRenderFrame(callback: *wl.Callback, event: wl.Callback.Event, render_frame: *bool) void {
    _ = callback;
    switch (event) {
        .done => {
            render_frame.* = true;
        },
    }
}

fn validStrength(value: f64, maximum: f64) bool {
    // Reject negative input even when parsing underflows to signed zero.
    return std.math.isFinite(value) and !std.math.signbit(value) and value <= maximum;
}
fn parseBrightness(text: []const u8) !u8 {
    if (text.len == 0) return error.InvalidBrightness;
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidBrightness;
    const value = try std.fmt.parseInt(u8, text, 10);
    if (value > 100) return error.InvalidBrightness;
    return value;
}

test "brightness accepts only whole decimal percentages" {
    for ([_][]const u8{ "0", "50", "100" }, [_]u8{ 0, 50, 100 }) |text, n| try std.testing.expectEqual(n, try parseBrightness(text));
    for ([_][]const u8{ "", "-1", "+1", "0x10", "1_0", "0.5", "101", "256" }) |text| {
        if (parseBrightness(text)) |_| return error.ExpectedInvalidBrightness else |_| {}
    }
}

fn isValidOpacity(value: f32) bool {
    return std.math.isFinite(value) and value >= 0.0 and value <= 1.0;
}

test "isValidOpacity accepts unit interval and rejects outside values" {
    try std.testing.expect(isValidOpacity(0.0));
    try std.testing.expect(isValidOpacity(0.35));
    try std.testing.expect(isValidOpacity(1.0));
    try std.testing.expect(!isValidOpacity(-0.1));
    try std.testing.expect(!isValidOpacity(1.1));
    try std.testing.expect(!isValidOpacity(std.math.nan(f32)));
    try std.testing.expect(!isValidOpacity(std.math.inf(f32)));
}

test "strength validation checks bounds before narrowing to f32" {
    try std.testing.expect(validStrength(0, 10));
    try std.testing.expect(validStrength(10, 10));
    try std.testing.expect(!validStrength(10.00000001, 10));
    try std.testing.expect(!validStrength(-0.0, 1));
    try std.testing.expect(!validStrength(std.math.nan(f64), 1));
    try std.testing.expect(!validStrength(std.math.inf(f64), 1));
}

fn logAudioDebug(audio_analyzer: *const AudioAnalyzer, snapshot: @import("audio.zig").Snapshot) void {
    const target = audio_analyzer.activeTarget() orelse "(none)";
    const both = audio_analyzer.capture_mode == .both;
    std.log.info(
        "audio-debug mode={s} {s}={s}{s}{s} active={d:.0} level={d:.2} bass={d:.2} mid={d:.2} treble={d:.2} beat={d:.2} impact={d:.2} energy={d:.2} drive={d:.2} brightness={d:.2}",
        .{
            audio_analyzer.captureModeLabel(),
            if (both) "sink" else "target",
            target,
            if (both) " source=" else "",
            if (both) audio_analyzer.source_target orelse "(none)" else "",
            snapshot.active,
            snapshot.level,
            snapshot.bass,
            snapshot.mid,
            snapshot.treble,
            snapshot.beat,
            snapshot.impact,
            snapshot.energy,
            snapshot.drive,
            snapshot.brightness,
        },
    );
}
