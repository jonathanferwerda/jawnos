/* Pure parser and matcher for the Sway input settings. */
#define _POSIX_C_SOURCE 200809L

#include "input_config.h"

#include <ctype.h>
#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define JW_INPUT_LINE_MAX 512
#define JW_INPUT_FILE_MAX (1024 * 1024)

static void rule_clear(jw_input_rule *rule) {
	if (rule == NULL) {
		return;
	}
	memset(rule, 0, sizeof(*rule));
	rule->accel_profile = JW_ACCEL_UNSET;
}

void jw_input_config_init(jw_input_config *cfg) {
	if (cfg != NULL) {
		memset(cfg, 0, sizeof(*cfg));
	}
}

static char *skip_ws(char *s) {
	while (*s == ' ' || *s == '\t' || *s == '\r' || *s == '\n') {
		s++;
	}
	return s;
}

static void rtrim(char *s) {
	size_t n = strlen(s);
	while (n > 0 && (s[n - 1] == ' ' || s[n - 1] == '\t'
			|| s[n - 1] == '\r' || s[n - 1] == '\n')) {
		s[--n] = '\0';
	}
}

static void strip_comment(char *line) {
	bool quoted = false;
	for (char *p = line; *p != '\0'; p++) {
		if (*p == '"') {
			quoted = !quoted;
		} else if (*p == '#' && !quoted) {
			*p = '\0';
			return;
		}
	}
}

static void copy_value(char *dst, size_t dstlen, const char *src) {
	if (dstlen == 0) {
		return;
	}
	while (*src == ' ' || *src == '\t') {
		src++;
	}
	size_t len = strlen(src);
	while (len > 0 && (src[len - 1] == ' ' || src[len - 1] == '\t'
			|| src[len - 1] == '\r' || src[len - 1] == '\n')) {
		len--;
	}
	if (len >= 2 && src[0] == '"' && src[len - 1] == '"') {
		src++;
		len -= 2;
	}
	if (len >= dstlen) {
		len = dstlen - 1;
	}
	memcpy(dst, src, len);
	dst[len] = '\0';
}

static bool parse_bool(const char *value, bool *out) {
	if (value == NULL || out == NULL) {
		return false;
	}
	if (strcmp(value, "enabled") == 0 || strcmp(value, "on") == 0
			|| strcmp(value, "true") == 0 || strcmp(value, "yes") == 0
			|| strcmp(value, "1") == 0) {
		*out = true;
		return true;
	}
	if (strcmp(value, "disabled") == 0 || strcmp(value, "off") == 0
			|| strcmp(value, "false") == 0 || strcmp(value, "no") == 0
			|| strcmp(value, "0") == 0) {
		*out = false;
		return true;
	}
	return false;
}

static bool name_equals(const char *a, const char *b) {
	while (*a != '\0' && *b != '\0') {
		unsigned char ca = (unsigned char)*a++;
		unsigned char cb = (unsigned char)*b++;
		if (ca >= 'A' && ca <= 'Z') {
			ca = (unsigned char)(ca + 32);
		}
		if (cb >= 'A' && cb <= 'Z') {
			cb = (unsigned char)(cb + 32);
		}
		if (ca != cb) {
			return false;
		}
	}
	return *a == '\0' && *b == '\0';
}

bool jw_input_button_parse(const char *text, uint32_t *code) {
	if (text == NULL || code == NULL) {
		return false;
	}
	static const struct {
		const char *name;
		uint32_t code;
	} buttons[] = {
		{"BTN_LEFT", 0x110},
		{"BTN_RIGHT", 0x111},
		{"BTN_MIDDLE", 0x112},
		{"BTN_SIDE", 0x113},
		{"BTN_EXTRA", 0x114},
		{"BTN_FORWARD", 0x115},
		{"BTN_BACK", 0x116},
		{"BTN_TASK", 0x117},
	};
	char value[64];
	copy_value(value, sizeof(value), text);
	if (value[0] == '\0') {
		return false;
	}
	if (name_equals(value, "disabled") || name_equals(value, "none")) {
		*code = 0;
		return true;
	}
	for (size_t i = 0; i < sizeof(buttons) / sizeof(buttons[0]); i++) {
		if (name_equals(value, buttons[i].name)) {
			*code = buttons[i].code;
			return true;
		}
	}
	char *end = NULL;
	long number = strtol(value, &end, 0);
	if (end == value || *end != '\0' || number < 0 || number > 0xffff) {
		return false;
	}
	*code = (uint32_t)number;
	return true;
}

