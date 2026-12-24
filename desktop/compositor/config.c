#define _POSIX_C_SOURCE 200809L

#include "config.h"

#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define JW_CONFIG_MAX_FILES 64

bool jw_parse_output_mode_line(const char *line, char *name, size_t name_len,
		int *width, int *height) {
	if (line == NULL || name == NULL || name_len == 0) {
		return false;
	}
	char token[64];
	int w = 0, h = 0;
	if (sscanf(line, "output %63s mode %dx%d", token, &w, &h) != 3) {
		return false;
	}
	if (w < 1 || h < 1) {
		return false;
	}
	snprintf(name, name_len, "%s", token);
	*width = w;
	*height = h;
	return true;
}

static bool rest_is_blank(const char *text) {
	for (; *text != '\0'; text++) {
		if (*text != ' ' && *text != '\t' && *text != '\r'
				&& *text != '\n') {
			return false;
		}
	}
	return true;
}

bool jw_parse_output_line(const char *line, char *name, size_t name_len,
		struct jw_output_config *out) {
	if (line == NULL || name == NULL || name_len == 0 || out == NULL) {
		return false;
	}
	char token[64];
	char option[32];
	int consumed = 0;
	if (sscanf(line, "output %63s %31s%n", token, option, &consumed) != 2) {
		return false;
	}
	const char *rest = line + consumed;
	if (strcmp(option, "mode") == 0) {
		int w = 0, h = 0, used = 0;
		if (sscanf(rest, " %dx%d%n", &w, &h, &used) != 2
				|| w < 1 || h < 1 || !rest_is_blank(rest + used)) {
			return false;
		}
		snprintf(name, name_len, "%s", token);
		out->has_mode = true;
		out->width = w;
		out->height = h;
		return true;
	}
	if (strcmp(option, "position") == 0) {
		int x = 0, y = 0, used = 0;
		if (sscanf(rest, " %d %d%n", &x, &y, &used) != 2
				|| !rest_is_blank(rest + used)) {
			return false;
		}
		snprintf(name, name_len, "%s", token);
		out->has_position = true;
		out->x = x;
		out->y = y;
		return true;
	}
	if (strcmp(option, "enable") == 0 || strcmp(option, "disable") == 0) {
		if (!rest_is_blank(rest)) {
			return false;
		}
		snprintf(name, name_len, "%s", token);
		out->has_enabled = true;
		out->enabled = strcmp(option, "enable") == 0;
		return true;
	}
	if (strcmp(option, "scale") == 0) {
		double scale = 0.0;
		int used = 0;
		if (sscanf(rest, " %lf%n", &scale, &used) != 1
				|| !(scale >= 0.5 && scale <= 4.0)
				|| !rest_is_blank(rest + used)) {
			return false;
		}
		snprintf(name, name_len, "%s", token);
		out->has_scale = true;
		out->scale = scale;
		return true;
	}
	if (strcmp(option, "transform") == 0) {
		char value[32];
		int used = 0;
		jw_output_transform transform = JW_TRANSFORM_UNSET;
		if (sscanf(rest, " %31s%n", value, &used) != 1
				|| !rest_is_blank(rest + used)
				|| !jw_output_transform_from_string(value, &transform)) {
			return false;
		}
		snprintf(name, name_len, "%s", token);
		out->has_transform = true;
		out->transform = transform;
		return true;
	}
	return false;
}

bool jw_output_transform_from_string(const char *text,
		jw_output_transform *out) {
	if (text == NULL || out == NULL) {
		return false;
	}
	if (strcmp(text, "normal") == 0) {
		*out = JW_TRANSFORM_NORMAL;
	} else if (strcmp(text, "90") == 0) {
		*out = JW_TRANSFORM_90;
	} else if (strcmp(text, "180") == 0) {
		*out = JW_TRANSFORM_180;
	} else if (strcmp(text, "270") == 0) {
		*out = JW_TRANSFORM_270;
	} else if (strcmp(text, "flipped") == 0) {
		*out = JW_TRANSFORM_FLIPPED;
	} else if (strcmp(text, "flipped-90") == 0) {
		*out = JW_TRANSFORM_FLIPPED_90;
	} else if (strcmp(text, "flipped-180") == 0) {
		*out = JW_TRANSFORM_FLIPPED_180;
	} else if (strcmp(text, "flipped-270") == 0) {
		*out = JW_TRANSFORM_FLIPPED_270;
	} else {
		return false;
	}
	return true;
}

