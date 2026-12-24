/* Compositor-drawn JawnOS title bars: pure pixel and layout helpers. */
#include "titlebar.h"

#include <stdio.h>
#include <string.h>

static const uint8_t GLYPHS[95][7] = {
	{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 }, /*   */
	{ 0x04, 0x04, 0x04, 0x04, 0x00, 0x04, 0x00 }, /* ! */
	{ 0x0a, 0x0a, 0x0a, 0x00, 0x00, 0x00, 0x00 }, /* " */
	{ 0x00, 0x0a, 0x1f, 0x0a, 0x1f, 0x0a, 0x00 }, /* # */
	{ 0x00, 0x0e, 0x14, 0x0e, 0x05, 0x0e, 0x00 }, /* $ */
	{ 0x10, 0x12, 0x04, 0x08, 0x12, 0x02, 0x00 }, /* % */
	{ 0x00, 0x08, 0x14, 0x08, 0x14, 0x0a, 0x00 }, /* & */
	{ 0x04, 0x04, 0x04, 0x00, 0x00, 0x00, 0x00 }, /* ' */
	{ 0x04, 0x08, 0x08, 0x08, 0x08, 0x04, 0x00 }, /* ( */
	{ 0x08, 0x04, 0x04, 0x04, 0x04, 0x08, 0x00 }, /* ) */
	{ 0x00, 0x0a, 0x04, 0x0e, 0x04, 0x0a, 0x00 }, /* * */
	{ 0x00, 0x04, 0x04, 0x1f, 0x04, 0x04, 0x00 }, /* + */
	{ 0x00, 0x00, 0x00, 0x00, 0x06, 0x04, 0x08 }, /* , */
	{ 0x00, 0x00, 0x00, 0x1e, 0x00, 0x00, 0x00 }, /* - */
	{ 0x00, 0x00, 0x00, 0x00, 0x0c, 0x0c, 0x00 }, /* . */
	{ 0x00, 0x02, 0x04, 0x08, 0x10, 0x00, 0x00 }, /* / */
	{ 0x04, 0x0a, 0x0a, 0x0a, 0x0a, 0x04, 0x00 }, /* 0 */
	{ 0x04, 0x0c, 0x04, 0x04, 0x04, 0x0e, 0x00 }, /* 1 */
	{ 0x0c, 0x12, 0x02, 0x04, 0x08, 0x1e, 0x00 }, /* 2 */
	{ 0x1e, 0x02, 0x0c, 0x02, 0x12, 0x0c, 0x00 }, /* 3 */
	{ 0x04, 0x0c, 0x14, 0x1e, 0x04, 0x04, 0x00 }, /* 4 */
	{ 0x1e, 0x10, 0x1c, 0x02, 0x12, 0x0c, 0x00 }, /* 5 */
	{ 0x0c, 0x10, 0x1c, 0x12, 0x12, 0x0c, 0x00 }, /* 6 */
	{ 0x1e, 0x02, 0x04, 0x04, 0x08, 0x08, 0x00 }, /* 7 */
	{ 0x0c, 0x12, 0x0c, 0x12, 0x12, 0x0c, 0x00 }, /* 8 */
	{ 0x0c, 0x12, 0x12, 0x0e, 0x02, 0x0c, 0x00 }, /* 9 */
	{ 0x00, 0x0c, 0x0c, 0x00, 0x0c, 0x0c, 0x00 }, /* : */
	{ 0x00, 0x0c, 0x0c, 0x00, 0x0c, 0x08, 0x10 }, /* ; */
	{ 0x00, 0x02, 0x04, 0x08, 0x04, 0x02, 0x00 }, /* < */
	{ 0x00, 0x00, 0x1e, 0x00, 0x1e, 0x00, 0x00 }, /* = */
	{ 0x00, 0x08, 0x04, 0x02, 0x04, 0x08, 0x00 }, /* > */
	{ 0x04, 0x0a, 0x02, 0x04, 0x00, 0x04, 0x00 }, /* ? */
	{ 0x0c, 0x12, 0x16, 0x16, 0x10, 0x0c, 0x00 }, /* @ */
	{ 0x0c, 0x12, 0x12, 0x1e, 0x12, 0x12, 0x00 }, /* A */
	{ 0x1c, 0x12, 0x1c, 0x12, 0x12, 0x1c, 0x00 }, /* B */
	{ 0x0c, 0x12, 0x10, 0x10, 0x12, 0x0c, 0x00 }, /* C */
	{ 0x1c, 0x12, 0x12, 0x12, 0x12, 0x1c, 0x00 }, /* D */
	{ 0x1e, 0x10, 0x1c, 0x10, 0x10, 0x1e, 0x00 }, /* E */
	{ 0x1e, 0x10, 0x1c, 0x10, 0x10, 0x10, 0x00 }, /* F */
	{ 0x0c, 0x12, 0x10, 0x16, 0x12, 0x0e, 0x00 }, /* G */
	{ 0x12, 0x12, 0x1e, 0x12, 0x12, 0x12, 0x00 }, /* H */
	{ 0x0e, 0x04, 0x04, 0x04, 0x04, 0x0e, 0x00 }, /* I */
	{ 0x02, 0x02, 0x02, 0x02, 0x12, 0x0c, 0x00 }, /* J */
	{ 0x12, 0x14, 0x18, 0x18, 0x14, 0x12, 0x00 }, /* K */
	{ 0x10, 0x10, 0x10, 0x10, 0x10, 0x1e, 0x00 }, /* L */
	{ 0x12, 0x1e, 0x1e, 0x12, 0x12, 0x12, 0x00 }, /* M */
	{ 0x12, 0x1a, 0x1a, 0x16, 0x16, 0x12, 0x00 }, /* N */
	{ 0x0c, 0x12, 0x12, 0x12, 0x12, 0x0c, 0x00 }, /* O */
	{ 0x1c, 0x12, 0x12, 0x1c, 0x10, 0x10, 0x00 }, /* P */
	{ 0x0c, 0x12, 0x12, 0x12, 0x1a, 0x0c, 0x02 }, /* Q */
	{ 0x1c, 0x12, 0x12, 0x1c, 0x14, 0x12, 0x00 }, /* R */
	{ 0x0c, 0x12, 0x08, 0x04, 0x12, 0x0c, 0x00 }, /* S */
	{ 0x0e, 0x04, 0x04, 0x04, 0x04, 0x04, 0x00 }, /* T */
	{ 0x12, 0x12, 0x12, 0x12, 0x12, 0x0c, 0x00 }, /* U */
	{ 0x12, 0x12, 0x12, 0x12, 0x0c, 0x0c, 0x00 }, /* V */
	{ 0x12, 0x12, 0x12, 0x1e, 0x1e, 0x12, 0x00 }, /* W */
	{ 0x12, 0x12, 0x0c, 0x0c, 0x12, 0x12, 0x00 }, /* X */
	{ 0x0a, 0x0a, 0x0a, 0x04, 0x04, 0x04, 0x00 }, /* Y */
	{ 0x1e, 0x02, 0x04, 0x08, 0x10, 0x1e, 0x00 }, /* Z */
	{ 0x0e, 0x08, 0x08, 0x08, 0x08, 0x0e, 0x00 }, /* [ */
	{ 0x00, 0x10, 0x08, 0x04, 0x02, 0x00, 0x00 }, /* \ */
	{ 0x0e, 0x02, 0x02, 0x02, 0x02, 0x0e, 0x00 }, /* ] */
	{ 0x04, 0x0a, 0x00, 0x00, 0x00, 0x00, 0x00 }, /* ^ */
	{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x1e, 0x00 }, /* _ */
	{ 0x08, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00 }, /* ` */
	{ 0x00, 0x00, 0x0e, 0x12, 0x16, 0x0a, 0x00 }, /* a */
	{ 0x10, 0x10, 0x1c, 0x12, 0x12, 0x1c, 0x00 }, /* b */
	{ 0x00, 0x00, 0x0c, 0x10, 0x10, 0x0c, 0x00 }, /* c */
	{ 0x02, 0x02, 0x0e, 0x12, 0x12, 0x0e, 0x00 }, /* d */
	{ 0x00, 0x00, 0x0c, 0x16, 0x18, 0x0c, 0x00 }, /* e */
	{ 0x04, 0x0a, 0x08, 0x1c, 0x08, 0x08, 0x00 }, /* f */
	{ 0x00, 0x00, 0x0e, 0x12, 0x0c, 0x10, 0x0e }, /* g */
	{ 0x10, 0x10, 0x1c, 0x12, 0x12, 0x12, 0x00 }, /* h */
	{ 0x04, 0x00, 0x0c, 0x04, 0x04, 0x0e, 0x00 }, /* i */
	{ 0x02, 0x00, 0x02, 0x02, 0x02, 0x0a, 0x04 }, /* j */
	{ 0x10, 0x10, 0x14, 0x18, 0x14, 0x12, 0x00 }, /* k */
	{ 0x0c, 0x04, 0x04, 0x04, 0x04, 0x0e, 0x00 }, /* l */
	{ 0x00, 0x00, 0x14, 0x1e, 0x12, 0x12, 0x00 }, /* m */
	{ 0x00, 0x00, 0x1c, 0x12, 0x12, 0x12, 0x00 }, /* n */
	{ 0x00, 0x00, 0x0c, 0x12, 0x12, 0x0c, 0x00 }, /* o */
	{ 0x00, 0x00, 0x1c, 0x12, 0x12, 0x1c, 0x10 }, /* p */
	{ 0x00, 0x00, 0x0e, 0x12, 0x12, 0x0e, 0x02 }, /* q */
	{ 0x00, 0x00, 0x1c, 0x12, 0x10, 0x10, 0x00 }, /* r */
	{ 0x00, 0x00, 0x0e, 0x18, 0x06, 0x1c, 0x00 }, /* s */
	{ 0x08, 0x08, 0x1c, 0x08, 0x08, 0x06, 0x00 }, /* t */
	{ 0x00, 0x00, 0x12, 0x12, 0x12, 0x0e, 0x00 }, /* u */
	{ 0x00, 0x00, 0x0a, 0x0a, 0x0a, 0x04, 0x00 }, /* v */
	{ 0x00, 0x00, 0x12, 0x12, 0x1e, 0x1e, 0x00 }, /* w */
	{ 0x00, 0x00, 0x12, 0x0c, 0x0c, 0x12, 0x00 }, /* x */
	{ 0x00, 0x00, 0x12, 0x12, 0x0a, 0x04, 0x08 }, /* y */
	{ 0x00, 0x00, 0x1e, 0x04, 0x08, 0x1e, 0x00 }, /* z */
	{ 0x02, 0x04, 0x0c, 0x04, 0x04, 0x02, 0x00 }, /* { */
	{ 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x00 }, /* | */
	{ 0x08, 0x04, 0x06, 0x04, 0x04, 0x08, 0x00 }, /* } */
	{ 0x0a, 0x14, 0x00, 0x00, 0x00, 0x00, 0x00 }, /* ~ */
};