static bool apply_setting(jw_input_rule *rule, const char *line) {
	if (rule == NULL || line == NULL) {
		return false;
	}
	const char *p = line;
	while (*p == ' ' || *p == '\t') {
		p++;
	}
	const char *key_end = p;
	while (*key_end != '\0' && !isspace((unsigned char)*key_end)) {
		key_end++;
	}
	size_t keylen = (size_t)(key_end - p);
	if (keylen == 0 || keylen >= 64) {
		return false;
	}
	char key[64];
	memcpy(key, p, keylen);
	key[keylen] = '\0';
	while (*key_end == ' ' || *key_end == '\t') {
		key_end++;
	}
	char value[256];
	copy_value(value, sizeof(value), key_end);
	bool flag = false;
	if (strcmp(key, "tap") == 0 && parse_bool(value, &flag)) {
		rule->tap_set = true;
		rule->tap = flag;
		return true;
	}
	if (strcmp(key, "natural_scroll") == 0 && parse_bool(value, &flag)) {
		rule->natural_scroll_set = true;
		rule->natural_scroll = flag;
		return true;
	}
	if (strcmp(key, "left_handed") == 0 && parse_bool(value, &flag)) {
		rule->left_handed_set = true;
		rule->left_handed = flag;
		return true;
	}
	if (strcmp(key, "dwt") == 0 && parse_bool(value, &flag)) {
		rule->dwt_set = true;
		rule->dwt = flag;
		return true;
	}
	if (strcmp(key, "middle_emulation") == 0 && parse_bool(value, &flag)) {
		rule->middle_emulation_set = true;
		rule->middle_emulation = flag;
		return true;
	}
	if (strcmp(key, "accel_profile") == 0) {
		if (strcmp(value, "flat") == 0) {
			rule->accel_profile_set = true;
			rule->accel_profile = JW_ACCEL_FLAT;
			return true;
		}
		if (strcmp(value, "adaptive") == 0) {
			rule->accel_profile_set = true;
			rule->accel_profile = JW_ACCEL_ADAPTIVE;
			return true;
		}
		return false;
	}
	if (strcmp(key, "click_method") == 0) {
		if (strcmp(value, "none") == 0) {
			rule->click_method_set = true;
			rule->click_method = JW_CLICK_NONE;
			return true;
		}
		if (strcmp(value, "button_areas") == 0) {
			rule->click_method_set = true;
			rule->click_method = JW_CLICK_BUTTON_AREAS;
			return true;
		}
		if (strcmp(value, "clickfinger") == 0) {
			rule->click_method_set = true;
			rule->click_method = JW_CLICK_CLICKFINGER;
			return true;
		}
		return false;
	}
	if (strcmp(key, "scroll_method") == 0) {
		if (strcmp(value, "none") == 0) {
			rule->scroll_method_set = true;
			rule->scroll_method = JW_SCROLL_NONE;
			return true;
		}
		if (strcmp(value, "two_finger") == 0) {
			rule->scroll_method_set = true;
			rule->scroll_method = JW_SCROLL_TWO_FINGER;
			return true;
		}
		if (strcmp(value, "edge") == 0) {
			rule->scroll_method_set = true;
			rule->scroll_method = JW_SCROLL_EDGE;
			return true;
		}
		if (strcmp(value, "on_button_down") == 0) {
			rule->scroll_method_set = true;
			rule->scroll_method = JW_SCROLL_ON_BUTTON_DOWN;
			return true;
		}
		return false;
	}
	if (strcmp(key, "tap_button_map") == 0) {
		if (strcmp(value, "lrm") == 0) {
			rule->tap_button_map_set = true;
			rule->tap_button_map = JW_TAP_MAP_LRM;
			return true;
		}
		if (strcmp(value, "lmr") == 0) {
			rule->tap_button_map_set = true;
			rule->tap_button_map = JW_TAP_MAP_LMR;
			return true;
		}
		return false;
	}
	if (strcmp(key, "drag") == 0 && parse_bool(value, &flag)) {
		rule->drag_set = true;
		rule->drag = flag;
		return true;
	}
	if (strcmp(key, "drag_lock") == 0 && parse_bool(value, &flag)) {
		rule->drag_lock_set = true;
		rule->drag_lock = flag;
		return true;
	}
	if (strcmp(key, "scroll_button") == 0) {
		uint32_t code = 0;
		if (jw_input_button_parse(value, &code)) {
			rule->scroll_button_set = true;
			rule->scroll_button = code;
			return true;
		}
		return false;
	}
	if (strcmp(key, "pointer_accel") == 0) {
		char *end = NULL;
		double speed = strtod(value, &end);
		if (end == value || (end != NULL && *end != '\0')) {
			return false;
		}
		rule->pointer_accel_set = true;
		rule->pointer_accel = speed;
		return true;
	}
	if (strcmp(key, "xkb_layout") == 0) {
		rule->xkb_layout_set = true;
		copy_value(rule->xkb_layout, sizeof(rule->xkb_layout), value);
		return true;
	}
	if (strcmp(key, "xkb_variant") == 0) {
		rule->xkb_variant_set = true;
		copy_value(rule->xkb_variant, sizeof(rule->xkb_variant), value);
		return true;
	}
	if (strcmp(key, "xkb_options") == 0) {
		rule->xkb_options_set = true;
		copy_value(rule->xkb_options, sizeof(rule->xkb_options), value);
		return true;
	}
	return false;
}