const char *jw_output_transform_name(jw_output_transform transform) {
	switch (transform) {
	case JW_TRANSFORM_90:
		return "90";
	case JW_TRANSFORM_180:
		return "180";
	case JW_TRANSFORM_270:
		return "270";
	case JW_TRANSFORM_FLIPPED:
		return "flipped";
	case JW_TRANSFORM_FLIPPED_90:
		return "flipped-90";
	case JW_TRANSFORM_FLIPPED_180:
		return "flipped-180";
	case JW_TRANSFORM_FLIPPED_270:
		return "flipped-270";
	case JW_TRANSFORM_NORMAL:
	default:
		return "normal";
	}
}

void jw_config_dir(char *buf, size_t len) {
	if (buf == NULL || len == 0) {
		return;
	}
	const char *explicit = getenv("JAWNOS_COMPOSITOR_CONFIG_DIR");
	if (explicit != NULL && *explicit != '\0') {
		snprintf(buf, len, "%s", explicit);
		return;
	}
	const char *xdg = getenv("XDG_CONFIG_HOME");
	if (xdg != NULL && *xdg != '\0') {
		snprintf(buf, len, "%s/jawnos-compositor", xdg);
		return;
	}
	const char *home = getenv("HOME");
	if (home != NULL && *home != '\0') {
		snprintf(buf, len, "%s/.config/jawnos-compositor", home);
		return;
	}
	snprintf(buf, len, ".config/jawnos-compositor");
}

static bool read_config_file(const char *path, const char *output_name,
		struct jw_output_config *out) {
	FILE *fh = fopen(path, "r");
	if (fh == NULL) {
		return false;
	}
	char line[512];
	char name[64];
	bool found = false;
	while (fgets(line, sizeof(line), fh) != NULL) {
		struct jw_output_config cfg = *out;
		if (jw_parse_output_line(line, name, sizeof(name), &cfg)
				&& (strcmp(name, output_name) == 0
					|| strcmp(name, "*") == 0)) {
			*out = cfg;
			found = true;
		}
	}
	fclose(fh);
	return found;
}

static int compare_names(const void *a, const void *b) {
	const char *left = *(const char *const *)a;
	const char *right = *(const char *const *)b;
	return strcmp(left, right);
}

bool jw_config_for_output(const char *output_name,
		struct jw_output_config *out) {
	if (output_name == NULL || out == NULL) {
		return false;
	}
	memset(out, 0, sizeof(*out));
	char dir[512];
	jw_config_dir(dir, sizeof(dir));
	char path[768];
	snprintf(path, sizeof(path), "%s/config", dir);
	bool found = read_config_file(path, output_name, out);
	snprintf(path, sizeof(path), "%s/config.d", dir);
	DIR *dp = opendir(path);
	if (dp == NULL) {
		return found;
	}
	char *names[JW_CONFIG_MAX_FILES];
	size_t count = 0;
	struct dirent *entry;
	while ((entry = readdir(dp)) != NULL) {
		size_t nlen = strlen(entry->d_name);
		if (nlen < 5 || strcmp(entry->d_name + nlen - 5, ".conf") != 0) {
			continue;
		}
		if (count >= JW_CONFIG_MAX_FILES) {
			continue;
		}
		names[count] = strdup(entry->d_name);
		if (names[count] != NULL) {
			count++;
		}
	}
	closedir(dp);
	qsort(names, count, sizeof(names[0]), compare_names);
	for (size_t i = 0; i < count; i++) {
		char file_path[1024];
		snprintf(file_path, sizeof(file_path), "%s/%s", path, names[i]);
		if (read_config_file(file_path, output_name, out)) {
			found = true;
		}
		free(names[i]);
	}
	return found;
}

bool jw_config_mode_for_output(const char *output_name, int *width,
		int *height) {
	if (output_name == NULL || width == NULL || height == NULL) {
		return false;
	}
	struct jw_output_config cfg;
	if (!jw_config_for_output(output_name, &cfg) || !cfg.has_mode) {
		return false;
	}
	*width = cfg.width;
	*height = cfg.height;
	return true;
}
