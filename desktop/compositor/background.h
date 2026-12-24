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

/* Read a PPM P6 or ASCII P3 into BGRA bytes (DRM_FORMAT_ARGB8888
 * little-endian memory order: blue, green, red, 255), row-major,
 * width*height*4 bytes. Samples scale from any maxval 1..65535 to 8 bits.
 * The caller frees *pixels. */
bool jw_load_ppm(const char *path, int *width, int *height,
	unsigned char **pixels, char *err, size_t errlen);

/* Cover-fit source crop for an image in a box: the centered sub-rect of the
 * image that fills the box without stretching (aspect preserved). out is x,
 * y, width and height in image pixels; false for a non-positive dimension. */
bool jw_cover_source(int image_width, int image_height, int box_width,
	int box_height, double out[4]);

#endif