static int next_codepoint(const unsigned char **cursor) {
	const unsigned char *p = *cursor;
	unsigned char c = p[0];
	int cp = '?';
	size_t n = 1;
	if (c < 0x80) {
		cp = c;
	} else if ((c & 0xe0) == 0xc0 && (p[1] & 0xc0) == 0x80) {
		cp = ((c & 0x1f) << 6) | (p[1] & 0x3f);
		n = 2;
	} else if ((c & 0xf0) == 0xe0 && (p[1] & 0xc0) == 0x80
			&& (p[2] & 0xc0) == 0x80) {
		cp = ((c & 0x0f) << 12) | ((p[1] & 0x3f) << 6)
			| (p[2] & 0x3f);
		n = 3;
	} else if ((c & 0xf8) == 0xf0 && (p[1] & 0xc0) == 0x80
			&& (p[2] & 0xc0) == 0x80 && (p[3] & 0xc0) == 0x80) {
		cp = ((c & 0x07) << 18) | ((p[1] & 0x3f) << 12)
			| ((p[2] & 0x3f) << 6) | (p[3] & 0x3f);
		n = 4;
	}
	*cursor = p + n;
	return cp;
}

bool jw_titlebar_colour(bool focused, uint8_t bg[3], uint8_t ink[3],
		uint8_t line[3]) {
	if (bg == NULL || ink == NULL || line == NULL) {
		return false;
	}
	if (focused) {
		bg[0] = 0x3b; bg[1] = 0x7d; bg[2] = 0xdd;
		ink[0] = 0xff; ink[1] = 0xff; ink[2] = 0xff;
		line[0] = 0x2b; line[1] = 0x5c; line[2] = 0xa8;
	} else {
		bg[0] = 0x3a; bg[1] = 0x3f; bg[2] = 0x47;
		ink[0] = 0xed; ink[1] = 0xed; ink[2] = 0xed;
		line[0] = 0x2a; line[1] = 0x2e; line[2] = 0x35;
	}
	return true;
}

