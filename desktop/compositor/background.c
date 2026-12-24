#define _POSIX_C_SOURCE 200809L

#include "background.h"

#include <ctype.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int hex_value(char ch) {
	if (ch >= '0' && ch <= '9') {
		return ch - '0';
	}
	if (ch >= 'a' && ch <= 'f') {
		return ch - 'a' + 10;
	}
	if (ch >= 'A' && ch <= 'F') {
		return ch - 'A' + 10;
	}
	return -1;
}

bool jw_parse_colour(const char *text, uint8_t rgb[3]) {
	if (text == NULL) {
		return false;
	}
	if (*text == '#') {
		text++;
	}
	if (strlen(text) != 6) {
		return false;
	}
	for (int i = 0; i < 3; i++) {
		int hi = hex_value(text[i * 2]);
		int lo = hex_value(text[i * 2 + 1]);
		if (hi < 0 || lo < 0) {
			return false;
		}
		rgb[i] = (uint8_t)((hi << 4) | lo);
	}
	return true;
}

static bool ppm_token(FILE *fh, char *buf, size_t len, int *delim) {
	int c;
	for (;;) {
		c = fgetc(fh);
		if (c == EOF) {
			return false;
		}
		if (c == '#') {
			while ((c = fgetc(fh)) != EOF && c != '\n' && c != '\r') {
			}
			continue;
		}
		if (isspace(c)) {
			continue;
		}
		break;
	}
	size_t used = 0;
	while (c != EOF && !isspace(c) && c != '#') {
		if (used + 1 < len) {
			buf[used++] = (char)c;
		}
		c = fgetc(fh);
	}
	buf[used] = '\0';
	if (c == '#') {
		ungetc(c, fh);
	}
	if (delim != NULL) {
		*delim = c;
	}
	return used > 0;
}

static bool parse_positive(const char *text, int max, int *out) {
	if (text == NULL || *text == '\0') {
		return false;
	}
	char *end = NULL;
	errno = 0;
	long value = strtol(text, &end, 10);
	if (errno != 0 || end == text || *end != '\0' || value < 1
			|| value > max) {
		return false;
	}
	*out = (int)value;
	return true;
}

static bool parse_sample(const char *text, unsigned char *out) {
	if (text == NULL || *text == '\0' || out == NULL) {
		return false;
	}
	char *end = NULL;
	errno = 0;
	long value = strtol(text, &end, 10);
	if (errno != 0 || end == text || *end != '\0' || value < 0
			|| value > 255) {
		return false;
	}
	*out = (unsigned char)value;
	return true;
}

static bool read_ascii_row(FILE *fh, unsigned char *row, int w) {
	for (int x = 0; x < w; x++) {
		for (int c = 0; c < 3; c++) {
			char tok[16];
			if (!ppm_token(fh, tok, sizeof(tok), NULL)
					|| !parse_sample(tok, &row[x * 3 + c])) {
				return false;
			}
		}
	}
	return true;
}

static void store_row(unsigned char *out, int y, int w,
		const unsigned char *row) {
	unsigned char *dst = out + (size_t)y * (size_t)w * 4;
	for (int x = 0; x < w; x++) {
		const unsigned char *src = row + x * 3;
		unsigned char *p = dst + x * 4;
		/* ARGB8888 little-endian bytes are B, G, R, A. */
		p[0] = src[2];
		p[1] = src[1];
		p[2] = src[0];
		p[3] = 0xff;
	}
}

bool jw_load_ppm(const char *path, int *width, int *height,
		unsigned char **pixels, char *err, size_t errlen) {
	if (path == NULL || width == NULL || height == NULL
			|| pixels == NULL) {
		return false;
	}
	*pixels = NULL;
	FILE *fh = fopen(path, "rb");
	if (fh == NULL) {
		snprintf(err, errlen, "cannot open %s: %s", path, strerror(errno));
		return false;
	}
	char magic[8], wtext[32], htext[32], mtext[32];
	int delim = 0;
	if (!ppm_token(fh, magic, sizeof(magic), &delim)
			|| (strcmp(magic, "P6") != 0
				&& strcmp(magic, "P3") != 0)) {
		snprintf(err, errlen, "%s is not a PPM P3 or P6 image", path);
		fclose(fh);
		return false;
	}
	bool ascii = strcmp(magic, "P3") == 0;
	if (!ppm_token(fh, wtext, sizeof(wtext), &delim)
			|| !ppm_token(fh, htext, sizeof(htext), &delim)
			|| !ppm_token(fh, mtext, sizeof(mtext), &delim)) {
		snprintf(err, errlen, "%s has an incomplete PPM header", path);
		fclose(fh);
		return false;
	}
	int w = 0, h = 0, maxval = 0;
	if (!parse_positive(wtext, 16384, &w)
			|| !parse_positive(htext, 16384, &h)
			|| !parse_positive(mtext, 65535, &maxval)
			|| maxval != 255) {
		snprintf(err, errlen, "%s has an unsupported PPM header", path);
		fclose(fh);
		return false;
	}
	if ((long long)w * (long long)h > 64LL * 1024 * 1024) {
		snprintf(err, errlen, "%s is too large for a background", path);
		fclose(fh);
		return false;
	}
	if (delim == '\r') {
		int next = fgetc(fh);
		if (next != '\n' && next != EOF) {
			ungetc(next, fh);
		}
	}
	unsigned char *row = malloc((size_t)w * 3);
	unsigned char *out = malloc((size_t)w * (size_t)h * 4);
	if (row == NULL || out == NULL) {
		snprintf(err, errlen, "out of memory for the background image");
		free(row);
		free(out);
		fclose(fh);
		return false;
	}
	bool ok = true;
	for (int y = 0; ok && y < h; y++) {
		if (ascii) {
			ok = read_ascii_row(fh, row, w);
		} else if (fread(row, 1, (size_t)w * 3, fh)
				!= (size_t)w * 3) {
			ok = false;
		}
		if (!ok) {
			break;
		}
		store_row(out, y, w, row);
	}
	free(row);
	fclose(fh);
	if (!ok) {
		snprintf(err, errlen, "%s is truncated", path);
		free(out);
		return false;
	}
	*width = w;
	*height = h;
	*pixels = out;
	return true;
}

bool jw_cover_source(int image_width, int image_height, int box_width,
		int box_height, double out[4]) {
	if (image_width < 1 || image_height < 1 || box_width < 1
			|| box_height < 1 || out == NULL) {
		return false;
	}
	double iw = (double)image_width;
	double ih = (double)image_height;
	double box_ar = (double)box_width / (double)box_height;
	double img_ar = iw / ih;
	double x = 0.0, y = 0.0, width = iw, height = ih;
	if (img_ar > box_ar) {
		width = ih * box_ar;
		x = (iw - width) / 2.0;
	} else if (img_ar < box_ar) {
		height = iw / box_ar;
		y = (ih - height) / 2.0;
	}
	out[0] = x;
	out[1] = y;
	out[2] = width;
	out[3] = height;
	return true;
}