static bool parse_selector(char **cursor, char *out, size_t outlen) {
	if (cursor == NULL || *cursor == NULL || out == NULL || outlen == 0) {
		return false;
	}
	out[0] = '\0';
	char *p = skip_ws(*cursor);
	if (*p == '\0') {
		return false;
	}
	if (*p == '"') {
		p++;
		char *start = p;
		while (*p != '\0' && *p != '"') {
			p++;
		}
		size_t len = (size_t)(p - start);
		if (len >= outlen) {
			len = outlen - 1;
		}
		memcpy(out, start, len);
		out[len] = '\0';
		if (*p == '"') {
			p++;
		}
	} else {
		char *start = p;
		while (*p != '\0' && !isspace((unsigned char)*p) && *p != '{') {
			p++;
		}
		size_t len = (size_t)(p - start);
		if (len >= outlen) {
			len = outlen - 1;
		}
		memcpy(out, start, len);
		out[len] = '\0';
	}
	*cursor = p;
	return out[0] != '\0';
}

static bool parse_bounded_int(const char *text, int min, int max,
		int *out) {
	if (text == NULL || *text == '\0' || out == NULL) {
		return false;
	}
	char *end = NULL;
	long value = strtol(text, &end, 10);
	if (end == text || *end != '\0' || value < min || value > max) {
		return false;
	}
	*out = (int)value;
	return true;
}

static jw_input_rule *append_rule(jw_input_config *cfg, const char *selector) {
	if (cfg->count >= JW_INPUT_MAX_RULES) {
		return NULL;
	}
	jw_input_rule *rule = &cfg->rules[cfg->count++];
	rule_clear(rule);
	snprintf(rule->selector, sizeof(rule->selector), "%s", selector);
	return rule;
}

