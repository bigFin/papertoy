//! Desktop GL without ever connecting to an EGL default display.
const gl = @import("zgl");
const egl = @cImport({
    @cInclude("EGL/egl.h");
    @cInclude("EGL/eglext.h");
});

fn proc(_: void, name: [:0]const u8) ?gl.binding.FunctionPointer {
    return egl.eglGetProcAddress(name);
}

pub const Context = struct {
    display: egl.EGLDisplay,
    context: egl.EGLContext,
    surface: egl.EGLSurface,

    pub fn surfaceless() !Context {
        return create(egl.eglGetPlatformDisplay(egl.EGL_PLATFORM_SURFACELESS_MESA, null, null), false);
    }

    pub fn offline() !Context {
        return surfaceless() catch |fallback| {
            const query: egl.PFNEGLQUERYDEVICESEXTPROC = @ptrCast(egl.eglGetProcAddress("eglQueryDevicesEXT"));
            const get_display: egl.PFNEGLGETPLATFORMDISPLAYEXTPROC = @ptrCast(egl.eglGetProcAddress("eglGetPlatformDisplayEXT"));
            var devices: [32]egl.EGLDeviceEXT = undefined;
            var count: egl.EGLint = 0;
            if (query == null or get_display == null or query.?(@intCast(devices.len), &devices, &count) != egl.EGL_TRUE) return fallback;
            for (devices[0..@min(devices.len, @as(usize, @intCast(@max(0, count))))]) |device| {
                const display = get_display.?(egl.EGL_PLATFORM_DEVICE_EXT, device, null);
                return create(display, true) catch continue;
            }
            return fallback;
        };
    }

    fn create(display: egl.EGLDisplay, allow_pbuffer: bool) !Context {
        if (display == null) return error.NoSurfacelessDisplay;
        if (egl.eglInitialize(display, null, null) == egl.EGL_FALSE) return error.EglInitialize;
        errdefer _ = egl.eglTerminate(display);
        if (egl.eglBindAPI(egl.EGL_OPENGL_API) == egl.EGL_FALSE) return error.DesktopGLUnavailable;
        var config: egl.EGLConfig = null;
        var count: egl.EGLint = 0;
        if (egl.eglChooseConfig(display, &[_]egl.EGLint{ egl.EGL_SURFACE_TYPE, egl.EGL_PBUFFER_BIT, egl.EGL_RENDERABLE_TYPE, egl.EGL_OPENGL_BIT, egl.EGL_NONE }, &config, 1, &count) == egl.EGL_FALSE or count != 1) return error.NoCoreConfig;
        const context = egl.eglCreateContext(display, config, null, &[_]egl.EGLint{ egl.EGL_CONTEXT_MAJOR_VERSION, 3, egl.EGL_CONTEXT_MINOR_VERSION, 3, egl.EGL_CONTEXT_OPENGL_PROFILE_MASK, egl.EGL_CONTEXT_OPENGL_CORE_PROFILE_BIT, egl.EGL_NONE }) orelse return error.NoCoreContext;
        errdefer _ = egl.eglDestroyContext(display, context);
        var surface: egl.EGLSurface = null;
        errdefer if (surface != null) {
            _ = egl.eglDestroySurface(display, surface);
        };
        if (egl.eglMakeCurrent(display, null, null, context) == egl.EGL_FALSE) {
            if (!allow_pbuffer) return error.NoSurfacelessContext;
            surface = egl.eglCreatePbufferSurface(display, config, &[_]egl.EGLint{ egl.EGL_WIDTH, 1, egl.EGL_HEIGHT, 1, egl.EGL_NONE }) orelse return error.NoPbuffer;
            if (egl.eglMakeCurrent(display, surface, surface, context) == egl.EGL_FALSE) return error.NoPbufferContext;
        }
        errdefer _ = egl.eglMakeCurrent(display, null, null, null);
        try gl.loadExtensions({}, proc);
        return .{ .display = display, .context = context, .surface = surface };
    }

    pub fn deinit(self: Context) void {
        _ = egl.eglMakeCurrent(self.display, null, null, null);
        if (self.surface != null) _ = egl.eglDestroySurface(self.display, self.surface);
        _ = egl.eglDestroyContext(self.display, self.context);
        _ = egl.eglTerminate(self.display);
    }
};