const uint8_t *jw_titlebar_glyph(int ch) {
	if (ch < JW_TITLEBAR_FIRST_CHAR || ch > JW_TITLEBAR_LAST_CHAR) {
		ch = '?';
	}
	return GLYPHS[ch - JW_TITLEBAR_FIRST_CHAR];
}

#define JW_TITLEBAR_CONTROLS_W \
	(JW_TITLEBAR_BUTTON_W * JW_TITLEBAR_BUTTON_COUNT)

bool jw_titlebar_button_rect(int bar_width, jw_titlebar_button button,
		jw_titlebar_rect *out) {
	if (out == NULL) {
		return false;
	}
	out->x = 0;
	out->y = 0;
	out->width = 0;
	out->height = 0;
	if (bar_width < JW_TITLEBAR_CONTROLS_W) {
		return false;
	}
	int slot;
	switch (button) {
	case JW_TITLEBAR_BUTTON_CLOSE:
		slot = 0;
		break;
	case JW_TITLEBAR_BUTTON_FULLSCREEN:
		slot = 1;
		break;
	case JW_TITLEBAR_BUTTON_MINIMIZE:
		slot = 2;
		break;
	default:
		return false;
	}
	out->x = bar_width - (slot + 1) * JW_TITLEBAR_BUTTON_W;
	out->y = 0;
	out->width = JW_TITLEBAR_BUTTON_W;
	out->height = JW_TITLEBAR_HEIGHT;
	return true;
}

