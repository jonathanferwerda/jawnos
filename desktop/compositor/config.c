#define _POSIX_C_SOURCE 200809L

#include "config.h"

#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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
		int *width, int *height) {
	FILE *fh = fopen(path, "r");
	if (fh == NULL) {
		return false;
	}
	char line[512];
	char name[64];
	int w = 0, h = 0;
	bool found = false;
	while (fgets(line, sizeof(line), fh) != NULL) {
		if (jw_parse_output_mode_line(line, name, sizeof(name), &w, &h)
				&& strcmp(name, output_name) == 0) {
			*width = w;
			*height = h;
			found = true;
		}
	}
	fclose(fh);
	return found;
}

bool jw_config_mode_for_output(const char *output_name, int *width,
		int *height) {
	if (output_name == NULL || width == NULL || height == NULL) {
		return false;
	}
	char dir[512];
	jw_config_dir(dir, sizeof(dir));
	char path[768];
	snprintf(path, sizeof(path), "%s/config", dir);
	if (read_config_file(path, output_name, width, height)) {
		return true;
	}
	snprintf(path, sizeof(path), "%s/config.d", dir);
	DIR *dp = opendir(path);
	if (dp == NULL) {
		return false;
	}
	bool found = false;
	struct dirent *entry;
	while ((entry = readdir(dp)) != NULL) {
		size_t nlen = strlen(entry->d_name);
		if (nlen < 5 || strcmp(entry->d_name + nlen - 5, ".conf") != 0) {
			continue;
		}
		char file_path[1024];
		snprintf(file_path, sizeof(file_path), "%s/%s", path,
			entry->d_name);
		if (read_config_file(file_path, output_name, width, height)) {
			found = true;
		}
	}
	closedir(dp);
	return found;
}
