#define _POSIX_C_SOURCE 200809L

#include "ipc.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#include <wayland-server-core.h>

#define JW_IPC_LINE_MAX 8192
#define JW_IPC_PAGE_STATE_MAX 128

struct jw_ipc_page_state {
	char id[JW_PAGE_ID_MAX];
	bool fullscreen;
};

struct jw_ipc {
	struct wl_display *display;
	jw_wm *wm;
	struct jw_ipc_ops ops;
	char path[256];
	int listen_fd;
	struct wl_event_source *source;
	struct jw_ipc_page_state page_state[JW_IPC_PAGE_STATE_MAX];
	size_t page_state_count;
};

struct sbuf {
	char *data;
	size_t len;
	size_t cap;
	bool failed;
};

static void sbuf_init(struct sbuf *sb, size_t cap) {
	sb->cap = cap ? cap : 4096;
	sb->data = malloc(sb->cap);
	sb->len = 0;
	sb->failed = sb->data == NULL;
	if (sb->data != NULL) {
		sb->data[0] = '\0';
	}
}

static void sbuf_free(struct sbuf *sb) {
	free(sb->data);
	sb->data = NULL;
	sb->len = sb->cap = 0;
}

static void sbuf_append(struct sbuf *sb, const char *text) {
	if (sb->failed || text == NULL) {
		return;
	}
	size_t add = strlen(text);
	if (sb->len + add + 1 > sb->cap) {
		size_t cap = sb->cap ? sb->cap : 4096;
		while (cap < sb->len + add + 1) {
			cap *= 2;
		}
		char *grown = realloc(sb->data, cap);
		if (grown == NULL) {
			sb->failed = true;
			return;
		}
		sb->data = grown;
		sb->cap = cap;
	}
	memcpy(sb->data + sb->len, text, add);
	sb->len += add;
	sb->data[sb->len] = '\0';
}

static void sbuf_appendf(struct sbuf *sb, const char *fmt, ...) {
	char tmp[512];
	va_list ap;
	va_start(ap, fmt);
	int n = vsnprintf(tmp, sizeof(tmp), fmt, ap);
	va_end(ap);
	if (n < 0) {
		sb->failed = true;
		return;
	}
	if ((size_t)n < sizeof(tmp)) {
		sbuf_append(sb, tmp);
		return;
	}
	char *big = malloc((size_t)n + 1);
	if (big == NULL) {
		sb->failed = true;
		return;
	}
	va_start(ap, fmt);
	vsnprintf(big, (size_t)n + 1, fmt, ap);
	va_end(ap);
	sbuf_append(sb, big);
	free(big);
}

static void sbuf_json_string(struct sbuf *sb, const char *text) {
	sbuf_append(sb, "\"");
	if (text != NULL) {
		for (const unsigned char *p = (const unsigned char *)text;
				*p != '\0'; p++) {
			switch (*p) {
			case '"':
				sbuf_append(sb, "\\\"");
				break;
			case '\\':
				sbuf_append(sb, "\\\\");
				break;
			case '\n':
				sbuf_append(sb, "\\n");
				break;
			case '\r':
				sbuf_append(sb, "\\r");
				break;
			case '\t':
				sbuf_append(sb, "\\t");
				break;
			default:
				if (*p < 0x20) {
					sbuf_appendf(sb, "\\u%04x", *p);
				} else {
					char ch[2] = {(char)*p, '\0'};
					sbuf_append(sb, ch);
				}
				break;
			}
		}
	}
	sbuf_append(sb, "\"");
}

void jw_ipc_default_socket_path(char *buf, size_t len) {
	const char *explicit = getenv("JAWNOS_COMPOSITOR_SOCKET");
	if (explicit != NULL && *explicit != '\0') {
		snprintf(buf, len, "%s", explicit);
		return;
	}
	const char *runtime = getenv("XDG_RUNTIME_DIR");
	if (runtime != NULL && *runtime != '\0') {
		snprintf(buf, len, "%s/jawnos-compositor.sock", runtime);
		return;
	}
	snprintf(buf, len, "/tmp/jawnos-compositor-%u.sock",
		(unsigned int)getuid());
}

static const char *window_name(const jw_window *win) {
	if (win->title[0] != '\0') {
		return win->title;
	}
	if (win->app_id[0] != '\0') {
		return win->app_id;
	}
	return "Window";
}

static void json_error(struct sbuf *sb, const char *message) {
	sbuf_append(sb, "{\"ok\":false,\"error\":");
	sbuf_json_string(sb, message != NULL ? message : "error");
	sbuf_append(sb, "}\n");
}

static void json_ok(struct sbuf *sb) {
	sbuf_append(sb, "{\"ok\":true}\n");
}

static void json_ok_id(struct sbuf *sb, uint32_t id) {
	sbuf_appendf(sb, "{\"ok\":true,\"id\":%u}\n", (unsigned int)id);
}