jw_titlebar_button jw_titlebar_button_at(int bar_width, int x, int y) {
	if (y < 0 || y >= JW_TITLEBAR_HEIGHT) {
		return JW_TITLEBAR_BUTTON_NONE;
	}
	const jw_titlebar_button buttons[] = {
		JW_TITLEBAR_BUTTON_MINIMIZE,
		JW_TITLEBAR_BUTTON_FULLSCREEN,
		JW_TITLEBAR_BUTTON_CLOSE,
	};
	for (size_t i = 0; i < sizeof(buttons) / sizeof(buttons[0]); i++) {
		jw_titlebar_rect rect;
		if (!jw_titlebar_button_rect(bar_width, buttons[i], &rect)) {
			continue;
		}
		if (x >= rect.x && x < rect.x + rect.width) {
			return buttons[i];
		}
	}
	return JW_TITLEBAR_BUTTON_NONE;
}

int jw_titlebar_text_width(const char *text) {
	if (text == NULL || *text == '\0') {
		return 0;
	}
	int count = 0;
	const unsigned char *p = (const unsigned char *)text;
	while (*p != '\0') {
		next_codepoint(&p);
		count++;
	}
	return count * (JW_TITLEBAR_GLYPH_W + JW_TITLEBAR_GLYPH_GAP)
		- JW_TITLEBAR_GLYPH_GAP;
}

static void copy_trimmed(char *dst, size_t dstlen, const char *src) {
	if (dst == NULL || dstlen == 0) {
		return;
	}
	if (src == NULL) {
		dst[0] = '\0';
		return;
	}
	while (*src == ' ' || *src == '\t' || *src == '\n' || *src == '\r') {
		src++;
	}
	size_t len = strlen(src);
	while (len > 0 && (src[len - 1] == ' ' || src[len - 1] == '\t'
			|| src[len - 1] == '\n' || src[len - 1] == '\r')) {
		len--;
	}
	if (len >= dstlen) {
		len = dstlen - 1;
	}
	memcpy(dst, src, len);
	dst[len] = '\0';
}

static bool title_matches_app(const char *app, const char *title) {
	if (app == NULL || title == NULL) {
		return false;
	}
	size_t n = strlen(app);
	if (n == 0 || strlen(title) != n) {
		return false;
	}
	for (size_t i = 0; i < n; i++) {
		unsigned char a = (unsigned char)app[i];
		unsigned char b = (unsigned char)title[i];
		if (a >= 'A' && a <= 'Z') a = (unsigned char)(a + 32);
		if (b >= 'A' && b <= 'Z') b = (unsigned char)(b + 32);
		if (a != b) {
			return false;
		}
	}
	return true;
}

static void copy_prefix(const char *src, char *dst, size_t maxbytes) {
	size_t used = 0;
	const unsigned char *p = (const unsigned char *)src;
	while (*p != '\0') {
		const unsigned char *next = p;
		next_codepoint(&next);
		size_t bytes = (size_t)(next - p);
		if (used + bytes > maxbytes) {
			break;
		}
		memcpy(dst + used, p, bytes);
		used += bytes;
		p = next;
	}
	dst[used] = '\0';
}

