/* Pure helpers for the compositor background: colour parsing and a PPM P6
 * loader. Kept free of wlroots so wm_test can exercise them on any machine.
 */
#ifndef JAWNOS_BACKGROUND_H
#define JAWNOS_BACKGROUND_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* Accepts #RRGGBB or RRGGBB. Returns the three colour bytes (sRGB). */
bool jw_parse_colour(const char *text, uint8_t rgb[3]);

/* Read a binary PPM P6 into BGRA bytes (DRM_FORMAT_ARGB8888 little-endian
 * memory order: blue, green, red, 255), row-major, width*height*4 bytes.
 * The caller frees *pixels. */
bool jw_load_ppm(const char *path, int *width, int *height,
	unsigned char **pixels, char *err, size_t errlen);

#endif
