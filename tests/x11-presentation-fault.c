// SPDX-License-Identifier: GPL-3.0-only
// Test-only fault: reject RGBA8 storage at the resized presentation size.
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef void (*Proc)(void);
typedef Proc (*GetProc)(const char *);
typedef void (*TexImage)(unsigned int, int, int, int, int, int, unsigned int, unsigned int, const void *);
typedef unsigned int (*GetError)(void);

static TexImage real_tex_image;
static GetError real_get_error;
static _Thread_local int failed;

static void tex_image(unsigned int target, int level, int internalformat,
                      int width, int height, int border, unsigned int format,
                      unsigned int type, const void *pixels) {
    const char *marker = getenv("PAPERTOY_TEST_X11_FBO_FAULT");
    if (marker && width == 320 && height == 240 && internalformat == 0x8058 && access(marker, F_OK) == 0) {
        failed = 1; // Emulate GL_OUT_OF_MEMORY without exhausting the GPU.
        return;
    }
    real_tex_image(target, level, internalformat, width, height, border, format, type, pixels);
}

static unsigned int get_error(void) {
    if (!failed) return real_get_error();
    failed = 0;
    return 0x0505;
}

Proc eglGetProcAddress(const char *name) {
    GetProc next = (GetProc)dlsym(RTLD_NEXT, "eglGetProcAddress");
    if (!next) abort();
    Proc original = next(name);
    if (original && !strcmp(name, "glTexImage2D")) {
        real_tex_image = (TexImage)original;
        return (Proc)tex_image;
    }
    if (original && !strcmp(name, "glGetError")) {
        real_get_error = (GetError)original;
        return (Proc)get_error;
    }
    return original;
}
