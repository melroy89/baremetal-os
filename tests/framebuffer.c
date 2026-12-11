#define _GNU_SOURCE
#include <assert.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>

int test_fb_init(void *info);
void test_fb_draw(unsigned cell, unsigned value, unsigned cursor);

enum { HEIGHT = 400, LAST_CELL = 1999, GUARD = 16, SENTINEL = 0xa5 };

struct mode {
    uint8_t reserved[88];
    uint64_t address;
    uint32_t pitch, width, height;
    uint8_t bits, type, align[2], rgb[6];
};

static void check_stores(struct mode *mode, uint8_t *pixels, unsigned bytes,
                         unsigned width, unsigned padding, int blue_first)
{
    mode->pitch = width * bytes + padding;
    mode->width = width;
    mode->height = HEIGHT;
    mode->bits = bytes * 8;
    mode->rgb[0] = blue_first ? 16 : 0;
    mode->rgb[2] = 8;
    mode->rgb[4] = blue_first ? 0 : 16;
    memset(pixels, SENTINEL, mode->pitch * HEIGHT + GUARD);
    assert(test_fb_init(mode) == 1);

    // Paint the final cell red. For width 640 this includes the last pixel.
    test_fb_draw(LAST_CELL, 0x4020, 0);
    for (unsigned y = 0; y < HEIGHT; ++y) {
        const uint8_t *row = pixels + y * mode->pitch;
        for (unsigned x = 0; x < width; ++x) {
            for (unsigned channel = 0; channel < bytes; ++channel) {
                unsigned red = blue_first ? 2 : 0;
                int painted = y >= 384 && x >= 632 && x < 640;
                assert(row[x * bytes + channel] == (painted && channel == red ? 170 : 0));
            }
        }
        for (unsigned i = width * bytes; i < mode->pitch; ++i)
            assert(row[i] == SENTINEL);
    }
    for (unsigned i = 0; i < GUARD; ++i)
        assert(pixels[mode->pitch * HEIGHT + i] == SENTINEL);
}

int main(void)
{
    const size_t mapping = 2 * 1024 * 1024;
    struct mode *mode = mmap(NULL, mapping, PROT_READ | PROT_WRITE,
                            MAP_PRIVATE | MAP_ANONYMOUS | MAP_32BIT, -1, 0);
    assert(mode != MAP_FAILED);
    uint8_t *pixels = (uint8_t *)mode + 4096;
    uint32_t flags = 1u << 12;
    memcpy(mode->reserved, &flags, sizeof(flags));
    mode->address = (uintptr_t)pixels;
    mode->type = 1;
    mode->rgb[1] = mode->rgb[3] = mode->rgb[5] = 8;
    check_stores(mode, pixels, 3, 640, 0, 0);
    check_stores(mode, pixels, 3, 641, 5, 1);
    check_stores(mode, pixels, 4, 640, 0, 1);
    check_stores(mode, pixels, 4, 641, 7, 0);

    // Extended glyphs must draw foreground pixels in the right cell.
    test_fb_draw(0, 0x07e9, 0);
    test_fb_draw(1, 0x0780, 0);
    for (unsigned cell = 0; cell < 2; ++cell) {
        unsigned lit = 0;
        for (unsigned y = 0; y < 16; ++y)
            for (unsigned x = 0; x < 8; ++x)
                lit += pixels[y * mode->pitch + (cell * 8 + x) * 4] != 0;
        assert(lit > 0 && lit < 128);
    }

    pixels[0] = SENTINEL;
    unsigned pitch = mode->pitch;
    mode->pitch = 1;
    assert(test_fb_init(mode) == 2);
    mode->pitch = pitch;
    mode->rgb[0] = mode->rgb[2];
    assert(test_fb_init(mode) == 2);
    mode->rgb[0] = 25;
    assert(test_fb_init(mode) == 2);
    mode->rgb[0] = 0;
    mode->address = UINT64_C(0xfffffff0);
    assert(test_fb_init(mode) == 2);
    assert(pixels[0] == SENTINEL);
    munmap(mode, mapping);
}