bool jw_titlebar_label(const char *app_id, const char *title, int bar_width,
		bool controls, char *out, size_t outlen) {
	if (out == NULL || outlen == 0) {
		return false;
	}
	out[0] = '\0';
	char app__[JW_TITLEBAR_LABEL_MAX];
	char title__[JW_TITLEBAR_LABEL_MAX];
	copy_trimmed(app__, sizeof(app__), app_id);
	copy_trimmed(title__, sizeof(title__), title);
	const char *label;
	char combined[JW_TITLEBAR_LABEL_MAX * 2 + 8];
	if (title__[0] == '\0') {
		label = app__;
	} else if (app__[0] == '\0' || title_matches_app(app__, title__)) {
		label = title__;
	} else {
		snprintf(combined, sizeof(combined), "%s - %s", app__, title__);
		label = combined;
	}
	int available = bar_width - 2 * JW_TITLEBAR_PAD
		- (controls ? JW_TITLEBAR_CONTROLS_W : 0);
	if (available < 0) {
		available = 0;
	}
	size_t maxlen = outlen - 1;
	if (jw_titlebar_text_width(label) <= available) {
		if (strlen(label) > maxlen) {
			copy_prefix(label, out, maxlen);
		} else {
			snprintf(out, outlen, "%s", label);
		}
		return true;
	}
	const char *dots = "..";
	int dot_w = jw_titlebar_text_width(dots);
	if (available <= dot_w) {
		out[0] = '\0';
		return false;
	}
	char clipped[JW_TITLEBAR_LABEL_MAX * 2];
	size_t n = 0;
	const unsigned char *p = (const unsigned char *)label;
	while (*p != '\0' && n + 1 < sizeof(clipped)) {
		const unsigned char *next = p;
		next_codepoint(&next);
		size_t bytes = (size_t)(next - p);
		if (n + bytes + 1 >= sizeof(clipped)) {
			break;
		}
		memcpy(clipped + n, p, bytes);
		n += bytes;
		clipped[n] = '\0';
		if (jw_titlebar_text_width(clipped) + dot_w > available) {
			n -= bytes;
			clipped[n] = '\0';
			break;
		}
		p = next;
	}
	snprintf(out, outlen, "%s%s", clipped, dots);
	return true;
}

jw_titlebar_layout jw_titlebar_geometry(int content_width,
		int content_height, int border) {
	if (content_width < 1) {
		content_width = 1;
	}
	if (content_height < 1) {
		content_height = 1;
	}
	if (border < 0) {
		border = 0;
	}
	jw_titlebar_layout layout;
	layout.bar_x = 0;
	layout.bar_y = -(JW_TITLEBAR_HEIGHT + border);
	layout.bar_width = content_width;
	layout.bar_height = JW_TITLEBAR_HEIGHT;
	layout.content_offset_y = JW_TITLEBAR_HEIGHT + border;
	layout.total_height = content_height + layout.content_offset_y;
	return layout;
}

void jw_titlebar_absolute(int content_x, int content_y, int content_width,
		int content_height, int border, jw_titlebar_rect *out) {
	if (out == NULL) {
		return;
	}
	jw_titlebar_layout layout = jw_titlebar_geometry(content_width,
		content_height, border);
	out->x = content_x + layout.bar_x;
	out->y = content_y + layout.bar_y;
	out->width = layout.bar_width;
	out->height = layout.bar_height;
}

static void put_pixel(uint8_t *pixels, int stride, int width, int height,
		int x, int y, const uint8_t rgb[3], uint8_t alpha) {
	if (x < 0 || y < 0 || x >= width || y >= height) {
		return;
	}
	uint8_t *p = pixels + (size_t)y * (size_t)stride + (size_t)x * 4;
	p[0] = rgb[2];
	p[1] = rgb[1];
	p[2] = rgb[0];
	p[3] = alpha;
}