size_t jw_input_config_parse_text(jw_input_config *cfg, const char *text) {
	if (cfg == NULL || text == NULL) {
		return 0;
	}
	size_t added = 0;
	bool in_block = false;
	jw_input_rule *active = NULL;
	const char *p = text;
	char line[JW_INPUT_LINE_MAX];
	while (*p != '\0') {
		const char *nl = strchr(p, '\n');
		size_t len = nl != NULL ? (size_t)(nl - p) : strlen(p);
		if (len >= sizeof(line)) {
			len = sizeof(line) - 1;
		}
		memcpy(line, p, len);
		line[len] = '\0';
		p = nl != NULL ? nl + 1 : p + len;
		strip_comment(line);
		rtrim(line);
		char *s = skip_ws(line);
		if (*s == '\0') {
			continue;
		}
		if (in_block) {
			bool closes = false;
			char *brace = strchr(s, '}');
			if (brace != NULL) {
				*brace = '\0';
				closes = true;
			}
			rtrim(s);
			if (*s != '\0' && active != NULL) {
				apply_setting(active, s);
			}
			if (closes) {
				in_block = false;
				active = NULL;
			}
			continue;
		}
		if (strncmp(s, "repeat_rate", 11) == 0
				&& (s[11] == '\0' || isspace((unsigned char)s[11]))) {
			int rate = 0;
			if (parse_bounded_int(skip_ws(s + 11), 0, 1000, &rate)) {
				cfg->repeat_rate_set = true;
				cfg->repeat_rate = rate;
			}
			continue;
		}
		if (strncmp(s, "repeat_delay", 12) == 0
				&& (s[12] == '\0' || isspace((unsigned char)s[12]))) {
			int delay = 0;
			if (parse_bounded_int(skip_ws(s + 12), 0, 10000, &delay)) {
				cfg->repeat_delay_set = true;
				cfg->repeat_delay = delay;
			}
			continue;
		}
		if (strncmp(s, "input", 5) != 0) {
			continue;
		}
		if (!(s[5] == '\0' || isspace((unsigned char)s[5]))) {
			continue;
		}
		char *cursor = s + 5;
		char selector[JW_INPUT_TEXT_MAX];
		if (!parse_selector(&cursor, selector, sizeof(selector))) {
			continue;
		}
		cursor = skip_ws(cursor);
		if (*cursor == '\0') {
			continue;
		}
		if (*cursor == '{') {
			cursor++;
			char *rest = skip_ws(cursor);
			if (*rest == '\0') {
				active = append_rule(cfg, selector);
				if (active == NULL) {
					continue;
				}
				in_block = true;
				added++;
				continue;
			}
			char *brace = strchr(rest, '}');
			if (brace != NULL) {
				*brace = '\0';
			}
			rtrim(rest);
			jw_input_rule *rule = append_rule(cfg, selector);
			if (rule == NULL) {
				continue;
			}
			if (*rest != '\0') {
				apply_setting(rule, rest);
			}
			added++;
			continue;
		}
		jw_input_rule *rule = append_rule(cfg, selector);
		if (rule == NULL) {
			continue;
		}
		apply_setting(rule, cursor);
		added++;
	}
	return added;
}

bool jw_input_selector_matches(const char *selector, const char *name,
		const char *type) {
	if (selector == NULL || *selector == '\0') {
		return false;
	}
	if (strcmp(selector, "*") == 0) {
		return true;
	}
	if (strncmp(selector, "type:", 5) == 0) {
		if (type == NULL) {
			return false;
		}
		const char *want = selector + 5;
		if (strcmp(want, type) == 0) {
			return true;
		}
		/* Sway's type:pointer selects touchpads on the pointer device too. */
		return strcmp(want, "pointer") == 0
			&& strcmp(type, "touchpad") == 0;
	}
	return name != NULL && strcmp(selector, name) == 0;
}