static bool page_fullscreen(const struct jw_ipc *ipc, const char *id) {
	if (ipc == NULL || id == NULL || *id == '\0') {
		return false;
	}
	for (size_t i = 0; i < ipc->page_state_count; i++) {
		if (strcmp(ipc->page_state[i].id, id) == 0) {
			return ipc->page_state[i].fullscreen;
		}
	}
	return false;
}

static bool page_fullscreen_set(struct jw_ipc *ipc, const char *id,
		bool fullscreen) {
	if (ipc == NULL || id == NULL || *id == '\0') {
		return false;
	}
	for (size_t i = 0; i < ipc->page_state_count; i++) {
		if (strcmp(ipc->page_state[i].id, id) == 0) {
			ipc->page_state[i].fullscreen = fullscreen;
			return true;
		}
	}
	if (ipc->page_state_count >= JW_IPC_PAGE_STATE_MAX) {
		return false;
	}
	struct jw_ipc_page_state *slot =
		&ipc->page_state[ipc->page_state_count++];
	snprintf(slot->id, sizeof(slot->id), "%s", id);
	slot->fullscreen = fullscreen;
	return true;
}

static void page_state_clear(struct jw_ipc *ipc) {
	if (ipc != NULL) {
		ipc->page_state_count = 0;
	}
}

static void json_list(const struct jw_ipc *ipc, struct sbuf *sb) {
	const jw_wm *wm = ipc->wm;
	sbuf_appendf(sb,
		"{\"ok\":true,\"backend\":\"jawnos-compositor\","
		"\"page_surfaces\":true,"
		"\"active_desk\":%u,\"usable\":[%d,%d,%d,%d],\"windows\":[",
		(unsigned int)wm->active_desk,
		wm->usable.x, wm->usable.y, wm->usable.width, wm->usable.height);
	jw_stack_row rows[JW_MAX_WINDOWS + JW_MAX_PAGE_WINDOWS];
	size_t nrows = jw_wm_stack_rows(wm, rows,
		sizeof(rows) / sizeof(rows[0]));
	bool first = true;
	for (size_t i = 0; i < nrows; i++) {
		if (!rows[i].page
				&& jw_is_coordinator_app(rows[i].window->app_id)) {
			continue;
		}
		if (!first) {
			sbuf_append(sb, ",");
		}
		first = false;
		if (rows[i].page) {
			const jw_page_window *page = rows[i].page_window;
			bool visible = jw_wm_page_is_visible(wm, page);
			sbuf_append(sb, "{\"kind\":\"page\",\"id\":");
			sbuf_json_string(sb, page->id);
			sbuf_append(sb, ",\"app\":");
			sbuf_json_string(sb, page->app_id);
			sbuf_append(sb, ",\"name\":");
			sbuf_json_string(sb, page->title[0] != '\0'
				? page->title : page->app_id);
			sbuf_append(sb, ",\"title\":");
			sbuf_json_string(sb, page->title);
			bool fullscreen = page_fullscreen(ipc, page->id);
				sbuf_appendf(sb,
				",\"x\":%d,\"y\":%d,\"w\":%d,\"h\":%d,"
				"\"floating\":false,\"minimized\":false,"
				"\"fullscreen\":%s,\"focused\":%s,"
				"\"mapped\":%s,\"visible\":%s,\"surface\":%s,"
				"\"occluded\":%s,\"desk\":%u,\"stack\":%llu}",
				page->geometry.x, page->geometry.y,
				page->geometry.width, page->geometry.height,
				fullscreen ? "true" : "false",
				page->focused ? "true" : "false",
				page->visible ? "true" : "false",
				visible ? "true" : "false",
				page->surface ? "true" : "false",
				rows[i].occluded ? "true" : "false",
				(unsigned int)page->desk,
				(unsigned long long)page->stack);
			continue;
		}
		const jw_window *win = rows[i].window;
		sbuf_appendf(sb, "{\"kind\":\"native\",\"id\":%u,\"app\":",
			(unsigned int)win->id);
		sbuf_json_string(sb, win->app_id);
		sbuf_append(sb, ",\"name\":");
		sbuf_json_string(sb, window_name(win));
		sbuf_append(sb, ",\"title\":");
		sbuf_json_string(sb, win->title);
		sbuf_appendf(sb,
			",\"x\":%d,\"y\":%d,\"w\":%d,\"h\":%d,"
			"\"floating\":%s,\"minimized\":%s,\"fullscreen\":%s,"
			"\"focused\":%s,\"mapped\":%s,\"occluded\":%s,\"desk\":%u,\"stack\":%llu}",
			win->geometry.x, win->geometry.y,
			win->geometry.width, win->geometry.height,
			win->floating ? "true" : "false",
			win->minimized ? "true" : "false",
			win->fullscreen ? "true" : "false",
			win->focused ? "true" : "false",
			win->mapped ? "true" : "false",
			rows[i].occluded ? "true" : "false",
			(unsigned int)win->desk,
			(unsigned long long)win->stack);
	}
	sbuf_append(sb, "]}\n");
}

