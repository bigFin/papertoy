/* Test-only EGL interposer; compare live GL state before the HUD and at swap. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef void (*Proc)(void);
typedef Proc (*GetProc)(const char *);
typedef unsigned int (*Swap)(void *, void *);
static GetProc get_proc;
static void (*use_program)(unsigned int);
static void (*draw_elements)(unsigned int, int, unsigned int, const void *);
static void (*get_integer)(unsigned int, int *);
static unsigned char (*is_enabled)(unsigned int);
static void (*enable)(unsigned int);
static unsigned int draws;
static int saved, reported, force_blend, before[6];

static void state(int result[6]) {
    /* GL_CURRENT_PROGRAM, then GL_BLEND_SRC/DST for RGB and alpha. */
    const unsigned int params[] = {0x8B8D, 0x80C9, 0x80C8, 0x80CB, 0x80CA};
    for (unsigned int i = 0; i < sizeof(params) / sizeof(*params); ++i)
        get_integer(params[i], &result[i]);
    result[5] = is_enabled(0x0BE2); /* GL_BLEND */
}

static void fail(const char *message) {
    fprintf(stderr, "HUD state probe failed: %s\n", message);
    exit(1);
}

static void observe_use(unsigned int program) {
    if (draws == 1 && !saved) {
        state(before);
        saved = 1;
    }
    use_program(program);
}

static void observe_draw(unsigned int mode, int count, unsigned int type, const void *indices) {
    if (++draws == 2) {
        int hud[6];
        state(hud);
        if (!saved || hud[0] == before[0] || !hud[5])
            fail("second draw must use a different program with blending enabled");
    }
    draw_elements(mode, count, type, indices);
    /* Exercise an enabled caller without changing the wallpaper it already drew. */
    if (draws == 1 && force_blend) enable(0x0BE2);
}

Proc eglGetProcAddress(const char *name) {
    if (!get_proc) {
        get_proc = (GetProc)dlsym(RTLD_NEXT, "eglGetProcAddress");
        if (!get_proc) fail("EGL procedure loader not found");
        get_integer = (void (*)(unsigned int, int *))get_proc("glGetIntegerv");
        is_enabled = (unsigned char (*)(unsigned int))get_proc("glIsEnabled");
        enable = (void (*)(unsigned int))get_proc("glEnable");
        force_blend = getenv("PAPERTOY_TEST_HUD_FORCE_BLEND") != NULL;
    }
    Proc native = get_proc(name);
    if (!strcmp(name, "glUseProgram")) {
        use_program = (void (*)(unsigned int))native;
        return (Proc)observe_use;
    }
    if (!strcmp(name, "glDrawElements")) {
        draw_elements = (void (*)(unsigned int, int, unsigned int, const void *))native;
        return (Proc)observe_draw;
    }
    return native;
}

unsigned int eglSwapBuffers(void *display, void *surface) {
    int after[6];
    if (draws != 2 || !saved) fail("expected one wallpaper draw and one HUD draw");
    state(after);
    if (memcmp(before, after, sizeof(before))) fail("HUD did not restore the program and blend state");
    if (!reported) {
        fprintf(stderr, "HUD restored GL state: %d %d %d %d %d\n",
                after[1], after[2], after[3], after[4], after[5]);
        reported = 1;
    }
    draws = 0;
    saved = 0;
    Swap swap = (Swap)dlsym(RTLD_NEXT, "eglSwapBuffers");
    if (!swap) fail("EGL swap function not found");
    return swap(display, surface);
}