static void merge_rule(jw_input_rule *dst, const jw_input_rule *src) {
	if (src->xkb_layout_set) {
		dst->xkb_layout_set = true;
		snprintf(dst->xkb_layout, sizeof(dst->xkb_layout), "%s",
			src->xkb_layout);
	}
	if (src->xkb_variant_set) {
		dst->xkb_variant_set = true;
		snprintf(dst->xkb_variant, sizeof(dst->xkb_variant), "%s",
			src->xkb_variant);
	}
	if (src->xkb_options_set) {
		dst->xkb_options_set = true;
		snprintf(dst->xkb_options, sizeof(dst->xkb_options), "%s",
			src->xkb_options);
	}
	if (src->tap_set) {
		dst->tap_set = true;
		dst->tap = src->tap;
	}
	if (src->natural_scroll_set) {
		dst->natural_scroll_set = true;
		dst->natural_scroll = src->natural_scroll;
	}
	if (src->left_handed_set) {
		dst->left_handed_set = true;
		dst->left_handed = src->left_handed;
	}
	if (src->dwt_set) {
		dst->dwt_set = true;
		dst->dwt = src->dwt;
	}
	if (src->middle_emulation_set) {
		dst->middle_emulation_set = true;
		dst->middle_emulation = src->middle_emulation;
	}
	if (src->accel_profile_set) {
		dst->accel_profile_set = true;
		dst->accel_profile = src->accel_profile;
	}
	if (src->click_method_set) {
		dst->click_method_set = true;
		dst->click_method = src->click_method;
	}
	if (src->scroll_method_set) {
		dst->scroll_method_set = true;
		dst->scroll_method = src->scroll_method;
	}
	if (src->tap_button_map_set) {
		dst->tap_button_map_set = true;
		dst->tap_button_map = src->tap_button_map;
	}
	if (src->drag_set) {
		dst->drag_set = true;
		dst->drag = src->drag;
	}
	if (src->drag_lock_set) {
		dst->drag_lock_set = true;
		dst->drag_lock = src->drag_lock;
	}
	if (src->scroll_button_set) {
		dst->scroll_button_set = true;
		dst->scroll_button = src->scroll_button;
	}
	if (src->pointer_accel_set) {
		dst->pointer_accel_set = true;
		dst->pointer_accel = src->pointer_accel;
	}
}

void jw_input_config_match(const jw_input_config *cfg, const char *name,
		const char *type, jw_input_rule *out) {
	if (out == NULL) {
		return;
	}
	rule_clear(out);
	if (cfg == NULL) {
		return;
	}
	for (size_t i = 0; i < cfg->count; i++) {
		const jw_input_rule *rule = &cfg->rules[i];
		if (jw_input_selector_matches(rule->selector, name, type)) {
			merge_rule(out, rule);
		}
	}
}

static size_t load_file(jw_input_config *cfg, const char *path) {
	FILE *fh = fopen(path, "r");
	if (fh == NULL) {
		return 0;
	}
	char *buffer = malloc(JW_INPUT_FILE_MAX);
	if (buffer == NULL) {
		fclose(fh);
		return 0;
	}
	size_t n = fread(buffer, 1, JW_INPUT_FILE_MAX - 1, fh);
	buffer[n] = '\0';
	fclose(fh);
	size_t added = jw_input_config_parse_text(cfg, buffer);
	free(buffer);
	return added;
}

bool jw_input_config_load(jw_input_config *cfg) {
	if (cfg == NULL) {
		return false;
	}
	jw_input_config_init(cfg);
	const char *explicit = getenv("JAWNOS_SWAY_CONFIG");
	if (explicit != NULL && *explicit != '\0') {
		return load_file(cfg, explicit) > 0;
	}
	char base[512];
	const char *xdg = getenv("XDG_CONFIG_HOME");
	const char *home = getenv("HOME");
	if (xdg != NULL && *xdg != '\0') {
		snprintf(base, sizeof(base), "%s/sway", xdg);
	} else if (home != NULL && *home != '\0') {
		snprintf(base, sizeof(base), "%s/.config/sway", home);
	} else {
		snprintf(base, sizeof(base), ".config/sway");
	}
	char path[768];
	snprintf(path, sizeof(path), "%s/config", base);
	size_t total = load_file(cfg, path);
	snprintf(path, sizeof(path), "%s/config.d", base);
	struct dirent **entries = NULL;
	int count = scandir(path, &entries, NULL, alphasort);
	if (count > 0) {
		for (int i = 0; i < count; i++) {
			const char *name = entries[i]->d_name;
			if (name[0] != '.') {
				char file[1024];
				snprintf(file, sizeof(file), "%s/%s", path, name);
				total += load_file(cfg, file);
			}
			free(entries[i]);
		}
		free(entries);
	}
	return total > 0;
}