static void json_outputs(struct jw_ipc *ipc, struct sbuf *sb) {
	struct jw_output_row rows[16];
	size_t count = 0;
	if (ipc->ops.outputs == NULL
			|| !ipc->ops.outputs(ipc->ops.data, rows,
				sizeof(rows) / sizeof(rows[0]), &count)) {
		json_error(sb, "outputs are unavailable");
		return;
	}
	sbuf_append(sb, "{\"ok\":true,\"outputs\":[");
	for (size_t i = 0; i < count; i++) {
		if (i > 0) {
			sbuf_append(sb, ",");
		}
		sbuf_append(sb, "{\"name\":");
		sbuf_json_string(sb, rows[i].name);
		sbuf_appendf(sb,
			",\"x\":%d,\"y\":%d,\"w\":%d,\"h\":%d,"
			"\"mode_width\":%d,\"mode_height\":%d,"
			"\"scale\":%.2f,\"transform\":",
			rows[i].x, rows[i].y, rows[i].width, rows[i].height,
			rows[i].mode_width, rows[i].mode_height, rows[i].scale);
		sbuf_json_string(sb, rows[i].transform[0] != '\0'
			? rows[i].transform : "normal");
		sbuf_appendf(sb, ",\"enabled\":%s,\"modes\":[",
			rows[i].enabled ? "true" : "false");
		char modes[JW_IPC_OUTPUT_MODES_MAX];
		snprintf(modes, sizeof(modes), "%s", rows[i].modes);
		char *save = NULL;
		bool first = true;
		for (char *tok = strtok_r(modes, ",", &save); tok != NULL;
				tok = strtok_r(NULL, ",", &save)) {
			if (!first) {
				sbuf_append(sb, ",");
			}
			sbuf_json_string(sb, tok);
			first = false;
		}
		sbuf_append(sb, "]}");
	}
	sbuf_append(sb, "]}\n");
}

static bool parse_u32(const char *text, uint32_t *out) {
	if (text == NULL || *text == '\0') {
		return false;
	}
	char *end = NULL;
	errno = 0;
	unsigned long value = strtoul(text, &end, 10);
	if (errno != 0 || end == text || *end != '\0' || value == 0
			|| value > 0xffffffffUL) {
		return false;
	}
	*out = (uint32_t)value;
	return true;
}

static bool parse_int(const char *text, int *out) {
	if (text == NULL || *text == '\0') {
		return false;
	}
	char *end = NULL;
	errno = 0;
	long value = strtol(text, &end, 10);
	if (errno != 0 || end == text || *end != '\0'
			|| value < -2147483647L || value > 2147483647L) {
		return false;
	}
	*out = (int)value;
	return true;
}

static bool parse_u64(const char *text, uint64_t *out) {
	if (text == NULL || *text == '\0') {
		return false;
	}
	char *end = NULL;
	errno = 0;
	unsigned long long value = strtoull(text, &end, 10);
	if (errno != 0 || end == text || *end != '\0') {
		return false;
	}
	*out = (uint64_t)value;
	return true;
}

static bool parse_mode_wh(const char *text, int *width, int *height) {
	int w = 0, h = 0, used = 0;
	if (text == NULL || sscanf(text, "%dx%d%n", &w, &h, &used) != 2
			|| text[used] != '\0' || w < 1 || h < 1) {
		return false;
	}
	*width = w;
	*height = h;
	return true;
}

