#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// The console's font uses no full-width glyphs on the last scanline.
int main(int argc, char **argv)
{
    if (argc != 2)
        return 1;
    FILE *image = fopen(argv[1], "rb");
    unsigned width, height, max;
    if (!image || fscanf(image, "P6 %u %u %u", &width, &height, &max) != 3 ||
        max != 255 || fgetc(image) != '\n' || width < 640 || height < 400 ||
        width > 4096 || height > 4096)
        return 1;
    size_t size = (size_t)width * height * 3;
    unsigned char *pixels = malloc(size);
    if (!pixels || fread(pixels, 1, size, image) != size)
        return 1;
    fclose(image);

    unsigned scale = width >= 1280 && height >= 800 ? 2 : 1;
    unsigned left = (width - 640 * scale) / 2;
    unsigned top = (height - 400 * scale) / 2;
    unsigned cols = 8 * scale;
    for (unsigned row = 0; row < 25; ++row) {
        size_t y = top + (row * 16 + 15) * scale;
        for (unsigned col = 0; col < 80; ++col) {
            unsigned char *pixel = pixels + (y * width + left + col * cols) * 3;
            if (!(pixel[0] | pixel[1] | pixel[2]))
                continue;
            unsigned x = 1;
            while (x < cols && !memcmp(pixel, pixel + x * 3, 3))
                ++x;
            if (x == cols)
                printf("%u,%u\n", row, col);
        }
    }
    free(pixels);
}
