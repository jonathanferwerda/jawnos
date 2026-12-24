/* Compositor-drawn JawnOS title bars.
 *
 * Pure C: no wlroots, no Wayland, no mutable global state. It renders one bar
 * into an ARGB8888 pixel buffer (memory byte order blue, green, red, alpha --
 * the same layout background.c and the compositor's scene buffers use) with a
 * dependency-free 5x7 bitmap font covering printable ASCII, and it exposes the
 * bar geometry so main.c can place the chrome consistently above the content.
 *
 * Geometry contract (documented in README.md):
 *   - the bar is JW_TITLEBAR_HEIGHT pixels tall and exactly as wide as the
 *     window content it labels;
 *   - it is drawn ABOVE the content: in content coordinates its origin is
 *     (0, -(JW_TITLEBAR_HEIGHT + border)) and the chrome consumes
 *     content_offset_y pixels above the client surface;
 *   - the compositor leaves the client configure size untouched, so the window
 *     model and the page-window list geometry keep describing the content rect;
 *   - per-window snapshots keep reporting the content rect only: the bar is
 *     compositor chrome and is excluded from the capture bounds.
 */
#ifndef JAWNOS_TITLEBAR_H
#define JAWNOS_TITLEBAR_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define JW_TITLEBAR_HEIGHT 22
#define JW_TITLEBAR_PAD 8
#define JW_TITLEBAR_GLYPH_W 5
#define JW_TITLEBAR_GLYPH_H 7
#define JW_TITLEBAR_GLYPH_GAP 1
#define JW_TITLEBAR_FIRST_CHAR 0x20
#define JW_TITLEBAR_LAST_CHAR 0x7e
#define JW_TITLEBAR_LABEL_MAX 256

typedef struct jw_titlebar_layout {
	int bar_x;             /* bar origin, content coordinates */
	int bar_y;
	int bar_width;         /* == content width */
	int bar_height;        /* == JW_TITLEBAR_HEIGHT */
	int content_offset_y;  /* chrome height above the content (bar + border) */
	int total_height;      /* content height + chrome */
} jw_titlebar_layout;

typedef struct jw_titlebar_rect {
	int x, y, width, height;
} jw_titlebar_rect;

/* Focus-aware palette: the accent bar under a focused window, a neutral grey
 * one otherwise, plus a readable ink colour and a separator line. */
bool jw_titlebar_colour(bool focused, uint8_t bg[3], uint8_t ink[3],
	uint8_t line[3]);

/* Window-control buttons drawn at the right end of the bar. Native toplevels
 * show them; page-surface rows have no close/minimize channel back to the
 * page yet, so the caller renders them without controls. */
typedef enum jw_titlebar_button {
	JW_TITLEBAR_BUTTON_NONE = 0,
	JW_TITLEBAR_BUTTON_MINIMIZE,
	JW_TITLEBAR_BUTTON_FULLSCREEN,
	JW_TITLEBAR_BUTTON_CLOSE,
} jw_titlebar_button;

#define JW_TITLEBAR_BUTTON_W 22
#define JW_TITLEBAR_BUTTON_COUNT 3

/* The bar-local rect of one control button, false for NONE or a bar too
 * narrow to hold the control strip. */
bool jw_titlebar_button_rect(int bar_width, jw_titlebar_button button,
	jw_titlebar_rect *out);

/* Which control button is at bar-local (x, y), or NONE. The strip is only
 * present when the controls fit in bar_width. */
jw_titlebar_button jw_titlebar_button_at(int bar_width, int x, int y);

/* The 7 rows of a glyph, most significant bit of each row being the leftmost
 * pixel (bit 4..bit 0). Non-printable input falls back to '?'. */
const uint8_t *jw_titlebar_glyph(int ch);

/* Pixel width of `text` in this font, 0 for empty/NULL text. Each UTF-8 code
 * point counts as one glyph (non-ASCII renders the '?' fallback). */
int jw_titlebar_text_width(const char *text);

/* Compose the bar label from the app id and the window title and copy it into
 * out, truncating with a two-dot marker so it fits bar_width, leaving room for
 * the control strip when controls is true. */
bool jw_titlebar_label(const char *app_id, const char *title, int bar_width,
	bool controls, char *out, size_t outlen);

/* Bar geometry for a content rect. border is the frame thickness the bar sits
 * on top of; width/height are clamped to at least 1. */
jw_titlebar_layout jw_titlebar_geometry(int content_width,
	int content_height, int border);

/* The bar rect in absolute output coordinates for a content origin. */
void jw_titlebar_absolute(int content_x, int content_y, int content_width,
	int content_height, int border, jw_titlebar_rect *out);

/* Render a bar into pixels (ARGB8888 byte order, `stride` bytes per row).
 * The buffer must be at least (size_t)stride * height bytes. controls draws
 * the minimize/fullscreen/close buttons at the right end. */
bool jw_titlebar_render(uint8_t *pixels, int width, int height, int stride,
	const char *app_id, const char *title, bool focused, bool controls);

#endif