static void handle_request(struct jw_ipc *ipc, char *line, struct sbuf *sb) {
	size_t len = strlen(line);
	while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r')) {
		line[--len] = '\0';
	}
	while (*line == ' ' || *line == '\t') {
		line++;
	}
	if (*line == '\0') {
		json_error(sb, "empty command");
		return;
	}
	char *tokens[64];
	size_t ntok = 0;
	char *save = NULL;
	for (char *tok = strtok_r(line, " \t", &save);
			tok != NULL && ntok < 64;
			tok = strtok_r(NULL, " \t", &save)) {
		tokens[ntok++] = tok;
	}
	const char *cmd = tokens[0];
	if (strcmp(cmd, "list") == 0 || strcmp(cmd, "status") == 0) {
		json_list(ipc, sb);
		return;
	}
	if (strcmp(cmd, "outputs") == 0) {
		if (ntok != 1) {
			json_error(sb, "usage: outputs");
			return;
		}
		json_outputs(ipc, sb);
		return;
	}
	if (strcmp(cmd, "output") == 0) {
		int w = 0, h = 0;
		if (ntok == 3 && (strcmp(tokens[2], "enable") == 0
				|| strcmp(tokens[2], "disable") == 0)) {
			bool enabled = strcmp(tokens[2], "enable") == 0;
			char err[256] = {0};
			if (ipc->ops.output_enable == NULL
					|| !ipc->ops.output_enable(ipc->ops.data,
						tokens[1], enabled, err, sizeof(err))) {
				json_error(sb, err[0] != '\0' ? err
					: "could not change the output state");
				return;
			}
			sbuf_append(sb, "{\"ok\":true,\"name\":");
			sbuf_json_string(sb, tokens[1]);
			sbuf_appendf(sb, ",\"enabled\":%s}\n",
				enabled ? "true" : "false");
			return;
		}
		if (ntok == 4 && strcmp(tokens[2], "scale") == 0) {
			char *end = NULL;
			double scale = strtod(tokens[3], &end);
			if (end == tokens[3]
					|| (end != NULL && *end != '\0')
					|| !(scale >= 0.5 && scale <= 4.0)) {
				json_error(sb, "bad scale (want 0.5..4)");
				return;
			}
			double applied = 0.0;
			char err[256] = {0};
			if (ipc->ops.output_scale == NULL
					|| !ipc->ops.output_scale(ipc->ops.data, tokens[1],
						scale, &applied, err, sizeof(err))) {
				json_error(sb, err[0] != '\0' ? err
					: "could not set the output scale");
				return;
			}
			sbuf_append(sb, "{\"ok\":true,\"name\":");
			sbuf_json_string(sb, tokens[1]);
			sbuf_appendf(sb, ",\"scale\":%.2f}\n", applied);
			return;
		}
		if (ntok == 4 && strcmp(tokens[2], "transform") == 0) {
			jw_output_transform transform = JW_TRANSFORM_UNSET;
			if (!jw_output_transform_from_string(tokens[3],
					&transform)) {
				json_error(sb, "bad transform (want normal|90|180|270|flipped|flipped-90|flipped-180|flipped-270)");
				return;
			}
			jw_output_transform applied = JW_TRANSFORM_UNSET;
			char err[256] = {0};
			if (ipc->ops.output_transform == NULL
					|| !ipc->ops.output_transform(ipc->ops.data,
						tokens[1], transform, &applied,
						err, sizeof(err))) {
				json_error(sb, err[0] != '\0' ? err
					: "could not set the output transform");
				return;
			}
			sbuf_append(sb, "{\"ok\":true,\"name\":");
			sbuf_json_string(sb, tokens[1]);
			sbuf_append(sb, ",\"transform\":");
			sbuf_json_string(sb,
				jw_output_transform_name(applied));
			sbuf_append(sb, "}\n");
			return;
		}
		if (ntok != 4 || strcmp(tokens[2], "mode") != 0) {
			json_error(sb, "usage: output <name> mode <WxH> | output <name> scale <S> | output <name> transform <T> | output <name> enable|disable");
			return;
		}
		if (!parse_mode_wh(tokens[3], &w, &h)) {
			json_error(sb, "bad mode (want WxH)");
			return;
		}
		int applied_w = 0, applied_h = 0;
		char err[256] = {0};
		if (ipc->ops.output_mode == NULL
				|| !ipc->ops.output_mode(ipc->ops.data, tokens[1], w, h,
					&applied_w, &applied_h, err, sizeof(err))) {
			json_error(sb, err[0] != '\0' ? err
				: "could not set the output mode");
			return;
		}
		sbuf_append(sb, "{\"ok\":true,\"name\":");
		sbuf_json_string(sb, tokens[1]);
		sbuf_appendf(sb, ",\"mode\":\"%dx%d\"}\n", applied_w,
			applied_h);
		return;
	}
	if (strcmp(cmd, "page-windows") == 0) {
		if (ntok != 2 || strcmp(tokens[1], "clear") != 0) {
			json_error(sb, "usage: page-windows clear");
			return;
		}
		if (ipc->ops.page_clear == NULL || !ipc->ops.page_clear(ipc->ops.data)) {
			json_error(sb, "could not clear page windows");
			return;
		}
		page_state_clear(ipc);
		json_ok(sb);
		return;
	}
	if (strcmp(cmd, "page-window-fullscreen") == 0) {
		int fullscreen = 0;
		if (ntok != 3 || !parse_int(tokens[2], &fullscreen)
				|| (fullscreen != 0 && fullscreen != 1)) {
			json_error(sb, "usage: page-window-fullscreen <id> <0|1>");
			return;
		}
		if (jw_wm_page_find(ipc->wm, tokens[1]) == NULL) {
			json_error(sb, "no such page window");
			return;
		}
		if (!page_fullscreen_set(ipc, tokens[1], fullscreen != 0)) {
			json_error(sb, "could not set page fullscreen");
			return;
		}
		sbuf_append(sb, "{\"ok\":true,\"page_window\":");
		sbuf_json_string(sb, tokens[1]);
		sbuf_appendf(sb, ",\"fullscreen\":%s}\n",
			fullscreen ? "true" : "false");
		return;
	}
	if (strcmp(cmd, "page-window") == 0) {
		if (ntok < 10) {
			json_error(sb, "usage: page-window <id> <app> <desk> <x> <y> <w> <h> <z> <visible> [title]");
			return;
		}
		int desk = 0, x = 0, y = 0, w = 0, h = 0, visible = 0;
		uint64_t z = 0;
		if (!parse_int(tokens[3], &desk) || desk < 0
				|| !parse_int(tokens[4], &x)
				|| !parse_int(tokens[5], &y)
				|| !parse_int(tokens[6], &w) || w < 0
				|| !parse_int(tokens[7], &h) || h < 0
				|| !parse_u64(tokens[8], &z)
				|| !parse_int(tokens[9], &visible)
				|| (visible != 0 && visible != 1)) {
			json_error(sb, "usage: page-window <id> <app> <desk> <x> <y> <w> <h> <z> <visible> [title]");
			return;
		}
		char title[256] = {0};
		size_t used = 0;
		for (size_t ti = 10; ti < ntok; ti++) {
			size_t need = strlen(tokens[ti]) + (used > 0 ? 1 : 0);
			if (used + need + 1 >= sizeof(title)) {
				break;
			}
			if (used > 0) {
				title[used++] = ' ';
			}
			memcpy(title + used, tokens[ti], strlen(tokens[ti]));
			used += strlen(tokens[ti]);
			title[used] = '\0';
		}
		if (ipc->ops.page_set == NULL
				|| !ipc->ops.page_set(ipc->ops.data, tokens[1],
					tokens[2], (uint32_t)desk, x, y, w, h, z,
					visible != 0, title)) {
			json_error(sb, "could not set page window");
			return;
		}
		sbuf_append(sb, "{\"ok\":true,\"page_window\":");
		sbuf_json_string(sb, tokens[1]);
		sbuf_append(sb, "}\n");
		return;
	}
	if (strcmp(cmd, "page-actions") == 0) {
		if (ntok != 1 && ntok != 2) {
			json_error(sb, "usage: page-actions [id]");
			return;
		}
		jw_wm_page_settle_focus(ipc->wm);
		jw_page_action actions[JW_MAX_PAGE_ACTIONS];
		size_t count = ntok == 2
			? jw_wm_page_action_take_for(ipc->wm, tokens[1], actions,
				JW_MAX_PAGE_ACTIONS)
			: jw_wm_page_action_take(ipc->wm, actions,
				JW_MAX_PAGE_ACTIONS);
		sbuf_append(sb, "{\"ok\":true,\"actions\":[");
		for (size_t i = 0; i < count; i++) {
			if (i > 0) {
				sbuf_append(sb, ",");
			}
			sbuf_append(sb, "{\"id\":");
			sbuf_json_string(sb, actions[i].id);
			sbuf_append(sb, ",\"action\":");
			sbuf_json_string(sb, actions[i].action);
			sbuf_append(sb, "}");
		}
		sbuf_append(sb, "]}\n");
		return;
	}
	if (strcmp(cmd, "page-action") == 0) {
		if (ntok != 3) {
			json_error(sb, "usage: page-action <id> <close|minimize|fullscreen>");
			return;
		}
		if (!jw_wm_page_action_add(ipc->wm, tokens[1], tokens[2])) {
			json_error(sb, "could not queue the page action");
			return;
		}
		sbuf_append(sb, "{\"ok\":true,\"id\":");
		sbuf_json_string(sb, tokens[1]);
		sbuf_append(sb, ",\"action\":");
		sbuf_json_string(sb, tokens[2]);
		sbuf_append(sb, "}\n");
		return;
	}
	if (strcmp(cmd, "page-focus") == 0) {
		if (ntok != 2) {
			json_error(sb, "usage: page-focus <id>");
			return;
		}
		if (ipc->ops.page_focus == NULL
				|| !ipc->ops.page_focus(ipc->ops.data, tokens[1])) {
			json_error(sb, "no such page window");
			return;
		}
		sbuf_append(sb, "{\"ok\":true,\"page_window\":");
		sbuf_json_string(sb, tokens[1]);
		sbuf_append(sb, "}\n");
		return;
	}
	if (strcmp(cmd, "page-snapshot") == 0) {
		int scale = 1;
		if (ntok != 3 && ntok != 4) {
			json_error(sb, "usage: page-snapshot <id> <path> [scale]");
			return;
		}
		if (ntok == 4 && (!parse_int(tokens[3], &scale)
				|| scale < 1 || scale > 4)) {
			json_error(sb, "usage: page-snapshot <id> <path> [scale 1..4]");
			return;
		}
		if (ipc->ops.page_snapshot == NULL) {
			json_error(sb, "snapshot is unavailable");
			return;
		}
		int width = 0, height = 0, x = 0, y = 0;
		char err[256] = {0};
		if (!ipc->ops.page_snapshot(ipc->ops.data, tokens[1], tokens[2],
				scale, &width, &height, &x, &y, err, sizeof(err))) {
			json_error(sb, err[0] != '\0' ? err
				: "could not capture the page window");
			return;
		}
		sbuf_append(sb, "{\"ok\":true,\"page_window\":");
		sbuf_json_string(sb, tokens[1]);
		sbuf_append(sb, ",\"path\":");
		sbuf_json_string(sb, tokens[2]);
		sbuf_appendf(sb, ",\"width\":%d,\"height\":%d,"
			"\"x\":%d,\"y\":%d,\"scale\":%d}\n",
			width, height, x, y, scale);
		return;
	}
	if (strcmp(cmd, "focus") == 0 || strcmp(cmd, "close") == 0
			|| strcmp(cmd, "fullscreen") == 0
			|| strcmp(cmd, "floating") == 0
			|| strcmp(cmd, "minimize") == 0) {
		uint32_t id = 0;
		bool minimize_on = true;
		if (strcmp(cmd, "minimize") == 0 && ntok == 3) {
			int value = 0;
			if (!parse_int(tokens[2], &value)
					|| (value != 0 && value != 1)) {
				json_error(sb, "usage: minimize <id> [0|1]");
				return;
			}
			minimize_on = value != 0;
		} else if (ntok != 2) {
			json_error(sb, "usage: focus|close|fullscreen|floating|minimize <id>");
			return;
		}
		if (!parse_u32(tokens[1], &id)) {
			json_error(sb, "usage: focus|close|fullscreen|floating|minimize <id>");
			return;
		}
		bool ok = false;
		if (strcmp(cmd, "focus") == 0) {
			ok = ipc->ops.focus != NULL
				&& ipc->ops.focus(ipc->ops.data, id);
		} else if (strcmp(cmd, "close") == 0) {
			ok = ipc->ops.close != NULL
				&& ipc->ops.close(ipc->ops.data, id);
		} else if (strcmp(cmd, "fullscreen") == 0) {
			ok = ipc->ops.fullscreen != NULL
				&& ipc->ops.fullscreen(ipc->ops.data, id);
		} else if (strcmp(cmd, "floating") == 0) {
			ok = ipc->ops.floating != NULL
				&& ipc->ops.floating(ipc->ops.data, id);
		} else {
			ok = ipc->ops.minimize != NULL
				&& ipc->ops.minimize(ipc->ops.data, id, minimize_on);
		}
		if (ok) {
			json_ok_id(sb, id);
		} else {
			json_error(sb, "no such window");
		}
		return;
	}
	if (strcmp(cmd, "move") == 0) {
		uint32_t id = 0;
		int x = 0, y = 0, w = 0, h = 0;
		if (ntok != 6 || !parse_u32(tokens[1], &id)
				|| !parse_int(tokens[2], &x)
				|| !parse_int(tokens[3], &y)
				|| !parse_int(tokens[4], &w)
				|| !parse_int(tokens[5], &h)
				|| w < 1 || h < 1) {
			json_error(sb, "usage: move <id> <x> <y> <w> <h>");
			return;
		}
		if (ipc->ops.move != NULL
				&& ipc->ops.move(ipc->ops.data, id, x, y, w, h)) {
			json_ok_id(sb, id);
		} else {
			json_error(sb, "no such window");
		}
		return;
	}
	if (strcmp(cmd, "desk") == 0) {
		uint32_t desk = 0;
		if (ntok != 2 || !parse_u32(tokens[1], &desk)) {
			json_error(sb, "usage: desk <n>");
			return;
		}
		if (ipc->ops.desk != NULL && ipc->ops.desk(ipc->ops.data, desk)) {
			json_ok(sb);
		} else {
			json_error(sb, "could not switch desk");
		}
		return;
	}
	if (strcmp(cmd, "background") == 0) {
		if (ntok == 3 && (strcmp(tokens[1], "plain") == 0
				|| strcmp(tokens[1], "colour") == 0
				|| strcmp(tokens[1], "color") == 0)) {
			if (ipc->ops.background_colour == NULL) {
				json_error(sb, "background is unavailable");
				return;
			}
			char err[256] = {0};
			if (!ipc->ops.background_colour(ipc->ops.data, tokens[2],
					err, sizeof(err))) {
				json_error(sb, err[0] != '\0' ? err : "could not set the background");
				return;
			}
			sbuf_append(sb, "{\"ok\":true,\"background\":\"plain\",\"colour\":");
			sbuf_json_string(sb, tokens[2]);
			sbuf_append(sb, "}\n");
			return;
		}
		if ((ntok == 3 || ntok == 4) && strcmp(tokens[1], "image") == 0) {
			if (ipc->ops.background_image == NULL) {
				json_error(sb, "background is unavailable");
				return;
			}
			int width = 0, height = 0;
			char err[256] = {0};
			const char *colour = ntok == 4 ? tokens[3] : NULL;
			if (!ipc->ops.background_image(ipc->ops.data, tokens[2],
					colour, &width, &height, err, sizeof(err))) {
				json_error(sb, err[0] != '\0' ? err : "could not set the background image");
				return;
			}
			sbuf_append(sb, "{\"ok\":true,\"background\":\"image\",\"path\":");
			sbuf_json_string(sb, tokens[2]);
			sbuf_appendf(sb, ",\"width\":%d,\"height\":%d", width, height);
			if (colour != NULL) {
				sbuf_append(sb, ",\"colour\":");
				sbuf_json_string(sb, colour);
			}
			sbuf_append(sb, "}\n");
			return;
		}
		json_error(sb, "usage: background plain|colour <#RRGGBB> | background image <path> [<#RRGGBB>]");
		return;
	}
	if (strcmp(cmd, "snapshot") == 0) {
		uint32_t id = 0;
		int scale = 1;
		if ((ntok != 3 && ntok != 4) || !parse_u32(tokens[1], &id)) {
			json_error(sb, "usage: snapshot <id> <path> [scale]");
			return;
		}
		if (ntok == 4 && (!parse_int(tokens[3], &scale)
				|| scale < 1 || scale > 4)) {
			json_error(sb, "usage: snapshot <id> <path> [scale 1..4]");
			return;
		}
		if (ipc->ops.snapshot == NULL) {
			json_error(sb, "snapshot is unavailable");
			return;
		}
		int width = 0, height = 0, x = 0, y = 0;
		char err[256] = {0};
		if (!ipc->ops.snapshot(ipc->ops.data, id, tokens[2], scale,
				&width, &height, &x, &y, err, sizeof(err))) {
			json_error(sb, err[0] != '\0' ? err : "could not capture the window");
			return;
		}
		sbuf_appendf(sb, "{\"ok\":true,\"id\":%u,\"path\":",
			(unsigned int)id);
		sbuf_json_string(sb, tokens[2]);
		sbuf_appendf(sb, ",\"width\":%d,\"height\":%d,"
			"\"x\":%d,\"y\":%d,\"scale\":%d}\n",
			width, height, x, y, scale);
		return;
	}
	if (strcmp(cmd, "screenshot") == 0) {
		if (ntok != 2 && ntok != 3) {
			json_error(sb, "usage: screenshot <path> [output]");
			return;
		}
		if (ipc->ops.screenshot == NULL) {
			json_error(sb, "screenshot is unavailable");
			return;
		}
		int width = 0, height = 0, x = 0, y = 0;
		char err[256] = {0};
		const char *output = ntok == 3 ? tokens[2] : NULL;
		if (!ipc->ops.screenshot(ipc->ops.data, tokens[1], output,
				&width, &height, &x, &y, err, sizeof(err))) {
			json_error(sb, err[0] != '\0' ? err : "could not capture the output");
			return;
		}
		sbuf_append(sb, "{\"ok\":true,\"path\":");
		sbuf_json_string(sb, tokens[1]);
		sbuf_appendf(sb, ",\"width\":%d,\"height\":%d,"
			"\"x\":%d,\"y\":%d}\n", width, height, x, y);
		return;
	}
	if (strcmp(cmd, "dpms") == 0) {
		if (ntok != 2) {
			json_error(sb, "usage: dpms <on|off>");
			return;
		}
		bool on = false;
		if (strcmp(tokens[1], "on") == 0 || strcmp(tokens[1], "1") == 0) {
			on = true;
		} else if (strcmp(tokens[1], "off") == 0
				|| strcmp(tokens[1], "0") == 0) {
			on = false;
		} else {
			json_error(sb, "usage: dpms <on|off>");
			return;
		}
		if (ipc->ops.dpms == NULL || !ipc->ops.dpms(ipc->ops.data, on)) {
			json_error(sb, "could not change output power");
			return;
		}
		sbuf_appendf(sb, "{\"ok\":true,\"dpms\":\"%s\"}\n",
			on ? "on" : "off");
		return;
	}
	if (strcmp(cmd, "cycle") == 0) {
		int direction = 0;
		if (ntok != 2 || !parse_int(tokens[1], &direction)
				|| (direction != 1 && direction != -1)) {
			json_error(sb, "usage: cycle <1|-1>");
			return;
		}
		if (ipc->ops.cycle != NULL
				&& ipc->ops.cycle(ipc->ops.data, direction)) {
			json_ok(sb);
		} else {
			json_error(sb, "no window to cycle");
		}
		return;
	}
	sbuf_append(sb, "{\"ok\":false,\"error\":\"unknown command\",\"command\":");
	sbuf_json_string(sb, cmd);
	sbuf_append(sb, "}\n");
}

