// SPDX-License-Identifier: GPL-3.0-only
// Keep libpng's setjmp/longjmp error handling entirely inside C. The simplified
// API would convert samples to sRGB, which changes data textures.
#include <png.h>
#include <string.h>

struct input {
    const unsigned char *data;
    size_t left;
};

static void read_bytes(png_structp png, png_bytep out, size_t n) {
    struct input *in = png_get_io_ptr(png);
    if (n > in->left) png_error(png, "short PNG");
    memcpy(out, in->data, n);
    in->data += n;
    in->left -= n;
}

static void fail(png_structp png, const char *message) {
    (void)message;
    png_longjmp(png, 1);
}

int decode_png_rows(const unsigned char *data, size_t len, unsigned width,
                    unsigned height, unsigned char **rows) {
    struct input in = { data, len };
    png_structp png = png_create_read_struct(PNG_LIBPNG_VER_STRING, NULL, fail, fail);
    if (!png) return 0;
    png_infop info = png_create_info_struct(png);
    if (!info) {
        png_destroy_read_struct(&png, NULL, NULL);
        return 0;
    }
    if (setjmp(png_jmpbuf(png))) {
        png_destroy_read_struct(&png, &info, NULL);
        return 0;
    }
    png_set_read_fn(png, &in, read_bytes);
    png_set_crc_action(png, PNG_CRC_ERROR_QUIT, PNG_CRC_ERROR_QUIT);
    // Skip ancillary metadata (including compressed profiles and text), but
    // keep PLTE and tRNS. No gamma, alpha premultiplication or color management.
    png_set_keep_unknown_chunks(png, PNG_HANDLE_CHUNK_NEVER, NULL, -1);
    png_read_info(png, info);
    if (png_get_image_width(png, info) != width || png_get_image_height(png, info) != height)
        png_error(png, "unexpected dimensions");
    int type = png_get_color_type(png, info);
    png_set_expand(png);
    png_set_strip_16(png);
    if (!(type & PNG_COLOR_MASK_COLOR)) png_set_gray_to_rgb(png);
    if (!(type & PNG_COLOR_MASK_ALPHA) && !png_get_valid(png, info, PNG_INFO_tRNS))
        png_set_add_alpha(png, 255, PNG_FILLER_AFTER);
    png_set_interlace_handling(png);
    png_read_update_info(png, info);
    if (png_get_rowbytes(png, info) != width * 4) png_error(png, "unexpected stride");
    png_read_image(png, rows);
    png_read_end(png, NULL);
    png_destroy_read_struct(&png, &info, NULL);
    return in.left == 0;
}