static void draw_button_glyph(uint8_t *pixels, int stride, int width,
		int height, jw_titlebar_rect rect, jw_titlebar_button button,
		const uint8_t ink[3]) {
	int cx = rect.x + rect.width / 2;
	int cy = rect.y + rect.height / 2;
	switch (button) {
	case JW_TITLEBAR_BUTTON_MINIMIZE:
		for (int dx = -3; dx <= 3; dx++) {
			put_pixel(pixels, stride, width, height,
				cx + dx, cy + 2, ink, 255);
		}
		break;
	case JW_TITLEBAR_BUTTON_FULLSCREEN:
		for (int d = -3; d <= 3; d++) {
			put_pixel(pixels, stride, width, height,
				cx + d, cy - 3, ink, 255);
			put_pixel(pixels, stride, width, height,
				cx + d, cy + 3, ink, 255);
			put_pixel(pixels, stride, width, height,
				cx - 3, cy + d, ink, 255);
			put_pixel(pixels, stride, width, height,
				cx + 3, cy + d, ink, 255);
		}
		break;
	case JW_TITLEBAR_BUTTON_CLOSE:
		for (int d = -3; d <= 3; d++) {
			put_pixel(pixels, stride, width, height,
				cx + d, cy + d, ink, 255);
			put_pixel(pixels, stride, width, height,
				cx + d, cy - d, ink, 255);
		}
		break;
	default:
		break;
	}
}

bool jw_titlebar_render(uint8_t *pixels, int width, int height, int stride,
		const char *app_id, const char *title, bool focused, bool controls) {
	if (pixels == NULL || width < 1 || height < 1
			|| stride < width * 4) {
		return false;
	}
	bool draw_controls = controls && width >= JW_TITLEBAR_CONTROLS_W
		&& height >= JW_TITLEBAR_HEIGHT;
	uint8_t bg[3], ink[3], line[3];
	jw_titlebar_colour(focused, bg, ink, line);
	for (int y = 0; y < height; y++) {
		uint8_t *row = pixels + (size_t)y * (size_t)stride;
		for (int x = 0; x < width; x++) {
			row[x * 4 + 0] = bg[2];
			row[x * 4 + 1] = bg[1];
			row[x * 4 + 2] = bg[0];
			row[x * 4 + 3] = 255;
		}
	}
	if (height >= 1) {
		uint8_t *row = pixels + (size_t)(height - 1) * (size_t)stride;
		for (int x = 0; x < width; x++) {
			row[x * 4 + 0] = line[2];
			row[x * 4 + 1] = line[1];
			row[x * 4 + 2] = line[0];
			row[x * 4 + 3] = 255;
		}
	}
	if (draw_controls) {
		const jw_titlebar_button buttons[] = {
			JW_TITLEBAR_BUTTON_MINIMIZE,
			JW_TITLEBAR_BUTTON_FULLSCREEN,
			JW_TITLEBAR_BUTTON_CLOSE,
		};
		for (size_t i = 0; i < sizeof(buttons) / sizeof(buttons[0]); i++) {
			jw_titlebar_rect rect;
			if (jw_titlebar_button_rect(width, buttons[i], &rect)) {
				draw_button_glyph(pixels, stride, width, height,
					rect, buttons[i], ink);
			}
		}
	}
	char label[JW_TITLEBAR_LABEL_MAX];
	if (!jw_titlebar_label(app_id, title, width, draw_controls, label,
			sizeof(label)) || label[0] == '\0') {
		return true;
	}
	int text_w = jw_titlebar_text_width(label);
	int label_width = width - (draw_controls ? JW_TITLEBAR_CONTROLS_W : 0);
	int origin_x = (label_width > text_w
		? (label_width - text_w) / 2 : JW_TITLEBAR_PAD);
	if (origin_x < 0) {
		origin_x = 0;
	}
	int origin_y = (height - JW_TITLEBAR_GLYPH_H) / 2;
	if (origin_y < 0) {
		origin_y = 0;
	}
	int x = origin_x;
	const unsigned char *p = (const unsigned char *)label;
	while (*p != '\0') {
		int cp = next_codepoint(&p);
		const uint8_t *rows = jw_titlebar_glyph(cp);
		for (int gy = 0; gy < JW_TITLEBAR_GLYPH_H; gy++) {
			uint8_t bits = rows[gy];
			for (int gx = 0; gx < JW_TITLEBAR_GLYPH_W; gx++) {
				if (bits & (1u << (JW_TITLEBAR_GLYPH_W - 1 - gx))) {
					put_pixel(pixels, stride, width, height,
						x + gx, origin_y + gy, ink, 255);
				}
			}
		}
		x += JW_TITLEBAR_GLYPH_W + JW_TITLEBAR_GLYPH_GAP;
	}
	return true;
}