static void serve_client(struct jw_ipc *ipc, int client) {
	struct pollfd pfd = {.fd = client, .events = POLLIN};
	int ready = poll(&pfd, 1, 250);
	if (ready <= 0) {
		return;
	}
	char line[JW_IPC_LINE_MAX];
	ssize_t got = read(client, line, sizeof(line) - 1);
	if (got <= 0) {
		return;
	}
	line[got] = '\0';
	if (memchr(line, '\n', (size_t)got) == NULL && (size_t)got == sizeof(line) - 1) {
		struct sbuf sb;
		sbuf_init(&sb, 256);
		json_error(&sb, "request too long");
		(void)write(client, sb.data, sb.len);
		sbuf_free(&sb);
		return;
	}
	struct sbuf sb;
	sbuf_init(&sb, 4096);
	handle_request(ipc, line, &sb);
	if (!sb.failed && sb.len > 0) {
		size_t sent = 0;
		while (sent < sb.len) {
			ssize_t n = write(client, sb.data + sent, sb.len - sent);
			if (n <= 0) {
				break;
			}
			sent += (size_t)n;
		}
	}
	sbuf_free(&sb);
}

static int ipc_accept(int fd, uint32_t mask, void *data) {
	struct jw_ipc *ipc = data;
	(void)fd;
	(void)mask;
	for (;;) {
		int client = accept(ipc->listen_fd, NULL, NULL);
		if (client < 0) {
			if (errno == EINTR) {
				continue;
			}
			break;
		}
		serve_client(ipc, client);
		close(client);
	}
	return 0;
}

struct jw_ipc *jw_ipc_create(struct wl_display *display, jw_wm *wm,
		const struct jw_ipc_ops *ops, const char *socket_path) {
	struct jw_ipc *ipc = calloc(1, sizeof(*ipc));
	if (ipc == NULL) {
		return NULL;
	}
	ipc->display = display;
	ipc->wm = wm;
	if (ops != NULL) {
		ipc->ops = *ops;
	}
	if (socket_path != NULL && *socket_path != '\0') {
		snprintf(ipc->path, sizeof(ipc->path), "%s", socket_path);
	} else {
		jw_ipc_default_socket_path(ipc->path, sizeof(ipc->path));
	}
	ipc->listen_fd = -1;

	unlink(ipc->path);
	int fd = socket(AF_UNIX, SOCK_STREAM, 0);
	if (fd < 0) {
		fprintf(stderr, "jawnos-compositor: ipc socket: %s\n", strerror(errno));
		free(ipc);
		return NULL;
	}
	int flags = fcntl(fd, F_GETFL, 0);
	if (flags >= 0) {
		fcntl(fd, F_SETFL, flags | O_NONBLOCK);
	}
	fcntl(fd, F_SETFD, FD_CLOEXEC);

	struct sockaddr_un addr;
	memset(&addr, 0, sizeof(addr));
	addr.sun_family = AF_UNIX;
	size_t path_len = strlen(ipc->path);
	if (path_len >= sizeof(addr.sun_path)) {
		fprintf(stderr, "jawnos-compositor: ipc path too long: %s\n",
			ipc->path);
		close(fd);
		free(ipc);
		return NULL;
	}
	memcpy(addr.sun_path, ipc->path, path_len + 1);
	if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
		fprintf(stderr, "jawnos-compositor: cannot bind %s: %s\n",
			ipc->path, strerror(errno));
		close(fd);
		free(ipc);
		return NULL;
	}
	chmod(ipc->path, 0600);
	if (listen(fd, 16) < 0) {
		fprintf(stderr, "jawnos-compositor: cannot listen on %s: %s\n",
			ipc->path, strerror(errno));
		close(fd);
		unlink(ipc->path);
		free(ipc);
		return NULL;
	}
	ipc->listen_fd = fd;
	ipc->source = wl_event_loop_add_fd(wl_display_get_event_loop(display),
		fd, WL_EVENT_READABLE, ipc_accept, ipc);
	if (ipc->source == NULL) {
		close(fd);
		unlink(ipc->path);
		free(ipc);
		return NULL;
	}
	fprintf(stderr, "jawnos-compositor: window IPC at %s\n", ipc->path);
	return ipc;
}

void jw_ipc_destroy(struct jw_ipc *ipc) {
	if (ipc == NULL) {
		return;
	}
	if (ipc->source != NULL) {
		wl_event_source_remove(ipc->source);
	}
	if (ipc->listen_fd >= 0) {
		close(ipc->listen_fd);
	}
	if (ipc->path[0] != '\0') {
		unlink(ipc->path);
	}
	free(ipc);
}
